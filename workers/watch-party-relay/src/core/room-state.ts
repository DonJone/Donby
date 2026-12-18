// Pure, runtime-agnostic Watch Party room logic. No I/O, no timers, no
// Workers-specific or Node-specific globals other than `crypto` (available
// as a global in both Cloudflare Workers and modern Node.js).
//
// Both `src/cf/room-durable-object.ts` and `src/node/room-registry.ts` wrap
// an instance of `RoomState` per room; this file owns all the membership,
// permission, arbitration, playback-projection, and chat-history rules so
// the two runtimes cannot drift apart.

import {
  CHAT_RATE_LIMIT_WINDOW_MS,
  ERROR_CODES,
  MAX_CHAT_MESSAGE_LENGTH,
  MAX_CHAT_MESSAGES_PER_WINDOW,
  MAX_DISPLAY_NAME_LENGTH,
  MAX_MEMBERS_PER_ROOM,
  MAX_PLAYBACK_RATE,
  MAX_RECENT_CHAT_MESSAGES,
  MIN_PLAYBACK_RATE,
  SHARED_CONTROL_ARBITRATION_MS,
} from "./constants.js";
import type {
  ChatMessageSnapshot,
  ControlMode,
  CreateRoomRequest,
  MemberRole,
  PlaybackState,
  RoomControlAction,
  RoomMemberSnapshot,
  StateUpdateMessage,
  WatchPartyMediaDescriptor,
  WatchPartyRoomSnapshot,
} from "./protocol.js";
import { isControlMode, normalizeMediaDescriptor } from "./protocol.js";
import {
  buildInviteCode,
  generateChatMessageId,
  generateMemberId,
  generateRoomCode,
  generateToken,
  timingSafeEqual,
} from "./tokens.js";

export class RelayError extends Error {
  constructor(
    public readonly code: (typeof ERROR_CODES)[keyof typeof ERROR_CODES],
    message: string,
  ) {
    super(message);
    this.name = "RelayError";
  }
}

export interface Member {
  id: string;
  token: string;
  displayName: string;
  role: MemberRole;
  isConnected: boolean;
  isBuffering: boolean;
  reportedPositionSeconds: number;
  reportedAtMs: number;
  chatTimestampsMs: number[];
}

export interface RoomStateData {
  roomCode: string;
  joinToken: string;
  controlMode: ControlMode;
  isLocked: boolean;
  hostMemberId: string;
  epoch: number;
  media: WatchPartyMediaDescriptor | null;
  playbackState: PlaybackState;
  positionSeconds: number;
  playbackRate: number;
  lastUpdateAtMs: number;
  pauseOnMemberBuffering: boolean;
  lastControlAtMs: number | null;
  lastControlMemberId: string | null;
  members: Member[];
  recentChat: ChatMessageSnapshot[];
  ended: boolean;
}

export interface ControlApplyResult {
  readonly applied: boolean;
  readonly explicitSeek: boolean;
  readonly kickedMemberId: string | null;
}

export interface StateUpdateResult {
  readonly applied: boolean;
  readonly explicitSeek: boolean;
  readonly broadcast: boolean;
}

// Strip ASCII control characters (except \t, \n, \r which are normalized to spaces).
const CONTROL_CHARS_RE = /[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F]/g;
const LINE_BREAK_OR_TAB_RE = /[\t\r\n]+/g;

export function sanitizeText(text: string, maxLength: number): string {
  const cleaned = text
    .replace(CONTROL_CHARS_RE, "")
    .replace(LINE_BREAK_OR_TAB_RE, " ")
    .trim();
  return cleaned.length > maxLength ? cleaned.slice(0, maxLength) : cleaned;
}

export class RoomState {
  private data: RoomStateData;

  private constructor(data: RoomStateData) {
    this.data = data;
  }

