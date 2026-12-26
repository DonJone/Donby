import {
  ERROR_CODES,
  MAX_BODY_BYTES,
  MIN_CLIENT_PROTOCOL_VERSION,
  PROTOCOL_VERSION,
  RATE_LIMIT_CREATE_MAX,
  RATE_LIMIT_JOIN_MAX,
  RATE_LIMIT_WINDOW_MS,
} from "../core/constants.js";
import type { ApiErrorBody, HealthResponse } from "../core/protocol.js";
import { SimpleRateLimiter } from "../core/protocol.js";
import { generateRoomCode, normalizeRoomCode } from "../core/tokens.js";
import { WatchPartyRoomDO, type Env } from "./room-durable-object.js";

export { WatchPartyRoomDO };

const CORS_HEADERS: Record<string, string> = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
  "Access-Control-Allow-Headers": "Content-Type, Authorization",
  "Access-Control-Max-Age": "86400",
};

const JOIN_ROUTE_RE = /^\/v1\/rooms\/([A-Za-z0-9]{4,16})\/join$/;
const WS_ROUTE_RE = /^\/v1\/rooms\/([A-Za-z0-9]{4,16})\/ws$/;

const RATE_LIMIT_WS_MAX = 60;

// Fallback per-IP rate limiters used ONLY when Cloudflare `ratelimits`
// bindings are absent (e.g. local/unit tests). Production deploys use the
// edge-shared CREATE_RATE_LIMITER / JOIN_RATE_LIMITER / WS_RATE_LIMITER bindings.
const createRateLimiter = new SimpleRateLimiter(RATE_LIMIT_WINDOW_MS, RATE_LIMIT_CREATE_MAX);
const joinRateLimiter = new SimpleRateLimiter(RATE_LIMIT_WINDOW_MS, RATE_LIMIT_JOIN_MAX);
const wsRateLimiter = new SimpleRateLimiter(RATE_LIMIT_WINDOW_MS, RATE_LIMIT_WS_MAX);

function clientIp(request: Request): string {
  return (
    request.headers.get("CF-Connecting-IP") ||
    request.headers.get("X-Forwarded-For")?.split(",")[0]?.trim() ||
    "unknown"
  );
}

async function checkRateLimit(
  binding: RateLimit | undefined,
  fallback: SimpleRateLimiter,
  request: Request,
): Promise<boolean> {
  const key = `ip:${clientIp(request)}`;
  if (binding && typeof binding.limit === "function") {
    const { success } = await binding.limit({ key });
    return Boolean(success);
  }
  return fallback.tryConsume(key, Date.now());
}

function withCors(response: Response): Response {
  const headers = new Headers(response.headers);
  for (const [k, v] of Object.entries(CORS_HEADERS)) {
    headers.set(k, v);
  }
  return new Response(response.body, {
    status: response.status,
    statusText: response.statusText,
    headers,
  });
}

function jsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      "Content-Type": "application/json; charset=utf-8",
      ...CORS_HEADERS,
    },
  });
}

function errorResponse(code: string, message: string, status: number): Response {
  const body: ApiErrorBody = { error: { code, message } };
  return jsonResponse(body, status);
}

async function readBoundedJson(request: Request): Promise<
  | { ok: true; data: Record<string, unknown> }
  | { ok: false; response: Response }
