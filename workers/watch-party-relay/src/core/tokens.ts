// Room code / token generation and invite-code packing, usable from both
// the Cloudflare Workers runtime and Node.js (both expose Web Crypto's
// `crypto.getRandomValues`).

import {
  INVITE_CODE_SEPARATOR,
  ROOM_CODE_ALPHABET,
  ROOM_CODE_LENGTH,
  TOKEN_BYTE_LENGTH,
} from "./constants.js";

function randomBytes(length: number): Uint8Array {
  const bytes = new Uint8Array(length);
  crypto.getRandomValues(bytes);
  return bytes;
}

function toBase64Url(bytes: Uint8Array): string {
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  const base64 = btoa(binary);
  return base64.replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

export function generateRoomCode(): string {
  const bytes = randomBytes(ROOM_CODE_LENGTH);
  let code = "";
  for (let i = 0; i < ROOM_CODE_LENGTH; i++) {
    const index = bytes[i]! % ROOM_CODE_ALPHABET.length;
    code += ROOM_CODE_ALPHABET[index];
  }
  return code;
}

export function generateToken(): string {
  return toBase64Url(randomBytes(TOKEN_BYTE_LENGTH));
}

export function generateMemberId(): string {
  return `m_${toBase64Url(randomBytes(12))}`;
}

export function generateChatMessageId(): string {
  return `c_${toBase64Url(randomBytes(9))}`;
}

export function buildInviteCode(roomCode: string, joinToken: string): string {
  return `${roomCode}${INVITE_CODE_SEPARATOR}${joinToken}`;
}

export function parseInviteCode(
  inviteCode: string,
): { roomCode: string; joinToken: string } | null {
  const separatorIndex = inviteCode.indexOf(INVITE_CODE_SEPARATOR);
  if (separatorIndex <= 0 || separatorIndex === inviteCode.length - 1) {
    return null;
  }
  const roomCode = inviteCode.slice(0, separatorIndex);
  const joinToken = inviteCode.slice(separatorIndex + 1);
  if (!roomCode || !joinToken) return null;
  return { roomCode, joinToken };
}

export function normalizeRoomCode(rawCode: string): string {
  return rawCode.trim().toUpperCase();
}

export function timingSafeEqual(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) {
    diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  }
  return diff === 0;
}
