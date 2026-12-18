import { DurableObject } from "cloudflare:workers";
import {
  ERROR_CODES,
  PING_TEXT,
  PONG_TEXT,
  ROOM_IDLE_TIMEOUT_MS,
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

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    this.ctx.setWebSocketAutoResponse(
      new WebSocketRequestResponsePair(PING_TEXT, PONG_TEXT),
    );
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
    await this.ctx.storage.setAlarm(now + ROOM_IDLE_TIMEOUT_MS);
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
      const memberId = this.ctx.getTags(ws)[0];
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
        const member = room.findMemberByToken(token);
        if (!member) {
          return errorResponse(ERROR_CODES.invalidToken, "Invalid member token.", 401);
        }

        // Replace any stale socket for the same member on reconnect.
        for (const existingWs of this.ctx.getWebSockets(member.id)) {
          try {
            existingWs.close(4000, "Replaced by new connection");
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
    const memberId = this.ctx.getTags(ws)[0];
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
        case "state:update": {
          const result = room.applyStateUpdate(memberId, parsed, now);
          await this.persist(now);
          if (!result.applied) {
            this.sendSnapshotTo(ws, memberId, now);
          } else if (result.broadcast) {
            this.broadcastSnapshot(now, result.explicitSeek);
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
              for (const kickedWs of this.ctx.getWebSockets(result.kickedMemberId)) {
                this.sendToSocket(kickedWs, { type: "room:ended", reason: "kicked" });
                try {
                  kickedWs.close(4003, "Kicked by host");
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
              sock.close(1000, "Room ended");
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
    const room = await this.ensureHydrated();
    const memberId = this.ctx.getTags(ws)[0];
    if (!room || !memberId) return;

    // If the member already has a replacement socket open, stay connected.
    const stillOpen = this.ctx.getWebSockets(memberId).some((sock) => sock !== ws);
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

    if (this.ctx.getWebSockets().length > 0) {
      await this.ctx.storage.setAlarm(now + ROOM_IDLE_TIMEOUT_MS);
      return;
    }

    if (now - this.lastActivityAtMs >= ROOM_IDLE_TIMEOUT_MS) {
      this.room = null;
      await this.ctx.storage.deleteAll();
      return;
    }

    await this.ctx.storage.setAlarm(this.lastActivityAtMs + ROOM_IDLE_TIMEOUT_MS);
  }
}