  static create(
    request: CreateRoomRequest,
    now: number,
    assignedRoomCode?: string,
  ): { room: RoomState; hostMemberId: string; hostToken: string } {
    const controlMode: ControlMode = request.controlMode ?? "shared";
    if (!isControlMode(controlMode)) {
      throw new RelayError(ERROR_CODES.invalidRequest, "Invalid controlMode.");
    }

    const media = request.media ? normalizeMediaDescriptor(request.media) : null;
    if (request.media !== undefined && request.media !== null && media === null) {
      throw new RelayError(ERROR_CODES.invalidRequest, "Invalid media descriptor.");
    }

    const roomCode = assignedRoomCode ?? generateRoomCode();
    const joinToken = generateToken();
    const hostMemberId = generateMemberId();
    const hostToken = generateToken();

    const host: Member = {
      id: hostMemberId,
      token: hostToken,
      displayName: sanitizeText(request.displayName ?? "", MAX_DISPLAY_NAME_LENGTH) || "Host",
      role: "host",
      isConnected: false,
      isBuffering: false,
      reportedPositionSeconds: 0,
      reportedAtMs: now,
      chatTimestampsMs: [],
    };

    const room = new RoomState({
      roomCode,
      joinToken,
      controlMode,
      isLocked: false,
      hostMemberId,
      epoch: 0,
      media,
      playbackState: "paused",
      positionSeconds: 0,
      playbackRate: 1,
      lastUpdateAtMs: now,
      pauseOnMemberBuffering: request.pauseOnMemberBuffering ?? true,
      lastControlAtMs: null,
      lastControlMemberId: null,
      members: [host],
      recentChat: [],
      ended: false,
    });

    return { room, hostMemberId, hostToken };
  }

  static fromData(data: RoomStateData): RoomState {
    return new RoomState(data);
  }

  toData(): RoomStateData {
    return this.data;
  }

  get roomCode(): string {
    return this.data.roomCode;
  }

  get joinToken(): string {
    return this.data.joinToken;
  }

  get hostMemberId(): string {
    return this.data.hostMemberId;
  }

  get isEnded(): boolean {
    return this.data.ended;
  }

  get inviteCode(): string {
    return buildInviteCode(this.data.roomCode, this.data.joinToken);
  }

  get memberCount(): number {
    return this.data.members.length;
  }

  get connectedMemberCount(): number {
    return this.data.members.filter((m) => m.isConnected).length;
  }

  findMemberByToken(token: string): Member | undefined {
    if (!token) return undefined;
    return this.data.members.find((m) => timingSafeEqual(m.token, token));
  }

  findMember(memberId: string): Member | undefined {
    return this.data.members.find((m) => m.id === memberId);
  }

  validateJoinToken(token: string): boolean {
    if (!token) return false;
    return timingSafeEqual(this.data.joinToken, token);
  }

  // -- membership ----------------------------------------------------------

  join(
    displayName: string,
    joinToken: string,
    now: number,
    existingMemberToken?: string,
  ): { memberId: string; token: string; reconnected: boolean } {
    if (this.data.ended) {
      throw new RelayError(ERROR_CODES.roomEnded, "This room has ended.");
    }

    // Reconnect path: preserve existing memberId and memberToken even if locked or at capacity.
    if (existingMemberToken) {
      const existing = this.findMemberByToken(existingMemberToken);
      if (existing) {
        const sanitized = sanitizeText(displayName ?? "", MAX_DISPLAY_NAME_LENGTH);
        if (sanitized) {
          existing.displayName = sanitized;
        }
        return { memberId: existing.id, token: existing.token, reconnected: true };
      }
    }

    if (!this.validateJoinToken(joinToken)) {
      throw new RelayError(ERROR_CODES.invalidToken, "Invalid join token.");
    }
    if (this.data.isLocked) {
      throw new RelayError(ERROR_CODES.locked, "This room is locked by the host.");
    }
    if (this.data.members.length >= MAX_MEMBERS_PER_ROOM) {
      throw new RelayError(ERROR_CODES.roomFull, "This room is full.");
    }

    const memberId = generateMemberId();
    const token = generateToken();
    this.data.members.push({
      id: memberId,
      token,
      displayName: sanitizeText(displayName ?? "", MAX_DISPLAY_NAME_LENGTH) || "Member",
      role: "member",
      isConnected: false,
      isBuffering: false,
      reportedPositionSeconds: this.projectPositionSeconds(now),
      reportedAtMs: now,
      chatTimestampsMs: [],
    });
    return { memberId, token, reconnected: false };
  }

