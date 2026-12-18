// Shared constants for the watch-party-relay core, used by both the
// Cloudflare Durable Object runtime and the self-hostable Node.js runtime.

export const PROTOCOL_VERSION = "2" as const;
export const MIN_CLIENT_PROTOCOL_VERSION = "1" as const;

// Room codes are short, human-shareable (e.g. spoken over a call).
export const ROOM_CODE_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
export const ROOM_CODE_LENGTH = 6;

// Tokens are opaque bearer credentials, never shown to end users directly
// (they are embedded in the invite code / deep link instead).
export const TOKEN_BYTE_LENGTH = 24;

// invite code format is "<roomCode>:<joinToken>"
export const INVITE_CODE_SEPARATOR = ":";

export const MAX_RECENT_CHAT_MESSAGES = 50;
export const MAX_CHAT_MESSAGE_LENGTH = 500;
export const MAX_CHAT_MESSAGES_PER_WINDOW = 5;
export const CHAT_RATE_LIMIT_WINDOW_MS = 5_000;
export const MAX_DISPLAY_NAME_LENGTH = 40;
export const MAX_MEMBERS_PER_ROOM = 32;
export const MAX_BODY_BYTES = 16 * 1024;
export const MIN_PLAYBACK_RATE = 0.25;
export const MAX_PLAYBACK_RATE = 4.0;

// Shared-mode control arbitration window (matches Swift WatchPartySyncConfig.authorityArbitrationWindowMs).
export const SHARED_CONTROL_ARBITRATION_MS = 1_200;

// Idle room cleanup timeout (10 minutes) and Node.js sweep interval (60 seconds).
export const ROOM_IDLE_TIMEOUT_MS = 10 * 60 * 1000;
// Alias used by v2 failover/expiry scheduling code for clarity.
export const ROOM_IDLE_TTL_MS = ROOM_IDLE_TIMEOUT_MS;
export const NODE_ROOM_SWEEP_INTERVAL_MS = 60 * 1000;

// If a member's state:update is older than this relative to server time,
// it is still accepted but flagged for drift purposes.
export const MAX_REASONABLE_DRIFT_MS = 15_000;

export const PING_TEXT = "ping";
export const PONG_TEXT = "pong";

// -- protocol v2 additions ---------------------------------------------------

// WebSocket close codes, standardized across the CF Worker/DO and Node runtimes
// (and mirrored by the Swift client's WatchPartyCloseCode enum).
export const WS_CLOSE_REPLACED = 4000;
export const WS_CLOSE_ROOM_ENDED = 4001;
export const WS_CLOSE_KICKED = 4003;
export const WS_CLOSE_ROOM_NOT_FOUND = 4004;
export const WS_CLOSE_UNAUTHORIZED = 4008;
export const WS_CLOSE_LOCKED_OR_FULL = 4009;

// Grace period before an auto-failover promotes a new host after the
// current host disconnects without an explicit room:leave.
export const HOST_FAILOVER_GRACE_MS = 15_000;

// How often a pure heartbeat (no structural/epoch change) is allowed to
// trigger a durable-storage write, to avoid write amplification.
export const DO_HEARTBEAT_PERSIST_INTERVAL_MS = 15_000;

// How long a host's "resume anyway" override suppresses pauseOnMemberBuffering.
export const BUFFERING_OVERRIDE_DURATION_MS = 20_000;

// How long an unauthenticated (v2 first-frame-auth) WebSocket is allowed to
// stay open before it must send {type:"auth", token} or be closed.
export const PENDING_AUTH_TIMEOUT_MS = 10_000;

// Per-IP rate limiting for room creation / join (both CF Worker and Node runtime).
export const RATE_LIMIT_WINDOW_MS = 60_000;
export const RATE_LIMIT_CREATE_MAX = 20;
export const RATE_LIMIT_JOIN_MAX = 60;

export const ERROR_CODES = {
  roomNotFound: "room_not_found",
  roomEnded: "room_ended",
  roomFull: "room_full",
  invalidToken: "invalid_token",
  invalidMember: "invalid_member",
  invalidRequest: "invalid_request",
  payloadTooLarge: "payload_too_large",
  notHost: "not_host",
  locked: "room_locked",
  controlConflict: "control_conflict",
  rateLimited: "rate_limited",
  staleEpoch: "stale_epoch",
  unauthorized: "unauthorized",
  internal: "internal_error",
} as const;

export type ErrorCode = (typeof ERROR_CODES)[keyof typeof ERROR_CODES];
