import {
  createServer,
  type IncomingMessage,
  type Server,
  type ServerResponse,
} from "node:http";
import type { Duplex } from "node:stream";
import { WebSocketServer, type RawData, type WebSocket } from "ws";
import {
  ERROR_CODES,
  MAX_BODY_BYTES,
  MIN_CLIENT_PROTOCOL_VERSION,
  PROTOCOL_VERSION,
  RATE_LIMIT_CREATE_MAX,
  RATE_LIMIT_JOIN_MAX,
  RATE_LIMIT_WINDOW_MS,
} from "../core/constants.js";
import type {
  ApiErrorBody,
  CreateRoomRequest,
  HealthResponse,
  JoinRoomRequest,
} from "../core/protocol.js";
import { SimpleRateLimiter } from "../core/protocol.js";
import { RelayError } from "../core/room-state.js";
import { RoomRegistry } from "./room-registry.js";

const CORS_HEADERS: Record<string, string> = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
  "Access-Control-Allow-Headers": "Content-Type, Authorization",
  "Access-Control-Max-Age": "86400",
};

const JOIN_ROUTE_RE = /^\/v1\/rooms\/([A-Za-z0-9]{4,16})\/join$/;
const WS_ROUTE_RE = /^\/v1\/rooms\/([A-Za-z0-9]{4,16})\/ws$/;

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

function sendJson(res: ServerResponse, status: number, body: unknown): void {
  const payload = JSON.stringify(body);
  res.writeHead(status, {
    "Content-Type": "application/json; charset=utf-8",
    "Content-Length": Buffer.byteLength(payload),
    ...CORS_HEADERS,
  });
  res.end(payload);
}

function sendError(res: ServerResponse, status: number, code: string, message: string): void {
  const body: ApiErrorBody = { error: { code, message } };
  sendJson(res, status, body);
}

function rejectUpgrade(socket: Duplex, status: number, statusText: string, body: ApiErrorBody): void {
  const payload = JSON.stringify(body);
  socket.write(
    `HTTP/1.1 ${status} ${statusText}\r\n` +
      "Content-Type: application/json; charset=utf-8\r\n" +
      `Content-Length: ${Buffer.byteLength(payload)}\r\n` +
      "Connection: close\r\n\r\n" +
      payload,
  );
  socket.destroy();
}

function rejectUpgradeForError(socket: Duplex, err: unknown): void {
  if (err instanceof RelayError) {
    const status = httpStatusForRelayError(err);
    rejectUpgrade(socket, status, "Rejected", {
      error: { code: err.code, message: err.message },
    });
  } else {
    rejectUpgrade(socket, 500, "Internal Server Error", {
      error: { code: ERROR_CODES.internal, message: "Internal server error." },
    });
  }
}

function readBoundedJson(req: IncomingMessage): Promise<Record<string, unknown>> {
  return new Promise((resolve, reject) => {
    const contentLength = req.headers["content-length"];
    if (contentLength) {
      const parsedLen = Number.parseInt(contentLength, 10);
      if (Number.isFinite(parsedLen) && parsedLen > MAX_BODY_BYTES) {
        reject(
          new RelayError(
            ERROR_CODES.payloadTooLarge,
            `Request body exceeds ${MAX_BODY_BYTES} bytes.`,
          ),
        );
        return;
      }
    }

    const chunks: Buffer[] = [];
    let total = 0;
    let settled = false;

    req.on("data", (chunk: Buffer | string) => {
      if (settled) return;
      const buf = typeof chunk === "string" ? Buffer.from(chunk) : chunk;
      total += buf.byteLength;
      if (total > MAX_BODY_BYTES) {
        settled = true;
        reject(
          new RelayError(
            ERROR_CODES.payloadTooLarge,
            `Request body exceeds ${MAX_BODY_BYTES} bytes.`,
          ),
        );
        req.destroy();
        return;
      }
      chunks.push(buf);
    });

    req.on("end", () => {
      if (settled) return;
      settled = true;
      const text = Buffer.concat(chunks, total).toString("utf8").trim();
      if (!text) {
        resolve({});
        return;
      }
      try {
        const parsed = JSON.parse(text);
        if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
          reject(new RelayError(ERROR_CODES.invalidRequest, "Expected JSON object body."));
          return;
        }
        resolve(parsed as Record<string, unknown>);
      } catch {
        reject(new RelayError(ERROR_CODES.invalidRequest, "Malformed JSON body."));
      }
    });

    req.on("error", (err) => {
      if (settled) return;
      settled = true;
      reject(err);
    });
  });
}

function rawDataToString(data: RawData): string {
  if (typeof data === "string") return data;
  if (Array.isArray(data)) return Buffer.concat(data).toString("utf8");
  if (Buffer.isBuffer(data)) return data.toString("utf8");
  return Buffer.from(data).toString("utf8");
}

function clientIp(req: IncomingMessage): string {
  return req.socket.remoteAddress ?? "unknown";
}

export interface RelayServerHandle {
  readonly server: Server;
  readonly wss: WebSocketServer;
  readonly registry: RoomRegistry;
  /** Convenience for tests/harnesses: binds (default ephemeral port) and resolves the bound address. */
  listen(port?: number, host?: string): Promise<{ port: number; host: string }>;
  close(): Promise<void>;
}