  markConnected(memberId: string, isConnected: boolean, now?: number): boolean {
    const member = this.findMember(memberId);
    if (!member) return false;
    member.isConnected = isConnected;
    if (!isConnected) {
      member.isBuffering = false;
      return this.recomputeBuffering(now ?? Date.now());
    }
    return false;
  }

  leave(memberId: string, now: number): void {
    const index = this.data.members.findIndex((m) => m.id === memberId);
    if (index === -1) return;
    const wasHost = this.data.members[index]!.role === "host";
    this.data.members.splice(index, 1);
    if (wasHost) {
      const next = this.data.members.find((m) => m.isConnected) ?? this.data.members[0];
      if (next) {
        next.role = "host";
        this.data.hostMemberId = next.id;
      } else {
        this.data.ended = true;
      }
    }
    this.recomputeBuffering(now);
  }

  // -- playback projection ---------------------------------------------------

  projectPositionSeconds(now: number): number {
    if (this.data.playbackState !== "playing") return this.data.positionSeconds;
    const elapsedSeconds = ((now - this.data.lastUpdateAtMs) / 1000) * this.data.playbackRate;
    return Math.max(0, this.data.positionSeconds + elapsedSeconds);
  }

  private freezeAt(now: number): void {
    this.data.positionSeconds = this.projectPositionSeconds(now);
    this.data.lastUpdateAtMs = now;
  }

  // -- member state:update ---------------------------------------------------

  applyStateUpdate(
    memberId: string,
    update: Omit<StateUpdateMessage, "type">,
    now: number,
  ): StateUpdateResult {
    if (this.data.ended) {
      throw new RelayError(ERROR_CODES.roomEnded, "This room has ended.");
    }
    const member = this.findMember(memberId);
    if (!member) {
      throw new RelayError(ERROR_CODES.invalidMember, "Unknown member.");
    }

    if (typeof update.positionSeconds === "number" && Number.isFinite(update.positionSeconds)) {
      member.reportedPositionSeconds = Math.max(0, update.positionSeconds);
      member.reportedAtMs = now;
    }

    if (typeof update.isBuffering === "boolean") {
      member.isBuffering = update.isBuffering;
    } else if (update.action === "buffering" || update.playbackState === "buffering") {
      member.isBuffering = true;
    } else if (update.playbackState === "playing" || update.playbackState === "paused") {
      member.isBuffering = false;
    }

    if (
      update.action === "play" ||
      update.action === "pause" ||
      update.action === "seek" ||
      update.action === "rate"
    ) {
      let controlAction: RoomControlAction;
      switch (update.action) {
        case "play":
          controlAction = { action: "play", positionSeconds: update.positionSeconds };
          break;
        case "pause":
          controlAction = { action: "pause", positionSeconds: update.positionSeconds };
          break;
        case "seek":
          controlAction = {
            action: "seek",
            positionSeconds: update.positionSeconds ?? this.projectPositionSeconds(now),
          };
          break;
        case "rate":
          controlAction = {
            action: "rate",
            playbackRate: update.playbackRate ?? this.data.playbackRate,
          };
          break;
      }
      const res = this.applyControl(memberId, controlAction, now);
      return {
        applied: res.applied,
        explicitSeek: res.explicitSeek,
        broadcast: res.applied,
      };
    }

    const bufferingChanged = this.recomputeBuffering(now);
    return {
      applied: true,
      explicitSeek: false,
      broadcast: bufferingChanged,
    };
  }

