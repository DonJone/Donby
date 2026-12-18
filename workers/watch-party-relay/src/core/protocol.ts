// Locked v1 wire protocol types, shared by both runtimes and kept in sync
// with Swift `Sources/DonbyCore/WatchParty/WatchPartyModels.swift`.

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
}

export interface RoomMemberSnapshot {
  readonly id: string;
  readonly displayName: string;
  readonly role: MemberRole;
  readonly isBuffering: boolean;
  readonly positionSeconds: number;
  readonly driftMs: number;
  readonly isConnected: boolean;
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
  readonly version: "1";
  readonly runtime: "cloudflare-do" | "node";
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

export type RoomControlMessage = { readonly type: "room:control" } & RoomControlAction;

export interface RoomLeaveMessage {
  readonly type: "room:leave";
}

export interface RoomEndMessage {
  readonly type: "room:end";
}

export type ClientMessage =
  | StateUpdateMessage
  | ChatSendMessage
  | RoomControlMessage
  | RoomLeaveMessage
  | RoomEndMessage;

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
}

export type ServerMessage =
  | StateSnapshotMessage
  | ChatMessageMessage
  | RoomEndedMessage
  | ErrorMessage;

export function isClientMessage(value: unknown): value is ClientMessage {
  if (typeof value !== "object" || value === null) return false;
  const t = (value as { type?: unknown }).type;
  return (
    t === "state:update" ||
    t === "chat:send" ||
    t === "room:control" ||
    t === "room:leave" ||
    t === "room:end"
  );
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

  return descriptor;
}
