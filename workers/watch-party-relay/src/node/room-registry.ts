import type { WebSocket } from "ws";
import {
  ERROR_CODES,
  NODE_ROOM_SWEEP_INTERVAL_MS,
  PENDING_AUTH_TIMEOUT_MS,
  PING_TEXT,
  PONG_TEXT,
  PROTOCOL_VERSION,
  ROOM_IDLE_TIMEOUT_MS,
  WS_CLOSE_KICKED,
  WS_CLOSE_REPLACED,
  WS_CLOSE_ROOM_ENDED,
  WS_CLOSE_UNAUTHORIZED,
} from "../core/constants.js";
import type {
  CreateRoomRequest,
  CreateRoomResponse,
  JoinRoomRequest,
  JoinRoomResponse,
  ServerMessage,
} from "../core/protocol.js";
import { isClientMessage } from "../core/protocol.js";
import { RelayError, RoomState } from "../core/room-state.js";
import { generateRoomCode, normalizeRoomCode } from "../core/tokens.js";

// Outbound-buffer backpressure guard: a socket this far behind on writes is
// either stalled or malicious; drop droppable (snapshot/heartbeat-ish)
// frames to it and close it outright if a non-droppable frame also can't go out.
const MAX_WS_BUFFERED_BYTES = 1 * 1024 * 1024; // 1 MiB

// How often we sweep all rooms for an elapsed host-failover grace period.
const FAILOVER_SWEEP_INTERVAL_MS = 2_000;

interface ManagedRoom {
  state: RoomState;
  sockets: Map<WebSocket, string>;
  lastActivityAtMs: number;
}

interface PendingAuth {
  roomCode: string;
  timer: ReturnType<typeof setTimeout>;
}

export class RoomRegistry {
  private readonly rooms = new Map<string, ManagedRoom>();
  private sweepTimer: ReturnType<typeof setInterval> | null = null;
  private failoverTimer: ReturnType<typeof setInterval> | null = null;
  // Sockets that have completed the WS upgrade (v2, no ?token= query) but
  // have not yet sent a valid {type:"auth",token} first frame.
  private readonly pending = new Map<WebSocket, PendingAuth>();

  get size(): number {
    return this.rooms.size;
  }

  private getRoom(rawCode: string): ManagedRoom {
    const code = normalizeRoomCode(rawCode);
    const managed = this.rooms.get(code);
    if (!managed) {
      throw new RelayError(ERROR_CODES.roomNotFound, "Room not found.");
    }
    return managed;
  }

  private allocateRoomCode(): string {
    for (let attempt = 0; attempt < 16; attempt++) {
      const code = generateRoomCode();
      if (!this.rooms.has(code)) return code;
    }
    throw new RelayError(ERROR_CODES.internal, "Unable to allocate unique room code.");
  }

  private sendToSocket(ws: WebSocket, message: ServerMessage): void {
    if (ws.readyState !== ws.OPEN) return;
    try {
      ws.send(JSON.stringify(message));
    } catch {
      // Ignore closed socket; disconnect handler cleans up.
    }
  }

  // Sends a pre-serialized payload while honoring backpressure: `droppable`
  // frames (snapshots, heartbIoats-equivalent) are silently skipped for a
  // backed-up socket instead of growing its buffer further; a non-droppable
  // frame instead closes the stalled socket.
  private sendRawGuarded(ws: WebSocket, payload: string, droppable: boolean): void {
    if (ws.readyState !== ws.OPEN) return;
    if (ws.bufferedAmount > MAX_WS_BUFFERED_BYTES) {
      if (droppable) return;
      try {
        ws.close(1008, "Backpressure: socket buffer exceeded limit");
      } catch {
        // Ignore.
      }
      return;
    }
    try {
      ws.send(payload);
    } catch {
      // Ignore closed socket.
    }
  }