> {
  const contentLength = request.headers.get("Content-Length");
  if (contentLength) {
    const parsedLen = Number.parseInt(contentLength, 10);
    if (Number.isFinite(parsedLen) && parsedLen > MAX_BODY_BYTES) {
      return {
        ok: false,
        response: errorResponse(
          ERROR_CODES.payloadTooLarge,
          `Request body exceeds ${MAX_BODY_BYTES} bytes.`,
          413,
        ),
      };
    }
  }

  const reader = request.body?.getReader();
  if (!reader) {
    return { ok: true, data: {} };
  }

  const chunks: Uint8Array[] = [];
  let total = 0;
  while (true) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.byteLength;
    if (total > MAX_BODY_BYTES) {
      await reader.cancel();
      return {
        ok: false,
        response: errorResponse(
          ERROR_CODES.payloadTooLarge,
          `Request body exceeds ${MAX_BODY_BYTES} bytes.`,
          413,
        ),
      };
    }
    chunks.push(value);
  }

  const merged = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    merged.set(chunk, offset);
    offset += chunk.byteLength;
  }

  const text = new TextDecoder().decode(merged).trim();
  if (!text) return { ok: true, data: {} };

  try {
    const parsed = JSON.parse(text);
    if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
      return {
        ok: false,
        response: errorResponse(ERROR_CODES.invalidRequest, "Expected JSON object body.", 400),
      };
    }
    return { ok: true, data: parsed as Record<string, unknown> };
  } catch {
    return {
      ok: false,
      response: errorResponse(ERROR_CODES.invalidRequest, "Malformed JSON body.", 400),
    };
  }
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    if (request.method === "OPTIONS") {
      return new Response(null, { status: 204, headers: CORS_HEADERS });
    }

    const url = new URL(request.url);
    const { pathname } = url;

    if (request.method === "GET" && pathname === "/v1/health") {
      const health: HealthResponse = {
        ok: true,
        version: PROTOCOL_VERSION,
        runtime: "cloudflare-do",
        protocolVersion: PROTOCOL_VERSION,
        minClientVersion: MIN_CLIENT_PROTOCOL_VERSION,
      };
      return jsonResponse(health, 200);
    }

    if (request.method === "POST" && pathname === "/v1/rooms") {
      if (!(await checkRateLimit(env.CREATE_RATE_LIMITER, createRateLimiter, request))) {
        return errorResponse(ERROR_CODES.rateLimited, "Too many room creations. Please slow down.", 429);
      }

      const bodyResult = await readBoundedJson(request);
      if (!bodyResult.ok) return bodyResult.response;

      for (let attempt = 0; attempt < 5; attempt++) {
        const roomCode = generateRoomCode();
        const stub = env.ROOM_DO.get(env.ROOM_DO.idFromName(roomCode));
        const res = await stub.fetch("https://room.internal/internal/create", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ ...bodyResult.data, roomCode }),
        });
        if (res.status === 409) continue;
        return withCors(res);
      }

      return errorResponse(ERROR_CODES.internal, "Unable to allocate unique room code.", 500);
    }

    const joinMatch = pathname.match(JOIN_ROUTE_RE);
    if (request.method === "POST" && joinMatch) {
      if (!(await checkRateLimit(env.JOIN_RATE_LIMITER, joinRateLimiter, request))) {
        return errorResponse(ERROR_CODES.rateLimited, "Too many join attempts. Please slow down.", 429);
      }

      const bodyResult = await readBoundedJson(request);
      if (!bodyResult.ok) return bodyResult.response;

      const roomCode = normalizeRoomCode(joinMatch[1]!);
      const stub = env.ROOM_DO.get(env.ROOM_DO.idFromName(roomCode));
      const res = await stub.fetch("https://room.internal/internal/join", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(bodyResult.data),
      });
      return withCors(res);
    }

    const wsMatch = pathname.match(WS_ROUTE_RE);
    if (request.method === "GET" && wsMatch) {
      if (!(await checkRateLimit(env.WS_RATE_LIMITER, wsRateLimiter, request))) {
        return errorResponse(ERROR_CODES.rateLimited, "Too many WebSocket connection attempts. Please slow down.", 429);
      }
      const roomCode = normalizeRoomCode(wsMatch[1]!);
      const token = url.searchParams.get("token") ?? "";
      const stub = env.ROOM_DO.get(env.ROOM_DO.idFromName(roomCode));
      const doUrl = `https://room.internal/internal/ws?token=${encodeURIComponent(token)}`;
      const res = await stub.fetch(doUrl, {
        method: "GET",
        headers: request.headers,
      });
      // Do not wrap 101 Switching Protocols responses (Workers requires returning the original webSocket Response).
      if (res.status === 101) {
        return res;
      }
      return withCors(res);
    }

    return errorResponse(ERROR_CODES.invalidRequest, "Route not found.", 404);
  },
};