  private recomputeBuffering(now: number): boolean {
    if (!this.data.pauseOnMemberBuffering) return false;
    const anyBuffering = this.data.members.some((m) => m.isConnected && m.isBuffering);
    if (anyBuffering && this.data.playbackState === "playing") {
      this.freezeAt(now);
      this.data.playbackState = "buffering";
      this.data.epoch += 1;
      return true;
    }
    if (!anyBuffering && this.data.playbackState === "buffering") {
      this.data.lastUpdateAtMs = now;
      this.data.playbackState = "playing";
      this.data.epoch += 1;
      return true;
    }
    return false;
  }

  // -- chat -----------------------------------------------------------------

  addChatMessage(memberId: string, text: string, now: number): ChatMessageSnapshot {
    if (this.data.ended) {
      throw new RelayError(ERROR_CODES.roomEnded, "This room has ended.");
    }
    const member = this.findMember(memberId);
    if (!member) {
      throw new RelayError(ERROR_CODES.invalidMember, "Unknown member.");
    }
    const sanitized = sanitizeText(text, MAX_CHAT_MESSAGE_LENGTH);
    if (!sanitized) {
      throw new RelayError(ERROR_CODES.invalidRequest, "Chat message is empty.");
    }

    // Per-member sliding-window rate limit.
    const cutoff = now - CHAT_RATE_LIMIT_WINDOW_MS;
    member.chatTimestampsMs = member.chatTimestampsMs.filter((ts) => ts > cutoff);
    if (member.chatTimestampsMs.length >= MAX_CHAT_MESSAGES_PER_WINDOW) {
      throw new RelayError(
        ERROR_CODES.rateLimited,
        "Too many chat messages. Please slow down.",
      );
    }
    member.chatTimestampsMs.push(now);

    const message: ChatMessageSnapshot = {
      id: generateChatMessageId(),
      senderId: memberId,
      senderName: member.displayName,
      text: sanitized,
      timestampMs: now,
    };
    this.data.recentChat.push(message);
    if (this.data.recentChat.length > MAX_RECENT_CHAT_MESSAGES) {
      this.data.recentChat.splice(0, this.data.recentChat.length - MAX_RECENT_CHAT_MESSAGES);
    }
    return message;
  }

  // -- control --------------------------------------------------------------

  private assertCanControlPlayback(memberId: string): void {
    if (this.data.controlMode === "hostOnly" && memberId !== this.data.hostMemberId) {
      throw new RelayError(ERROR_CODES.notHost, "Only the host can control playback.");
    }
  }

  private assertIsHost(memberId: string): void {
    if (memberId !== this.data.hostMemberId) {
      throw new RelayError(ERROR_CODES.notHost, "Only the host can do this.");
    }
  }

  /**
   * In shared control mode, prevent rapid conflicting playback mutations from
   * different non-host peers within SHARED_CONTROL_ARBITRATION_MS (1200ms).
   * The host always wins arbitration; the same member may issue back-to-back commands.
   */
  private canWinSharedArbitration(memberId: string, now: number): boolean {
    if (this.data.controlMode !== "shared") return true;
    if (memberId === this.data.hostMemberId) return true;
    if (
      this.data.lastControlMemberId !== null &&
      this.data.lastControlMemberId !== memberId &&
      this.data.lastControlAtMs !== null &&
      now - this.data.lastControlAtMs < SHARED_CONTROL_ARBITRATION_MS
    ) {
      return false;
    }
    return true;
  }

  private recordControlAuthority(memberId: string, now: number): void {
    this.data.lastControlAtMs = now;
    this.data.lastControlMemberId = memberId;
  }