export function createRelayServer(options?: { registry?: RoomRegistry }): RelayServerHandle {
  const registry = options?.registry ?? new RoomRegistry();
  const wss = new WebSocketServer({ noServer: true, maxPayload: MAX_BODY_BYTES });
  const createLimiter = new SimpleRateLimiter(RATE_LIMIT_WINDOW_MS, RATE_LIMIT_CREATE_MAX);
  const joinLimiter = new SimpleRateLimiter(RATE_LIMIT_WINDOW_MS, RATE_LIMIT_JOIN_MAX);

  function wireSocket(ws: WebSocket, roomCode: string): void {
    ws.on("message", (data: RawData, isBinary: boolean) => {
      if (isBinary) {
        if (ws.readyState === ws.OPEN) {
          ws.send(
            JSON.stringify({
              type: "error",
              code: ERROR_CODES.invalidRequest,
              message: "Binary WebSocket frames are not supported.",
            }),
          );
        }
        return;
      }
      registry.handleSocketMessage(roomCode, ws, rawDataToString(data));
    });

    ws.on("close", () => {
      registry.handleDisconnect(roomCode, ws);
    });

    ws.on("error", () => {
      registry.handleDisconnect(roomCode, ws);
    });
  }

  const server = createServer(async (req: IncomingMessage, res: ServerResponse) => {
    const method = req.method ?? "GET";
    if (method === "OPTIONS") {
      res.writeHead(204, CORS_HEADERS);
      res.end();
      return;
    }

    const url = new URL(req.url ?? "/", "http://localhost");
    const { pathname } = url;

    try {
      if (method === "GET" && pathname === "/v1/health") {
        const health: HealthResponse = {
          ok: true,
          version: PROTOCOL_VERSION,
          runtime: "node",
          protocolVersion: PROTOCOL_VERSION,
          minClientVersion: MIN_CLIENT_PROTOCOL_VERSION,
        };
        sendJson(res, 200, health);
        return;
      }

      if (method === "POST" && pathname === "/v1/rooms") {
        if (!createLimiter.tryConsume(clientIp(req), Date.now())) {
          sendError(res, 429, ERROR_CODES.rateLimited, "Too many room-creation requests. Please slow down.");
          return;
        }
        const body = (await readBoundedJson(req)) as unknown as CreateRoomRequest;
        const created = registry.createRoom(body);
        sendJson(res, 201, created);
        return;
      }

      const joinMatch = pathname.match(JOIN_ROUTE_RE);
      if (method === "POST" && joinMatch) {
        if (!joinLimiter.tryConsume(clientIp(req), Date.now())) {
          sendError(res, 429, ERROR_CODES.rateLimited, "Too many join requests. Please slow down.");
          return;
        }
        const body = (await readBoundedJson(req)) as unknown as JoinRoomRequest;
        const joined = registry.joinRoom(joinMatch[1]!, body);
        sendJson(res, 200, joined);
        return;
      }

      if (method === "GET" && WS_ROUTE_RE.test(pathname)) {
        sendError(res, 426, ERROR_CODES.invalidRequest, "Expected WebSocket upgrade.");
        return;
      }

      sendError(res, 404, ERROR_CODES.invalidRequest, "Route not found.");
    } catch (err) {
      if (err instanceof RelayError) {
        sendError(res, httpStatusForRelayError(err), err.code, err.message);
      } else {
        sendError(res, 500, ERROR_CODES.internal, "Internal server error.");
      }
    }
  });

  server.on("upgrade", (req: IncomingMessage, socket: Duplex, head: Buffer) => {
    const url = new URL(req.url ?? "/", "http://localhost");
    const wsMatch = url.pathname.match(WS_ROUTE_RE);
    if (!wsMatch) {
      rejectUpgrade(socket, 404, "Not Found", {
        error: { code: ERROR_CODES.invalidRequest, message: "Route not found." },
      });
      return;
    }

    const rawCode = wsMatch[1]!;
    const token = url.searchParams.get("token");

    if (token) {
      // Protocol v1: eager auth via the `?token=` query param.
      let auth: { roomCode: string; memberId: string };
      try {
        auth = registry.validateWsAuth(rawCode, token);
      } catch (err) {
        rejectUpgradeForError(socket, err);
        return;
      }
      wss.handleUpgrade(req, socket, head, (ws: WebSocket) => {
        registry.attachSocket(auth.roomCode, auth.memberId, ws);
        wireSocket(ws, auth.roomCode);
      });
      return;
    }

    // Protocol v2: no query token — upgrade, then require a {type:"auth",token}
    // first frame within PENDING_AUTH_TIMEOUT_MS or the socket is closed.
    try {
      registry.checkRoomJoinableForPendingAuth(rawCode);
    } catch (err) {
      rejectUpgradeForError(socket, err);
      return;
    }
    wss.handleUpgrade(req, socket, head, (ws: WebSocket) => {
      registry.attachPendingSocket(rawCode, ws);
      wireSocket(ws, rawCode);
    });
  });

  return {
    server,
    wss,
    registry,
    async listen(port = 0, host = "127.0.0.1"): Promise<{ port: number; host: string }> {
      await new Promise<void>((resolve) => {
        server.listen(port, host, resolve);
      });
      const addr = server.address();
      if (addr && typeof addr === "object") {
        return { port: addr.port, host };
      }
      throw new Error("Failed to bind relay server.");
    },
    async close(): Promise<void> {
      registry.closeAll();
      await new Promise<void>((resolve) => {
        wss.close(() => {
          server.close(() => resolve());
        });
      });
    },
  };
}