  private broadcastRaw(managed: ManagedRoom, message: ServerMessage): void {
    const payload = JSON.stringify(message);
    const droppable = message.type === "state:snapshot";
    for (const ws of managed.sockets.keys()) {
      this.sendRawGuarded(ws, payload, droppable);
    }
  }

  private broadcastSnapshot(managed: ManagedRoom, now: number, explicitSeek = false): void {
    if (managed.sockets.size === 0) return;
    const prepared = managed.state.prepareBroadcastSnapshot(now, explicitSeek);
    for (const [ws, memberId] of managed.sockets.entries()) {
      if (!prepared.memberIds.has(memberId)) continue;
      this.sendRawGuarded(ws, prepared.serializeFor(memberId), true);
    }
  }

  private sendSnapshotTo(
    managed: ManagedRoom,
    ws: WebSocket,
    memberId: string,
    now: number,
    explicitSeek = false,
  ): void {
    if (!managed.state.findMember(memberId)) return;
    const msg: ServerMessage = explicitSeek
      ? {
          type: "state:snapshot",
          snapshot: managed.state.buildSnapshot(memberId, now),
          relayElapsedMs: 0,
          explicitSeek: true,
        }
      : {
          type: "state:snapshot",
          snapshot: managed.state.buildSnapshot(memberId, now),
          relayElapsedMs: 0,
        };
    this.sendRawGuarded(ws, JSON.stringify(msg), true);
  }

  createRoom(request: CreateRoomRequest, now = Date.now()): CreateRoomResponse {
    const roomCode = this.allocateRoomCode();
    const { room, hostMemberId, hostToken } = RoomState.create(request, now, roomCode);

    const managed: ManagedRoom = {
      state: room,
      sockets: new Map(),
      lastActivityAtMs: now,
    };
    this.rooms.set(roomCode, managed);

    return {
      roomCode: room.roomCode,
      joinToken: room.joinToken,
      inviteCode: room.inviteCode,
      memberId: hostMemberId,
      memberToken: hostToken,
      snapshot: room.buildSnapshot(hostMemberId, now),
      protocolVersion: PROTOCOL_VERSION,
    };
  }

  joinRoom(rawCode: string, request: JoinRoomRequest, now = Date.now()): JoinRoomResponse {
    const managed = this.getRoom(rawCode);
    const { memberId, token } = managed.state.join(
      request.displayName,
      request.joinToken ?? "",
      now,
      request.memberToken,
    );
    managed.lastActivityAtMs = now;
    this.broadcastSnapshot(managed, now);

    return {
      memberId,
      memberToken: token,
      snapshot: managed.state.buildSnapshot(memberId, now),
      protocolVersion: PROTOCOL_VERSION,
    };
  }

  /** v1: eager auth via `?token=` query param at HTTP-upgrade time. */
  validateWsAuth(rawCode: string, token: string): { roomCode: string; memberId: string } {
    const managed = this.getRoom(rawCode);
    if (managed.state.isEnded) {
      throw new RelayError(ERROR_CODES.roomEnded, "This room has ended.");
    }
    const member = managed.state.findMemberByToken(token);
    if (!member) {
      throw new RelayError(ERROR_CODES.invalidToken, "Invalid member token.");
    }
    return { roomCode: managed.state.roomCode, memberId: member.id };
  }

  /** v2: pre-flight check at HTTP-upgrade time when no `?token=` query param is present. */
  checkRoomJoinableForPendingAuth(rawCode: string): void {
    const managed = this.getRoom(rawCode);
    if (managed.state.isEnded) {
      throw new RelayError(ERROR_CODES.roomEnded, "This room has ended.");
    }
  }

