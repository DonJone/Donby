// Locked wire protocol types, shared by both runtimes and kept in sync
// with Swift `Sources/DonbyCore/WatchParty/WatchPartyModels.swift`.
//
// Protocol v2 is strictly backward-compatible with v1 clients: every new
// field is optional, every new message type is additive, and servers keep
// accepting the v1 shapes (e.g. ?token= query auth) alongside the new ones.

export type ControlMode = "shared" | "hostOnly";
export type MemberRole = "host" | "member";
export type PlaybackState = "playing" | "paused" | "buffering";

export interface WatchPartyMediaDescriptor {
  readonly serverFingerprint?: string;
  readonly itemId?: string;
  readonly providerIds: Record<string, string>;
  readonly seriesName?: string;
  readonly seasonNumber?: number;
  readonly episodeNumber?: number;
  readonly title: string;
  readonly runtimeTicks?: number;
  readonly localFilename?: string;
  /** TheTVDB id, added in protocol v2. Optional for v1 backward-compat. */
  readonly tvdbId?: string;
}

export interface RoomMemberSnapshot {
  readonly id: string;
  readonly displayName: string;
  readonly role: MemberRole;
  readonly isBuffering: boolean;
  readonly positionSeconds: number;
  readonly driftMs: number;
  readonly isConnected: boolean;
  /**
   * Opaque "which media is this member actually watching" key, added in
   * protocol v2, used for cross-member "different media" detection. Absent
   * for v1 clients / before the member has reported one.
   */
  readonly mediaKey?: string | null;
}

export interface ChatMessageSnapshot {
  readonly id: string;
  readonly senderId: string;
  readonly senderName: string;
  readonly text: string;
  readonly timestampMs: number;
}

export interface WatchPartyRoomSnapshot {
  readonly roomCode: string;
  readonly inviteCode: string;
  readonly backend: "universalRelay";
  readonly controlMode: ControlMode;
  readonly isLocked: boolean;
  readonly hostMemberId: string;
  readonly localMemberId: string;
  readonly epoch: number;
  readonly media: WatchPartyMediaDescriptor | null;
  readonly playbackState: PlaybackState;
  readonly positionSeconds: number;
  readonly playbackRate: number;
  readonly playbackAgeMs: number;
  readonly pauseOnMemberBuffering: boolean;
  readonly members: readonly RoomMemberSnapshot[];
  readonly recentChat: readonly ChatMessageSnapshot[];
}

// ---------------------------------------------------------------------------
// REST request / response bodies
// ---------------------------------------------------------------------------

export interface HealthResponse {
  readonly ok: true;
  /** @deprecated use protocolVersion/minClientVersion; kept for v1 clients. */
  readonly version: string;
  readonly runtime: "cloudflare-do" | "node";
  readonly protocolVersion?: string;
  readonly minClientVersion?: string;
}

export interface CreateRoomRequest {
  readonly displayName: string;
  readonly controlMode?: ControlMode;
  readonly pauseOnMemberBuffering?: boolean;
  readonly media?: WatchPartyMediaDescriptor;
}

export interface CreateRoomResponse {
  readonly roomCode: string;
  readonly joinToken: string;
  readonly inviteCode: string;
  readonly memberId: string;
  readonly memberToken: string;
  readonly snapshot: WatchPartyRoomSnapshot;
  readonly protocolVersion?: string;
}

export interface JoinRoomRequest {
  readonly joinToken: string;
  readonly displayName: string;
  readonly memberToken?: string;
}

export interface JoinRoomResponse {
  readonly memberId: string;
  readonly memberToken: string;
  readonly snapshot: WatchPartyRoomSnapshot;
  readonly protocolVersion?: string;
}

export interface ApiErrorBody {
  readonly error: {
    readonly code: string;
    readonly message: string;
  };
}

// ---------------------------------------------------------------------------
// WebSocket messages, client -> server
// ---------------------------------------------------------------------------

export type StateUpdateAction =
  | "play"
  | "pause"
  | "seek"
  | "rate"
  | "buffering"
  | "heartbeat";

export interface StateUpdateMessage {
  readonly type: "state:update";
  readonly action?: StateUpdateAction;
  readonly positionSeconds?: number;
  readonly playbackState?: PlaybackState;
  readonly playbackRate?: number;
  readonly isBuffering?: boolean;
  /** Optimistic-concurrency guard, added in protocol v2. Omitted = v1 behavior. */
  readonly baseEpoch?: number;
  /** Client-reported wall clock at send time, for RTT/clock-offset estimation. */
  readonly clientTimeMs?: number;
  /** Cross-member "different media" detection key, added in protocol v2. */
  readonly mediaKey?: string | null;
}

