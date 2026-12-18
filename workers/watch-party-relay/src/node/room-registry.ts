import type { WebSocket } from "ws";
import {
  ERROR_CODES,
  NODE_ROOM_SWEEP_INTERVAL_MS,
  PING_TEXT,
  PONG_TEXT,
  ROOM_IDLE_TIMEOUT_MS,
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

interface ManagedRoom {
  state: RoomState;
  sockets: Map<WebSocket, string>;
  lastActivityAtMs: number;
}

export class RoomRegistry {
  private readonly rooms = new Map<string, ManagedRoom>();
  private sweepTimer: ReturnType<typeof setInterval> | null = null;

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

  private broadcastRaw(managed: ManagedRoom, message: ServerMessage): void {
    const payload = JSON.stringify(message);
    for (const ws of managed.sockets.keys()) {
      if (ws.readyState !== ws.OPEN) continue;
      try {
        ws.send(payload);
      } catch {
        // Ignore closed socket.
      }
    }
  }

  private broadcastSnapshot(managed: ManagedRoom, now: number, explicitSeek = false): void {
    for (const [ws, memberId] of managed.sockets.entries()) {
      if (!managed.state.findMember(memberId)) continue;
      this.sendSnapshotTo(managed, ws, memberId, now, explicitSeek);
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
    this.sendToSocket(ws, msg);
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
    };
  }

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

  attachSocket(rawCode: string, memberId: string, ws: WebSocket, now = Date.now()): void {
    const managed = this.getRoom(rawCode);
    if (managed.state.isEnded) {
      ws.close(4001, "Room ended");
      return;
    }

    // Close any stale socket for the same member on reconnect.
    for (const [existingWs, existingMemberId] of managed.sockets.entries()) {
      if (existingMemberId === memberId && existingWs !== ws) {
        managed.sockets.delete(existingWs);
        try {
          existingWs.close(4000, "Replaced by new connection");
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

  handleMessage(
    rawCode: string,
    memberId: string,
    ws: WebSocket,
    raw: string,
    now = Date.now(),
  ): void {
    if (raw === PING_TEXT) {
      if (ws.readyState === ws.OPEN) {
        ws.send(PONG_TEXT);
      }
      return;
    }

    const code = normalizeRoomCode(rawCode);
    const managed = this.rooms.get(code);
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
          const result = managed.state.applyControl(memberId, parsed, now);
          if (!result.applied) {
            this.sendSnapshotTo(managed, ws, memberId, now);
          } else {
            if (result.kickedMemberId) {
              for (const [sock, sockMemberId] of managed.sockets.entries()) {
                if (sockMemberId === result.kickedMemberId) {
                  this.sendToSocket(sock, { type: "room:ended", reason: "kicked" });
                  managed.sockets.delete(sock);
                  try {
                    sock.close(4003, "Kicked by host");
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
              sock.close(1000, "Room ended");
            } catch {
              // Ignore.
            }
          }
          managed.sockets.clear();
          this.rooms.delete(code);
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

  handleDisconnect(rawCode: string, memberId: string, ws: WebSocket, now = Date.now()): void {
    const code = normalizeRoomCode(rawCode);
    const managed = this.rooms.get(code);
    if (!managed) return;

    const tracked = managed.sockets.get(ws);
    if (!tracked) return;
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

  closeAll(): void {
    this.stopSweepTimer();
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
