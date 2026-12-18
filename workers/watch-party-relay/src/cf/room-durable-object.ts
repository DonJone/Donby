import { DurableObject } from "cloudflare:workers";
import {
  DO_HEARTBEAT_PERSIST_INTERVAL_MS,
  ERROR_CODES,
  PENDING_AUTH_TIMEOUT_MS,
  PING_TEXT,
  PONG_TEXT,
  PROTOCOL_VERSION,
  ROOM_IDLE_TIMEOUT_MS,
  WS_CLOSE_KICKED,
  WS_CLOSE_LOCKED_OR_FULL,
  WS_CLOSE_REPLACED,
  WS_CLOSE_ROOM_ENDED,
  WS_CLOSE_ROOM_NOT_FOUND,
  WS_CLOSE_UNAUTHORIZED,
} from "../core/constants.js";
import type {
  ApiErrorBody,
  CreateRoomRequest,
  CreateRoomResponse,
  JoinRoomRequest,
  JoinRoomResponse,
  ServerMessage,
} from "../core/protocol.js";
import { isClientMessage } from "../core/protocol.js";
import {
  RelayError,
  RoomState,
  type RoomStateData,
} from "../core/room-state.js";

export interface Env {
  ROOM_DO: DurableObjectNamespace<WatchPartyRoomDO>;
}

const STORAGE_ROOM_KEY = "room";
const STORAGE_ACTIVITY_KEY = "lastActivityAtMs";

interface InternalCreateBody extends CreateRoomRequest {
  readonly roomCode: string;
}

function jsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json; charset=utf-8" },
  });
}

function errorResponse(code: string, message: string, status: number): Response {
  const body: ApiErrorBody = { error: { code, message } };
  return jsonResponse(body, status);
}

function httpStatusForRelayError(err: RelayError): number {
  switch (err.code) {
    case ERROR_CODES.roomNotFound:
      return 404;
    case ERROR_CODES.roomEnded:
      return 410;
    case ERROR_CODES.invalidToken:
    case ERROR_CODES.invalidMember:
      return 401;
    case ERROR_CODES.notHost:
    case ERROR_CODES.locked:
      return 403;
    case ERROR_CODES.roomFull:
    case ERROR_CODES.controlConflict:
      return 409;
    case ERROR_CODES.payloadTooLarge:
      return 413;
    case ERROR_CODES.rateLimited:
      return 429;
    case ERROR_CODES.invalidRequest:
      return 400;
    default:
      return 500;
  }
}