  applyControl(
    memberId: string,
    action: RoomControlAction,
    now: number,
  ): ControlApplyResult {
    if (this.data.ended) {
      throw new RelayError(ERROR_CODES.roomEnded, "This room has ended.");
    }
    if (!this.findMember(memberId)) {
      throw new RelayError(ERROR_CODES.invalidMember, "Unknown member.");
    }

    switch (action.action) {
      case "play": {
        this.assertCanControlPlayback(memberId);
        if (!this.canWinSharedArbitration(memberId, now)) {
          return { applied: false, explicitSeek: false, kickedMemberId: null };
        }
        if (typeof action.positionSeconds === "number" && Number.isFinite(action.positionSeconds)) {
          this.data.positionSeconds = Math.max(0, action.positionSeconds);
        } else {
          this.data.positionSeconds = this.projectPositionSeconds(now);
        }
        this.data.lastUpdateAtMs = now;
        this.data.playbackState = "playing";
        this.data.epoch += 1;
        this.recordControlAuthority(memberId, now);
        return { applied: true, explicitSeek: false, kickedMemberId: null };
      }
      case "pause": {
        this.assertCanControlPlayback(memberId);
        if (!this.canWinSharedArbitration(memberId, now)) {
          return { applied: false, explicitSeek: false, kickedMemberId: null };
        }
        this.data.positionSeconds =
          typeof action.positionSeconds === "number" && Number.isFinite(action.positionSeconds)
            ? Math.max(0, action.positionSeconds)
            : this.projectPositionSeconds(now);
        this.data.lastUpdateAtMs = now;
        this.data.playbackState = "paused";
        this.data.epoch += 1;
        this.recordControlAuthority(memberId, now);
        return { applied: true, explicitSeek: false, kickedMemberId: null };
      }
      case "seek": {
        this.assertCanControlPlayback(memberId);
        if (typeof action.positionSeconds !== "number" || !Number.isFinite(action.positionSeconds)) {
          throw new RelayError(ERROR_CODES.invalidRequest, "Invalid seek position.");
        }
        if (!this.canWinSharedArbitration(memberId, now)) {
          return { applied: false, explicitSeek: false, kickedMemberId: null };
        }
        this.data.positionSeconds = Math.max(0, action.positionSeconds);
        this.data.lastUpdateAtMs = now;
        this.data.epoch += 1;
        this.recordControlAuthority(memberId, now);
        return { applied: true, explicitSeek: true, kickedMemberId: null };
      }
      case "rate": {
        this.assertCanControlPlayback(memberId);
        if (
          typeof action.playbackRate !== "number" ||
          !Number.isFinite(action.playbackRate) ||
          action.playbackRate <= 0
        ) {
          throw new RelayError(ERROR_CODES.invalidRequest, "Invalid playback rate.");
        }
        if (!this.canWinSharedArbitration(memberId, now)) {
          return { applied: false, explicitSeek: false, kickedMemberId: null };
        }
        const clampedRate = Math.min(
          MAX_PLAYBACK_RATE,
          Math.max(MIN_PLAYBACK_RATE, action.playbackRate),
        );
        this.freezeAt(now);
        this.data.playbackRate = clampedRate;
        this.data.epoch += 1;
        this.recordControlAuthority(memberId, now);
        return { applied: true, explicitSeek: false, kickedMemberId: null };
      }
      case "setControlMode": {
        this.assertIsHost(memberId);
        if (!isControlMode(action.controlMode)) {
          throw new RelayError(ERROR_CODES.invalidRequest, "Invalid control mode.");
        }
        this.data.controlMode = action.controlMode;
        this.data.epoch += 1;
        return { applied: true, explicitSeek: false, kickedMemberId: null };
      }
      case "setLocked": {
        this.assertIsHost(memberId);
        this.data.isLocked = Boolean(action.isLocked);
        this.data.epoch += 1;
        return { applied: true, explicitSeek: false, kickedMemberId: null };
      }
      case "setPauseOnBuffering": {
        this.assertIsHost(memberId);
        this.data.pauseOnMemberBuffering = Boolean(action.pauseOnMemberBuffering);
        if (!this.data.pauseOnMemberBuffering && this.data.playbackState === "buffering") {
          this.data.lastUpdateAtMs = now;
          this.data.playbackState = "playing";
          this.data.epoch += 1;
        } else {
          const changed = this.recomputeBuffering(now);
          if (!changed) {
            this.data.epoch += 1;
          }
        }
        return { applied: true, explicitSeek: false, kickedMemberId: null };
      }
      case "setMedia": {
        this.assertIsHost(memberId);
        const media = normalizeMediaDescriptor(action.media);
        if (!media) {
          throw new RelayError(ERROR_CODES.invalidRequest, "Invalid media descriptor.");
        }
        this.data.media = media;
        this.data.positionSeconds = 0;
        this.data.lastUpdateAtMs = now;
        this.data.playbackState = "paused";
        for (const m of this.data.members) {
          m.isBuffering = false;
        }
        this.data.epoch += 1;
        return { applied: true, explicitSeek: true, kickedMemberId: null };
      }
      case "transferHost": {
        this.assertIsHost(memberId);
        const target = this.findMember(action.memberId);
        if (!target) {
          throw new RelayError(ERROR_CODES.invalidMember, "Unknown member.");
        }
        const previousHost = this.findMember(this.data.hostMemberId);
        if (previousHost) previousHost.role = "member";
        target.role = "host";
        this.data.hostMemberId = target.id;
        this.data.epoch += 1;
        return { applied: true, explicitSeek: false, kickedMemberId: null };
      }
      case "kick": {
        this.assertIsHost(memberId);
        if (action.memberId === memberId) {
          throw new RelayError(ERROR_CODES.invalidRequest, "Host cannot kick itself.");
        }
        if (!this.findMember(action.memberId)) {
          throw new RelayError(ERROR_CODES.invalidMember, "Unknown member.");
        }
        this.leave(action.memberId, now);
        this.data.epoch += 1;
        return { applied: true, explicitSeek: false, kickedMemberId: action.memberId };
      }
      default: {
        const exhaustiveCheck: never = action;
        throw new RelayError(
          ERROR_CODES.invalidRequest,
          `Unknown action: ${String(exhaustiveCheck)}`,
        );
      }
    }
  }

