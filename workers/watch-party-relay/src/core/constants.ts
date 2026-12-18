// Shared constants for the watch-party-relay core, used by both the
// Cloudflare Durable Object runtime and the self-hostable Node.js runtime.

export const PROTOCOL_VERSION = "1" as const;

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
export const NODE_ROOM_SWEEP_INTERVAL_MS = 60 * 1000;

// If a member's state:update is older than this relative to server time,
// it is still accepted but flagged for drift purposes.
export const MAX_REASONABLE_DRIFT_MS = 15_000;

export const PING_TEXT = "ping";
export const PONG_TEXT = "pong";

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
  internal: "internal_error",
} as const;

export type ErrorCode = (typeof ERROR_CODES)[keyof typeof ERROR_CODES];