export class WatchPartyRoomDO extends DurableObject<Env> {
  private room: RoomState | null = null;
  private lastActivityAtMs = 0;
  private hydrated = false;
  private lastHeartbeatPersistAtMs = 0;
  // v2 first-frame auth: sockets accepted without ?token= are tagged
  // "pending:<id>" until they send {type:"auth",token}. `pendingAuthDeadlines`
  // tracks when an unauthenticated socket must be closed; `promotedMemberIds`
  // maps a pending tag to the real memberId once authenticated (tags are
  // immutable post-accept, so we resolve through this map instead).
  // NOTE: both maps are in-memory only and do not survive DO hibernation;
  // a hibernated-and-reactivated pending socket will simply hit the
  // PENDING_AUTH_TIMEOUT_MS close path via nextAlarm bookkeeping below, or
  // the client can fall back to the v1 ?token= query auth.
  private readonly pendingAuthDeadlines = new Map<string, number>();
  private readonly promotedMemberIds = new Map<string, string>();

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    this.ctx.setWebSocketAutoResponse(
      new WebSocketRequestResponsePair(PING_TEXT, PONG_TEXT),
    );
  }

  /** Resolves the logical memberId for a socket, accounting for v2 pending-auth promotion. */
  private resolveMemberId(ws: WebSocket): string | undefined {
    const tag = this.ctx.getTags(ws)[0];
    if (!tag) return undefined;
    if (tag.startsWith("pending:")) {
      const promoted = this.promotedMemberIds.get(tag);
      if (promoted) return promoted;
      // Hibernation fallback: promotedMemberIds is in-memory only and is lost
      // when the DO evicts/rehydrates; the attachment survives natively.
      try {
        const attachment = ws.deserializeAttachment() as { memberId?: string } | null;
        if (attachment && typeof attachment.memberId === "string") {
          this.promotedMemberIds.set(tag, attachment.memberId);
          return attachment.memberId;
        }
      } catch {
        // Ignore.
      }
      return undefined;
    }
    return tag;
  }

  private socketsForMember(memberId: string): WebSocket[] {
    return this.ctx.getWebSockets().filter((ws) => this.resolveMemberId(ws) === memberId);
  }

  private async ensureHydrated(): Promise<RoomState | null> {
    if (!this.hydrated) {
      const [data, lastActivity] = await Promise.all([
        this.ctx.storage.get<RoomStateData>(STORAGE_ROOM_KEY),
        this.ctx.storage.get<number>(STORAGE_ACTIVITY_KEY),
      ]);
      this.room = data ? RoomState.fromData(data) : null;
      this.lastActivityAtMs = typeof lastActivity === "number" ? lastActivity : 0;
      this.hydrated = true;
    }
    return this.room;
  }

  private async persist(now: number): Promise<void> {
    this.lastActivityAtMs = now;
    if (this.room) {
      await this.ctx.storage.put({
        [STORAGE_ROOM_KEY]: this.room.toData(),
        [STORAGE_ACTIVITY_KEY]: now,
      });
    }
    const nextDeadline = this.room?.getNextDeadlineMs() ?? null;
    const alarmAt = nextDeadline !== null ? Math.min(nextDeadline, now + ROOM_IDLE_TIMEOUT_MS) : now + ROOM_IDLE_TIMEOUT_MS;
    await this.ctx.storage.setAlarm(alarmAt);
  }

  private sendToSocket(ws: WebSocket, message: ServerMessage): void {
    try {
      ws.send(JSON.stringify(message));
    } catch {
      // Socket already closed; cleanup happens in webSocketClose / webSocketError.
    }
  }

  private broadcastRaw(message: ServerMessage): void {
    const payload = JSON.stringify(message);
    for (const ws of this.ctx.getWebSockets()) {
      try {
        ws.send(payload);
      } catch {
        // Ignore closed socket.
      }
    }
  }

  private broadcastSnapshot(now: number, explicitSeek = false): void {
    if (!this.room) return;
    for (const ws of this.ctx.getWebSockets()) {
      const memberId = this.resolveMemberId(ws);
      if (!memberId || !this.room.findMember(memberId)) continue;
      const msg: ServerMessage = explicitSeek
        ? {
            type: "state:snapshot",
            snapshot: this.room.buildSnapshot(memberId, now),
            relayElapsedMs: 0,
            explicitSeek: true,
          }
        : {
            type: "state:snapshot",
            snapshot: this.room.buildSnapshot(memberId, now),
            relayElapsedMs: 0,
          };
      this.sendToSocket(ws, msg);
    }
  }

  private sendSnapshotTo(ws: WebSocket, memberId: string, now: number, explicitSeek = false): void {
    if (!this.room || !this.room.findMember(memberId)) return;
    const msg: ServerMessage = explicitSeek
      ? {
          type: "state:snapshot",
          snapshot: this.room.buildSnapshot(memberId, now),
          relayElapsedMs: 0,
          explicitSeek: true,
        }
      : {
          type: "state:snapshot",
          snapshot: this.room.buildSnapshot(memberId, now),
          relayElapsedMs: 0,
        };
    this.sendToSocket(ws, msg);
  }

  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    const now = Date.now();

    try {
      if (request.method === "POST" && url.pathname === "/internal/create") {
        const existing = await this.ensureHydrated();
        if (existing && !existing.isEnded) {
          return errorResponse("room_exists", "Room code already in use.", 409);
        }

        const body = (await request.json()) as InternalCreateBody;
        const { room, hostMemberId, hostToken } = RoomState.create(
          {
            displayName: body.displayName,
            controlMode: body.controlMode,
            pauseOnMemberBuffering: body.pauseOnMemberBuffering,
            media: body.media,
          },
          now,
          body.roomCode,
        );
        this.room = room;
        this.hydrated = true;
        await this.persist(now);

        const response: CreateRoomResponse = {
          roomCode: room.roomCode,
          joinToken: room.joinToken,
          inviteCode: room.inviteCode,
          memberId: hostMemberId,
          memberToken: hostToken,
          snapshot: room.buildSnapshot(hostMemberId, now),
          protocolVersion: PROTOCOL_VERSION,
        };
        return jsonResponse(response, 201);
      }

      if (request.method === "POST" && url.pathname === "/internal/join") {
        const room = await this.ensureHydrated();
        if (!room) {
          return errorResponse(ERROR_CODES.roomNotFound, "Room not found.", 404);
        }

        const body = (await request.json()) as JoinRoomRequest;
        const { memberId, token } = room.join(
          body.displayName,
          body.joinToken ?? "",
          now,
          body.memberToken,
        );
        await this.persist(now);
        this.broadcastSnapshot(now);

        const response: JoinRoomResponse = {
          memberId,
          memberToken: token,
          snapshot: room.buildSnapshot(memberId, now),
          protocolVersion: PROTOCOL_VERSION,
        };
        return jsonResponse(response, 200);
      }

      if (request.method === "GET" && url.pathname === "/internal/ws") {
        const upgrade = request.headers.get("Upgrade");
        if (!upgrade || upgrade.toLowerCase() !== "websocket") {
          return errorResponse(ERROR_CODES.invalidRequest, "Expected WebSocket upgrade.", 426);
        }

        const room = await this.ensureHydrated();
        if (!room) {
          return errorResponse(ERROR_CODES.roomNotFound, "Room not found.", 404);
        }
        if (room.isEnded) {
          return errorResponse(ERROR_CODES.roomEnded, "This room has ended.", 410);
        }

        const token = url.searchParams.get("token") ?? "";

        if (!token) {
          // Protocol v2: allow the WS upgrade without a query token; the
          // client must send {type:"auth",token} as its first frame within
          // PENDING_AUTH_TIMEOUT_MS or the socket is closed unauthorized.
          const pair = new WebSocketPair();
          const client = pair[0];
          const server = pair[1];
          const pendingTag = `pending:${crypto.randomUUID()}`;
          this.ctx.acceptWebSocket(server, [pendingTag]);
          this.pendingAuthDeadlines.set(pendingTag, now + PENDING_AUTH_TIMEOUT_MS);
          return new Response(null, { status: 101, webSocket: client });
        }

        const member = room.findMemberByToken(token);
        if (!member) {
          return errorResponse(ERROR_CODES.invalidToken, "Invalid member token.", 401);
        }

        // Replace any stale socket for the same member on reconnect.
        for (const existingWs of this.socketsForMember(member.id)) {
          try {
            existingWs.close(WS_CLOSE_REPLACED, "Replaced by new connection");
          } catch {
            // Ignore close errors.
          }
        }

        const pair = new WebSocketPair();
        const client = pair[0];
        const server = pair[1];
        this.ctx.acceptWebSocket(server, [member.id]);

        room.markConnected(member.id, true, now);
        await this.persist(now);
        this.broadcastSnapshot(now);

        return new Response(null, { status: 101, webSocket: client });
      }

      return errorResponse(ERROR_CODES.invalidRequest, "Not found.", 404);
    } catch (err) {
      if (err instanceof RelayError) {
        return errorResponse(err.code, err.message, httpStatusForRelayError(err));
      }
      return errorResponse(ERROR_CODES.internal, "Internal server error.", 500);
    }
  }

  async webSocketMessage(ws: WebSocket, message: string | ArrayBuffer): Promise<void> {
    const now = Date.now();
    if (typeof message !== "string") {
      this.sendToSocket(ws, {
        type: "error",
        code: ERROR_CODES.invalidRequest,
        message: "Binary WebSocket frames are not supported.",
      });
      return;
    }

    if (message === PING_TEXT) {
      try {
        ws.send(PONG_TEXT);
      } catch {
        // Ignore closed socket.
      }
      return;
    }

    const room = await this.ensureHydrated();
    const tag = this.ctx.getTags(ws)[0];

    if (tag && tag.startsWith("pending:")) {
      let authParsed: unknown;
      try {
        authParsed = JSON.parse(message);
      } catch {
        try {
          ws.close(WS_CLOSE_UNAUTHORIZED, "Expected auth frame.");
        } catch {
          // Ignore.
        }
        return;
      }
      const deadline = this.pendingAuthDeadlines.get(tag);
      const expired = typeof deadline === "number" && now > deadline;
      if (
        expired ||
        typeof authParsed !== "object" ||
        authParsed === null ||
        (authParsed as { type?: unknown }).type !== "auth" ||
        typeof (authParsed as { token?: unknown }).token !== "string"
      ) {
        this.pendingAuthDeadlines.delete(tag);
        try {
          ws.close(WS_CLOSE_UNAUTHORIZED, "Invalid or expired auth frame.");
        } catch {
          // Ignore.
        }
        return;
      }

      const authToken = (authParsed as { token: string }).token;
      const authRoom = await this.ensureHydrated();
      const member = authRoom?.findMemberByToken(authToken);
      if (!authRoom || !member) {
        this.pendingAuthDeadlines.delete(tag);
        try {
          ws.close(WS_CLOSE_UNAUTHORIZED, "Invalid member token.");
        } catch {
          // Ignore.
        }
        return;
      }

      // Replace any other existing socket for this member (including other
      // promoted-pending ones), then promote this socket's tag mapping.
      for (const existingWs of this.socketsForMember(member.id)) {
        if (existingWs === ws) continue;
        try {
          existingWs.close(WS_CLOSE_REPLACED, "Replaced by new connection");
        } catch {
          // Ignore.
        }
      }
      this.pendingAuthDeadlines.delete(tag);
      this.promotedMemberIds.set(tag, member.id);
      try {
        ws.serializeAttachment({ memberId: member.id });
      } catch {
        // Ignore; falls back to the in-memory promotedMemberIds map only.
      }
      authRoom.markConnected(member.id, true, now);
      await this.persist(now);
      this.broadcastSnapshot(now);
      return;
    }

    const memberId = this.resolveMemberId(ws);
    if (!room || !memberId) {
      this.sendToSocket(ws, {
        type: "error",
        code: ERROR_CODES.roomNotFound,
        message: "Room not found.",
      });
      return;
    }

    let parsed: unknown;
    try {
      parsed = JSON.parse(message);
    } catch {
      this.sendToSocket(ws, {
        type: "error",
        code: ERROR_CODES.invalidRequest,
        message: "Malformed JSON message.",
      });
      return;
    }

    if (!isClientMessage(parsed)) {
      this.sendToSocket(ws, {
        type: "error",
        code: ERROR_CODES.invalidRequest,
        message: "Unknown client message type.",
      });
      return;
    }

    try {
      switch (parsed.type) {
        case "ping": {
          this.sendToSocket(ws, {
            type: "pong",
            clientTimeMs: parsed.clientTimeMs ?? now,
            serverTimeMs: Date.now(),
          });
          break;
        }
        case "state:update": {
          const result = room.applyStateUpdate(memberId, parsed, now);
          if (result.structuralChange || now - this.lastHeartbeatPersistAtMs >= DO_HEARTBEAT_PERSIST_INTERVAL_MS) {
            await this.persist(now);
            this.lastHeartbeatPersistAtMs = now;
          } else {
            this.lastActivityAtMs = now;
          }
          if (result.ok === false) {
            this.sendToSocket(ws, {
              type: "error",
              code: result.code ?? ERROR_CODES.staleEpoch,
              message: result.message ?? "State is stale.",
              currentEpoch: result.currentEpoch,
            });
          } else if (!result.applied) {
            this.sendSnapshotTo(ws, memberId, now);
          } else if (result.broadcast) {
            this.broadcastSnapshot(now, result.explicitSeek);
          }
          break;
        }
        case "member:media": {
          room.updateMemberMediaKey(memberId, parsed.mediaKey, now);
          await this.persist(now);
          this.broadcastSnapshot(now);
          break;
        }
        case "room:resume_anyway": {
          const result = room.resumeAnyway(memberId, now);
          await this.persist(now);
          if (result.applied) {
            this.broadcastSnapshot(now);
          }
          break;
        }
        case "chat:send": {
          const chatMessage = room.addChatMessage(memberId, parsed.text, now);
          await this.persist(now);
          this.broadcastRaw({ type: "chat:message", message: chatMessage });
          break;
        }
        case "room:control": {
          const result = room.applyControl(memberId, parsed, now);
          await this.persist(now);
          if (!result.applied) {
            this.sendSnapshotTo(ws, memberId, now);
          } else {
            if (result.kickedMemberId) {
              for (const kickedWs of this.socketsForMember(result.kickedMemberId)) {
                this.sendToSocket(kickedWs, { type: "room:ended", reason: "kicked" });
                try {
                  kickedWs.close(WS_CLOSE_KICKED, "Kicked by host");
                } catch {
                  // Ignore.
                }
              }
            }
            this.broadcastSnapshot(now, result.explicitSeek);
          }
          break;
        }
        case "room:leave": {
          room.leave(memberId, now);
          await this.persist(now);
          try {
            ws.close(1000, "Left room");
          } catch {
            // Ignore.
          }
          if (room.isEnded) {
            this.broadcastRaw({ type: "room:ended", reason: "empty" });
            for (const sock of this.ctx.getWebSockets()) {
              try {
                sock.close(WS_CLOSE_ROOM_ENDED, "Room ended");
              } catch {
                // Ignore.
              }
            }
            await this.ctx.storage.deleteAll();
            this.room = null;
          } else {
            this.broadcastSnapshot(now);
          }
          break;
        }
        case "room:end": {
          room.end(memberId);
          await this.persist(now);
          this.broadcastRaw({ type: "room:ended", reason: "host_ended" });
          for (const sock of this.ctx.getWebSockets()) {
            try {
              sock.close(WS_CLOSE_ROOM_ENDED, "Room ended");
            } catch {
              // Ignore.
            }
          }
          await this.ctx.storage.deleteAll();
          this.room = null;
          break;
        }
      }
    } catch (err) {
      if (err instanceof RelayError) {
        this.sendToSocket(ws, {
          type: "error",
          code: err.code,
          message: err.message,
        });
      } else {
        this.sendToSocket(ws, {
          type: "error",
          code: ERROR_CODES.internal,
          message: "Internal server error.",
        });
      }
    }
  }

  private async handleSocketClosed(ws: WebSocket): Promise<void> {
    const now = Date.now();
    const tag = this.ctx.getTags(ws)[0];
    if (tag && tag.startsWith("pending:")) {
      this.pendingAuthDeadlines.delete(tag);
      this.promotedMemberIds.delete(tag);
      return;
    }

    const room = await this.ensureHydrated();
    const memberId = this.resolveMemberId(ws);
    if (!room || !memberId) return;

    // If the member already has a replacement socket open, stay connected.
    const stillOpen = this.socketsForMember(memberId).some((sock) => sock !== ws);
    if (stillOpen) return;

    room.markConnected(memberId, false, now);
    await this.persist(now);
    this.broadcastSnapshot(now);
  }

  async webSocketClose(
    ws: WebSocket,
    _code: number,
    _reason: string,
    _wasClean: boolean,
  ): Promise<void> {
    await this.handleSocketClosed(ws);
  }

  async webSocketError(ws: WebSocket, _error: unknown): Promise<void> {
    await this.handleSocketClosed(ws);
  }

  async alarm(): Promise<void> {
    const now = Date.now();
    const room = await this.ensureHydrated();

    if (!room || room.isEnded) {
      await this.ctx.storage.deleteAll();
      this.room = null;
      return;
    }

    const failover = room.checkHostFailover(now);
    if (failover.changed) {
      await this.persist(now);
      this.broadcastSnapshot(now);
      if (room.isEnded) {
        this.broadcastRaw({ type: "room:ended", reason: "empty" });
        for (const sock of this.ctx.getWebSockets()) {
          try {
            sock.close(WS_CLOSE_ROOM_ENDED, "Room ended");
          } catch {
            // Ignore.
          }
        }
        await this.ctx.storage.deleteAll();
        this.room = null;
        return;
      }
    }

    if (this.ctx.getWebSockets().length > 0) {
      const nextDeadline = room.getNextDeadlineMs();
      const alarmAt = nextDeadline !== null ? Math.min(nextDeadline, now + ROOM_IDLE_TIMEOUT_MS) : now + ROOM_IDLE_TIMEOUT_MS;
      await this.ctx.storage.setAlarm(alarmAt);
      return;
    }

    if (now - this.lastActivityAtMs >= ROOM_IDLE_TIMEOUT_MS) {
      this.room = null;
      await this.ctx.storage.deleteAll();
      return;
    }

    const nextDeadline = room.getNextDeadlineMs();
    const idleDeadline = this.lastActivityAtMs + ROOM_IDLE_TIMEOUT_MS;
    const alarmAt = nextDeadline !== null ? Math.min(nextDeadline, idleDeadline) : idleDeadline;
    await this.ctx.storage.setAlarm(alarmAt);
  }
}