  attachSocket(rawCode: string, memberId: string, ws: WebSocket, now = Date.now()): void {
    const managed = this.getRoom(rawCode);
    if (managed.state.isEnded) {
      ws.close(WS_CLOSE_ROOM_ENDED, "Room ended");
      return;
    }

    // Close any stale socket for the same member on reconnect.
    for (const [existingWs, existingMemberId] of managed.sockets.entries()) {
      if (existingMemberId === memberId && existingWs !== ws) {
        managed.sockets.delete(existingWs);
        try {
          existingWs.close(WS_CLOSE_REPLACED, "Replaced by new connection");
        } catch {
          // Ignore.
        }
      }
    }

    managed.sockets.set(ws, memberId);
    managed.state.markConnected(memberId, true, now);
    managed.lastActivityAtMs = now;
    this.broadcastSnapshot(managed, now);
  }

  /** v2: register a socket that has completed the WS upgrade but is not yet authenticated. */
  attachPendingSocket(rawCode: string, ws: WebSocket): void {
    const code = normalizeRoomCode(rawCode);
    const timer = setTimeout(() => {
      this.pending.delete(ws);
      try {
        ws.close(WS_CLOSE_UNAUTHORIZED, "Authentication timed out");
      } catch {
        // Ignore.
      }
    }, PENDING_AUTH_TIMEOUT_MS);
    timer.unref?.();
    this.pending.set(ws, { roomCode: code, timer });
  }

  private findMemberIdForSocket(rawCode: string, ws: WebSocket): string | undefined {
    const code = normalizeRoomCode(rawCode);
    return this.rooms.get(code)?.sockets.get(ws);
  }

  /** Single entry point server.ts routes every WS text frame through, regardless of v1/v2 auth path. */
  handleSocketMessage(rawCode: string, ws: WebSocket, raw: string, now = Date.now()): void {
    const pendingAuth = this.pending.get(ws);
    if (pendingAuth) {
      this.handlePendingMessage(pendingAuth, ws, raw, now);
      return;
    }
    const memberId = this.findMemberIdForSocket(rawCode, ws);
    if (!memberId) return;
    this.handleMessage(rawCode, memberId, ws, raw, now);
  }

  private handlePendingMessage(pendingAuth: PendingAuth, ws: WebSocket, raw: string, now: number): void {
    if (raw === PING_TEXT) {
      if (ws.readyState === ws.OPEN) ws.send(PONG_TEXT);
      return;
    }

    let parsed: unknown;
    try {
      parsed = JSON.parse(raw);
    } catch {
      this.rejectPending(pendingAuth, ws);
      return;
    }

    if (!isClientMessage(parsed) || parsed.type !== "auth") {
      this.rejectPending(pendingAuth, ws);
      return;
    }

    let auth: { roomCode: string; memberId: string };
    try {
      auth = this.validateWsAuth(pendingAuth.roomCode, parsed.token);
    } catch {
      this.rejectPending(pendingAuth, ws);
      return;
    }

    clearTimeout(pendingAuth.timer);
    this.pending.delete(ws);
    this.attachSocket(auth.roomCode, auth.memberId, ws, now);
  }

  private rejectPending(pendingAuth: PendingAuth, ws: WebSocket): void {
    clearTimeout(pendingAuth.timer);
    this.pending.delete(ws);
    try {
      ws.close(WS_CLOSE_UNAUTHORIZED, "Unauthorized");
    } catch {
      // Ignore.
    }
  }