  end(memberId?: string): void {
    if (memberId !== undefined) {
      this.assertIsHost(memberId);
    }
    this.data.ended = true;
  }

  // -- snapshot -------------------------------------------------------------

  buildSnapshot(localMemberId: string, now: number): WatchPartyRoomSnapshot {
    const projected = this.projectPositionSeconds(now);
    const playbackAgeMs =
      this.data.playbackState === "playing" ? Math.max(0, now - this.data.lastUpdateAtMs) : 0;

    const members: RoomMemberSnapshot[] = this.data.members.map((m) => ({
      id: m.id,
      displayName: m.displayName,
      role: m.role,
      isBuffering: m.isBuffering,
      positionSeconds: m.reportedPositionSeconds,
      driftMs: Math.round((m.reportedPositionSeconds - projected) * 1000),
      isConnected: m.isConnected,
    }));

    return {
      roomCode: this.data.roomCode,
      inviteCode: this.inviteCode,
      backend: "universalRelay",
      controlMode: this.data.controlMode,
      isLocked: this.data.isLocked,
      hostMemberId: this.data.hostMemberId,
      localMemberId,
      epoch: this.data.epoch,
      media: this.data.media,
      playbackState: this.data.playbackState,
      positionSeconds: this.data.positionSeconds,
      playbackRate: this.data.playbackRate,
      playbackAgeMs,
      pauseOnMemberBuffering: this.data.pauseOnMemberBuffering,
      members,
      recentChat: this.data.recentChat,
    };
  }
}