export interface ChatSendMessage {
  readonly type: "chat:send";
  readonly text: string;
}

export type RoomControlAction =
  | { readonly action: "play"; readonly positionSeconds?: number }
  | { readonly action: "pause"; readonly positionSeconds?: number }
  | { readonly action: "seek"; readonly positionSeconds: number }
  | { readonly action: "rate"; readonly playbackRate: number }
  | { readonly action: "setControlMode"; readonly controlMode: ControlMode }
  | { readonly action: "setLocked"; readonly isLocked: boolean }
  | { readonly action: "setPauseOnBuffering"; readonly pauseOnMemberBuffering: boolean }
  | { readonly action: "setMedia"; readonly media: WatchPartyMediaDescriptor }
  | { readonly action: "transferHost"; readonly memberId: string }
  | { readonly action: "kick"; readonly memberId: string };

export type RoomControlMessage = { readonly type: "room:control" } & RoomControlAction & {
    /** Optimistic-concurrency guard, added in protocol v2. Omitted = v1 behavior. */
    readonly baseEpoch?: number;
  };

export interface RoomLeaveMessage {
  readonly type: "room:leave";
}

export interface RoomEndMessage {
  readonly type: "room:end";
}

/** First-frame auth for v2 clients connecting without a ?token= query param. */
export interface AuthMessage {
  readonly type: "auth";
  readonly token: string;
}

/** Host-only: force-resume playback, overriding pauseOnMemberBuffering for a short window. */
export interface RoomResumeAnywayMessage {
  readonly type: "room:resume_anyway";
}

/** Reports (or clears) which media this member is actually watching locally. */
export interface MemberMediaMessage {
  readonly type: "member:media";
  readonly mediaKey?: string | null;
}

/** JSON application-level ping used for NTP-style clock-offset estimation (protocol v2). */
export interface ClientPingMessage {
  readonly type: "ping";
  readonly clientTimeMs?: number;
}

export type ClientMessage =
  | StateUpdateMessage
  | ChatSendMessage
  | RoomControlMessage
  | RoomLeaveMessage
  | RoomEndMessage
  | AuthMessage
  | RoomResumeAnywayMessage
  | MemberMediaMessage
  | ClientPingMessage;

// ---------------------------------------------------------------------------
// WebSocket messages, server -> client
// ---------------------------------------------------------------------------

export interface StateSnapshotMessage {
  readonly type: "state:snapshot";
  readonly snapshot: WatchPartyRoomSnapshot;
  readonly relayElapsedMs: number;
  readonly explicitSeek?: boolean;
}

export interface ChatMessageMessage {
  readonly type: "chat:message";
  readonly message: ChatMessageSnapshot;
}

export interface RoomEndedMessage {
  readonly type: "room:ended";
  readonly reason: string;
}

export interface ErrorMessage {
  readonly type: "error";
  readonly code: string;
  readonly message: string;
  /** Present for stale_epoch rejections so the client can fast-replay. */
  readonly currentEpoch?: number;
}

/** JSON application-level pong reply to ClientPingMessage, carrying both timestamps for RTT/offset math. */
export interface ServerPongMessage {
  readonly type: "pong";
  readonly clientTimeMs: number;
  readonly serverTimeMs: number;
}

export type ServerMessage =
  | StateSnapshotMessage
  | ChatMessageMessage
  | RoomEndedMessage
  | ErrorMessage
  | ServerPongMessage;

const CLIENT_MESSAGE_TYPES = new Set([
  "state:update",
  "chat:send",
  "room:control",
  "room:leave",
  "room:end",
  "auth",
  "room:resume_anyway",
  "member:media",
  "ping",
]);

function isFiniteNumberIfPresent(value: unknown): boolean {
  return value === undefined || (typeof value === "number" && Number.isFinite(value));
}