  handleMessage(
    rawCode: string,
    memberId: string,
    ws: WebSocket,
    raw: string,
    now = Date.now(),
  ): void {
    const code = normalizeRoomCode(rawCode);
    const managed = this.rooms.get(code);

    if (raw === PING_TEXT) {
      if (ws.readyState === ws.OPEN) {
        ws.send(PONG_TEXT);
      }
      if (managed) managed.lastActivityAtMs = now;
      return;
    }

    if (!managed) {
      this.sendToSocket(ws, {
        type: "error",
        code: ERROR_CODES.roomNotFound,
        message: "Room not found.",
      });
      return;
    }

    let parsed: unknown;
    try {
      parsed = JSON.parse(raw);
    } catch {
      this.sendToSocket(ws, {
        type: "error",
        code: ERROR_CODES.invalidRequest,
        message: "Malformed JSON message.",
      });
      return;
    }

    // Clock-sync ping: answer directly, ahead of the isClientMessage allowlist,
    // so this works whether or not "ping" has also landed in
    // core/protocol.ts's CLIENT_MESSAGE_TYPES. Never persists / touches room
    // state beyond the activity timestamp. Plain-text ping/pong (CF parity)
    // is handled above; this covers the JSON {type:"ping",clientTimeMs} form
    // WatchPartyRelayClient actually sends for NTP-style clock-offset sync.
    if (
      typeof parsed === "object" &&
      parsed !== null &&
      (parsed as { type?: unknown }).type === "ping"
    ) {
      const rawClientTimeMs = (parsed as { clientTimeMs?: unknown }).clientTimeMs;
      const clientTimeMs =
        typeof rawClientTimeMs === "number" && Number.isFinite(rawClientTimeMs)
          ? rawClientTimeMs
          : Date.now();
      if (ws.readyState === ws.OPEN) {
        try {
          ws.send(JSON.stringify({ type: "pong", clientTimeMs, serverTimeMs: Date.now() }));
        } catch {
          // Ignore closed socket.
        }
      }
      managed.lastActivityAtMs = now;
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

    managed.lastActivityAtMs = now;

    try {
      switch (parsed.type) {
        case "state:update": {
          const result = managed.state.applyStateUpdate(memberId, parsed, now);
          if (!result.applied) {
            if (result.code === ERROR_CODES.staleEpoch) {
              this.sendToSocket(ws, {
                type: "error",
                code: result.code,
                message: result.message ?? "State is stale",
                currentEpoch: result.currentEpoch,
              });
            }
            this.sendSnapshotTo(managed, ws, memberId, now);
          } else if (result.broadcast) {
            this.broadcastSnapshot(managed, now, result.explicitSeek);
          }
          break;
        }
        case "chat:send": {
          const message = managed.state.addChatMessage(memberId, parsed.text, now);
          this.broadcastRaw(managed, { type: "chat:message", message });
          break;
        }
        case "room:control": {
          const result = managed.state.applyControl(memberId, parsed, now, parsed.baseEpoch);
          if (!result.applied) {
            if (result.code === ERROR_CODES.staleEpoch) {
              this.sendToSocket(ws, {
                type: "error",
                code: result.code,
                message: result.message ?? "State is stale",
                currentEpoch: result.currentEpoch,
              });
            }
            this.sendSnapshotTo(managed, ws, memberId, now);
          } else {
            if (result.kickedMemberId) {
              for (const [sock, sockMemberId] of managed.sockets.entries()) {
                if (sockMemberId === result.kickedMemberId) {
                  this.sendToSocket(sock, { type: "room:ended", reason: "kicked" });
                  managed.sockets.delete(sock);
                  try {
                    sock.close(WS_CLOSE_KICKED, "Kicked by host");
                  } catch {
                    // Ignore.
                  }
                }
              }
            }
            this.broadcastSnapshot(managed, now, result.explicitSeek);
          }
          break;
        }
        case "room:resume_anyway": {
          const result = managed.state.resumeAnyway(memberId, now);
          if (result.applied) {
            this.broadcastSnapshot(managed, now, result.explicitSeek);
          } else {
            this.sendSnapshotTo(managed, ws, memberId, now);
          }
          break;
        }
        case "member:media": {
          const changed = managed.state.updateMemberMediaKey(memberId, parsed.mediaKey, now);
          if (changed) {
            this.broadcastSnapshot(managed, now);
          }
          break;
        }
        case "room:leave": {
          managed.state.leave(memberId, now);
          managed.sockets.delete(ws);
          try {
            ws.close(1000, "Left room");
          } catch {
            // Ignore.
          }
          if (managed.state.isEnded) {
            this.broadcastRaw(managed, { type: "room:ended", reason: "empty" });
            this.rooms.delete(code);
          } else {
            this.broadcastSnapshot(managed, now);
          }
          break;
        }
        case "room:end": {
          managed.state.end(memberId);
          this.broadcastRaw(managed, { type: "room:ended", reason: "host_ended" });
          for (const sock of managed.sockets.keys()) {
            try {
              sock.close(WS_CLOSE_ROOM_ENDED, "Room ended");
            } catch {
              // Ignore.
            }
          }
          managed.sockets.clear();
          this.rooms.delete(code);
          break;
        }
        case "auth": {
          // Already-authenticated socket re-sent auth; no-op ack via snapshot.
          this.sendSnapshotTo(managed, ws, memberId, now);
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

  handleDisconnect(rawCode: string, ws: WebSocket, now = Date.now()): void {
    const pendingAuth = this.pending.get(ws);
    if (pendingAuth) {
      clearTimeout(pendingAuth.timer);
      this.pending.delete(ws);
      return;
    }

    const code = normalizeRoomCode(rawCode);
    const managed = this.rooms.get(code);
    if (!managed) return;

    const memberId = managed.sockets.get(ws);
    if (memberId === undefined) return;
    managed.sockets.delete(ws);

    // If the member already has a replacement socket attached, stay connected.
    for (const activeMemberId of managed.sockets.values()) {
      if (activeMemberId === memberId) return;
    }

    managed.state.markConnected(memberId, false, now);
    managed.lastActivityAtMs = now;
    this.broadcastSnapshot(managed, now);
  }

  sweepIdleRooms(now = Date.now()): number {
    let removed = 0;
    for (const [code, managed] of this.rooms.entries()) {
      if (managed.state.isEnded) {
        this.rooms.delete(code);
        removed += 1;
        continue;
      }
      if (managed.sockets.size === 0 && now - managed.lastActivityAtMs >= ROOM_IDLE_TIMEOUT_MS) {
        this.rooms.delete(code);
        removed += 1;
      }
    }
    return removed;
  }

  /** Periodic sweep promoting a new host once a disconnected host's grace period has elapsed. */
  sweepHostFailovers(now = Date.now()): number {
    let changedCount = 0;
    for (const managed of this.rooms.values()) {
      const result = managed.state.checkHostFailover(now);
      if (result.changed) {
        changedCount += 1;
        this.broadcastSnapshot(managed, now);
      }
    }
    return changedCount;
  }

  startSweepTimer(intervalMs = NODE_ROOM_SWEEP_INTERVAL_MS): void {
    if (this.sweepTimer) return;
    this.sweepTimer = setInterval(() => {
      this.sweepIdleRooms();
    }, intervalMs);
    this.sweepTimer.unref();
  }

  stopSweepTimer(): void {
    if (!this.sweepTimer) return;
    clearInterval(this.sweepTimer);
    this.sweepTimer = null;
  }

  startFailoverSweepTimer(intervalMs = FAILOVER_SWEEP_INTERVAL_MS): void {
    if (this.failoverTimer) return;
    this.failoverTimer = setInterval(() => {
      this.sweepHostFailovers();
    }, intervalMs);
    this.failoverTimer.unref();
  }

  stopFailoverSweepTimer(): void {
    if (!this.failoverTimer) return;
    clearInterval(this.failoverTimer);
    this.failoverTimer = null;
  }

  closeAll(): void {
    this.stopSweepTimer();
    this.stopFailoverSweepTimer();
    for (const pendingAuth of this.pending.values()) {
      clearTimeout(pendingAuth.timer);
    }
    this.pending.clear();
    for (const managed of this.rooms.values()) {
      for (const ws of managed.sockets.keys()) {
        try {
          ws.close(1001, "Server shutting down");
        } catch {
          // Ignore.
        }
      }
      managed.sockets.clear();
    }
    this.rooms.clear();
  }
}