export function isClientMessage(value: unknown): value is ClientMessage {
  if (typeof value !== "object" || value === null) return false;
  const obj = value as Record<string, unknown>;
  const t = obj.type;
  if (typeof t !== "string" || !CLIENT_MESSAGE_TYPES.has(t)) return false;

  // Validate baseEpoch wherever it can appear (state:update, room:control).
  if ((t === "state:update" || t === "room:control") && !isFiniteNumberIfPresent(obj.baseEpoch)) {
    return false;
  }

  switch (t) {
    case "state:update":
      return (
        isFiniteNumberIfPresent(obj.positionSeconds) &&
        isFiniteNumberIfPresent(obj.playbackRate) &&
        isFiniteNumberIfPresent(obj.clientTimeMs) &&
        (obj.isBuffering === undefined || typeof obj.isBuffering === "boolean") &&
        (obj.mediaKey === undefined || obj.mediaKey === null || typeof obj.mediaKey === "string")
      );
    case "chat:send":
      return typeof obj.text === "string";
    case "auth":
      return typeof obj.token === "string" && obj.token.length > 0;
    case "member:media":
      return obj.mediaKey === undefined || obj.mediaKey === null || typeof obj.mediaKey === "string";
    case "ping":
      return isFiniteNumberIfPresent(obj.clientTimeMs);
    default:
      return true;
  }
}

export function isControlMode(value: unknown): value is ControlMode {
  return value === "shared" || value === "hostOnly";
}

export function isPlaybackState(value: unknown): value is PlaybackState {
  return value === "playing" || value === "paused" || value === "buffering";
}

export function normalizeMediaDescriptor(
  raw: unknown,
): WatchPartyMediaDescriptor | null {
  if (raw === null || raw === undefined) return null;
  if (typeof raw !== "object") return null;
  const obj = raw as Record<string, unknown>;
  if (typeof obj.title !== "string" || !obj.title.trim()) return null;

  const providerIds: Record<string, string> = {};
  if (obj.providerIds && typeof obj.providerIds === "object" && !Array.isArray(obj.providerIds)) {
    for (const [k, v] of Object.entries(obj.providerIds as Record<string, unknown>)) {
      if (typeof v === "string" && v.trim()) {
        providerIds[k.toLowerCase()] = v.trim();
      }
    }
  }

  const descriptor: {
    serverFingerprint?: string;
    itemId?: string;
    providerIds: Record<string, string>;
    seriesName?: string;
    seasonNumber?: number;
    episodeNumber?: number;
    title: string;
    runtimeTicks?: number;
    localFilename?: string;
    tvdbId?: string;
  } = {
    providerIds,
    title: obj.title.trim(),
  };

  if (typeof obj.serverFingerprint === "string" && obj.serverFingerprint.trim()) {
    descriptor.serverFingerprint = obj.serverFingerprint.trim();
  }
  if (typeof obj.itemId === "string" && obj.itemId.trim()) {
    descriptor.itemId = obj.itemId.trim();
  }
  if (typeof obj.seriesName === "string" && obj.seriesName.trim()) {
    descriptor.seriesName = obj.seriesName.trim();
  }
  if (typeof obj.seasonNumber === "number" && Number.isInteger(obj.seasonNumber)) {
    descriptor.seasonNumber = obj.seasonNumber;
  }
  if (typeof obj.episodeNumber === "number" && Number.isInteger(obj.episodeNumber)) {
    descriptor.episodeNumber = obj.episodeNumber;
  }
  if (typeof obj.runtimeTicks === "number" && Number.isFinite(obj.runtimeTicks)) {
    descriptor.runtimeTicks = Math.trunc(obj.runtimeTicks);
  }
  if (typeof obj.localFilename === "string" && obj.localFilename.trim()) {
    descriptor.localFilename = obj.localFilename.trim();
  }
  if (typeof obj.tvdbId === "string" && obj.tvdbId.trim()) {
    descriptor.tvdbId = obj.tvdbId.trim();
  }

  return descriptor;
}

// ---------------------------------------------------------------------------
// Simple per-key sliding-window rate limiter, shared by the CF Worker and
// Node runtimes for per-IP create/join throttling.
// ---------------------------------------------------------------------------

export class SimpleRateLimiter {
  private readonly hits = new Map<string, number[]>();

  constructor(
    private readonly windowMs: number,
    private readonly maxHits: number,
    private readonly maxKeys = 10_000,
  ) {}

  /** Returns true if the call for `key` is allowed (and records it); false if rate-limited. */
  tryConsume(key: string, now: number): boolean {
    const cutoff = now - this.windowMs;
    let timestamps = this.hits.get(key);
    if (timestamps) {
      timestamps = timestamps.filter((t) => t > cutoff);
    } else {
      timestamps = [];
    }

    if (timestamps.length >= this.maxHits) {
      this.hits.set(key, timestamps);
      return false;
    }

    timestamps.push(now);
    this.hits.set(key, timestamps);

    if (this.hits.size > this.maxKeys) {
      // Bound memory: drop the oldest-looking entry (first iterated key).
      const firstKey = this.hits.keys().next().value;
      if (firstKey !== undefined) this.hits.delete(firstKey);
    }
    return true;
  }
}
