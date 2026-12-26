import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { before, describe, it } from "node:test";
import { ERROR_CODES } from "../src/core/constants.js";
import type { Env } from "../src/cf/room-durable-object.js";

// Stub `cloudflare:workers` and Cloudflare WebSocket globals so the real
// `src/cf/worker.ts` and `src/cf/room-durable-object.ts` modules can be
// exercised directly under Node's test runner.
const cfWorkersStubSource = `
export class DurableObject {
  constructor(ctx, env) {
    this.ctx = ctx;
    this.env = env;
  }
}
`;
const CF_STUB_URL = "cloudflare-workers-stub:index";

class MockWebSocket {
  attachment: unknown = null;
  sent: string[] = [];
  closed = false;
  closeCode?: number;
  closeReason?: string;

  send(data: string): void {
    this.sent.push(data);
  }
  close(code?: number, reason?: string): void {
    this.closed = true;
    this.closeCode = code;
    this.closeReason = reason;
  }
  serializeAttachment(value: unknown): void {
    this.attachment = value;
  }
  deserializeAttachment(): unknown {
    return this.attachment;
  }
}

class MockWebSocketPair {
  0 = new MockWebSocket();
  1 = new MockWebSocket();
}

class MockWebSocketRequestResponsePair {
  constructor(
    public request: string,
    public response: string,
  ) {}
}

class MockDurableObjectState {
  storageMap = new Map<string, unknown>();
  accepted: Array<{ ws: MockWebSocket; tags: string[] }> = [];
  alarms: number[] = [];
  autoResponse: unknown = null;

  storage = {
    get: async <T>(key: string): Promise<T | undefined> => this.storageMap.get(key) as T | undefined,
    put: async (entries: Record<string, unknown>): Promise<void> => {
      for (const [k, v] of Object.entries(entries)) {
        this.storageMap.set(k, v);
      }
    },
    setAlarm: async (time: number): Promise<void> => {
      this.alarms.push(time);
    },
    deleteAll: async (): Promise<void> => {
      this.storageMap.clear();
    },
  };

  setWebSocketAutoResponse(pair: unknown): void {
    this.autoResponse = pair;
  }

  acceptWebSocket(ws: MockWebSocket, tags: string[] = []): void {
    this.accepted.push({ ws, tags });
  }

  getWebSockets(): MockWebSocket[] {
    return this.accepted.filter((entry) => !entry.ws.closed).map((entry) => entry.ws);
  }

  getTags(ws: MockWebSocket): string[] {
    return this.accepted.find((entry) => entry.ws === ws)?.tags ?? [];
  }
}

// Node's global Response forbids status 101; wrap it for CF Worker test assertions.
const NativeResponse = globalThis.Response;
class CfMockResponse {
  status!: number;
  statusText!: string;
  headers!: Headers;
  body!: BodyInit | null;
  webSocket?: unknown;

  constructor(body?: BodyInit | null, init?: ResponseInit & { webSocket?: unknown }) {
    const status = init?.status ?? 200;
    if (status === 101) {
      this.status = 101;
      this.statusText = init?.statusText ?? "Switching Protocols";
      this.headers = new Headers(init?.headers);
      this.body = null;
      this.webSocket = init?.webSocket;
      return;
    }
    const native = new NativeResponse(body, init);
    return native as unknown as CfMockResponse;
  }
}

function createFakeRateLimiter(maxAllowed: number) {
  const counts = new Map<string, number>();
  const calls: string[] = [];
  const binding: RateLimit = {
    async limit({ key }: { key: string }): Promise<{ success: boolean }> {
      calls.push(key);
      const next = (counts.get(key) ?? 0) + 1;
      counts.set(key, next);
      return { success: next <= maxAllowed };
    },
  };
  return { binding, calls };
}

function createFakeRoomDoNamespace(status = 200, body: unknown = { ok: true }) {
  let fetchCount = 0;
  const ns = {
    idFromName(name: string) {
      return name;
    },
    get() {
      return {
        async fetch() {
          fetchCount += 1;
          return new NativeResponse(JSON.stringify(body), {
            status,
            headers: { "Content-Type": "application/json" },
          });
        },
      };
    },
  };
  return {
    ROOM_DO: ns as unknown as Env["ROOM_DO"],
    getFetchCount: () => fetchCount,
  };
}

let worker: typeof import("../src/cf/worker.js").default;
let WatchPartyRoomDO: typeof import("../src/cf/room-durable-object.js").WatchPartyRoomDO;
let MAX_PENDING_SOCKETS_PER_ROOM: number;

before(async () => {
  registerHooks({
    resolve(specifier, context, nextResolve) {
      if (specifier === "cloudflare:workers") {
        return { url: CF_STUB_URL, shortCircuit: true };
      }
      return nextResolve(specifier, context);
    },
    load(url, context, nextLoad) {
      if (url === CF_STUB_URL) {
        return {
          format: "module",
          source: cfWorkersStubSource,
          shortCircuit: true,
        };
      }
      return nextLoad(url, context);
    },
  });
  (globalThis as Record<string, unknown>).WebSocketPair = MockWebSocketPair;
  (globalThis as Record<string, unknown>).WebSocketRequestResponsePair = MockWebSocketRequestResponsePair;
  (globalThis as Record<string, unknown>).Response = CfMockResponse;

  const workerMod = await import("../src/cf/worker.js");
  const doMod = await import("../src/cf/room-durable-object.js");
  worker = workerMod.default;
  WatchPartyRoomDO = doMod.WatchPartyRoomDO;
  MAX_PENDING_SOCKETS_PER_ROOM = doMod.MAX_PENDING_SOCKETS_PER_ROOM;
});

describe("CF Worker ratelimits bindings", () => {
  it("enforces CREATE_RATE_LIMITER on POST /v1/rooms", async () => {
    const createLimiter = createFakeRateLimiter(2);
    const fakeDo = createFakeRoomDoNamespace(201, { roomCode: "ABCDEF" });
    const env: Env = {
      ROOM_DO: fakeDo.ROOM_DO,
      CREATE_RATE_LIMITER: createLimiter.binding,
    };

    const makeReq = () =>
      new Request("https://watchparty.example/v1/rooms", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "CF-Connecting-IP": "198.51.100.1",
        },
        body: JSON.stringify({ displayName: "Host" }),
      });

    assert.equal((await worker.fetch(makeReq(), env)).status, 201);
    assert.equal((await worker.fetch(makeReq(), env)).status, 201);
    const blocked = await worker.fetch(makeReq(), env);
    assert.equal(blocked.status, 429);
    const json = (await blocked.json()) as { error: { code: string } };
    assert.equal(json.error.code, ERROR_CODES.rateLimited);
    assert.equal(fakeDo.getFetchCount(), 2);
    assert.deepEqual(createLimiter.calls, [
      "ip:198.51.100.1",
      "ip:198.51.100.1",
      "ip:198.51.100.1",
    ]);
  });

  it("enforces JOIN_RATE_LIMITER on POST /v1/rooms/:code/join", async () => {
    const joinLimiter = createFakeRateLimiter(1);
    const fakeDo = createFakeRoomDoNamespace(200, { memberId: "m1" });
    const env: Env = {
      ROOM_DO: fakeDo.ROOM_DO,
      JOIN_RATE_LIMITER: joinLimiter.binding,
    };

    const makeReq = () =>
      new Request("https://watchparty.example/v1/rooms/ABCDEF/join", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "X-Forwarded-For": "203.0.113.9, 10.0.0.1",
        },
        body: JSON.stringify({ displayName: "Guest", joinToken: "tok" }),
      });

    assert.equal((await worker.fetch(makeReq(), env)).status, 200);
    const blocked = await worker.fetch(makeReq(), env);
    assert.equal(blocked.status, 429);
    const json = (await blocked.json()) as { error: { code: string } };
    assert.equal(json.error.code, ERROR_CODES.rateLimited);
    assert.equal(fakeDo.getFetchCount(), 1);
    assert.deepEqual(joinLimiter.calls, ["ip:203.0.113.9", "ip:203.0.113.9"]);
  });

  it("enforces WS_RATE_LIMITER on GET /v1/rooms/:code/ws before hitting DO", async () => {
    const wsLimiter = createFakeRateLimiter(1);
    const fakeDo = createFakeRoomDoNamespace(200, { ok: true });
    const env: Env = {
      ROOM_DO: fakeDo.ROOM_DO,
      WS_RATE_LIMITER: wsLimiter.binding,
    };

    const makeReq = () =>
      new Request("https://watchparty.example/v1/rooms/ABCDEF/ws", {
        method: "GET",
        headers: {
          Upgrade: "websocket",
          "CF-Connecting-IP": "192.0.2.5",
        },
      });

    const first = await worker.fetch(makeReq(), env);
    assert.equal(first.status, 200);
    const blocked = await worker.fetch(makeReq(), env);
    assert.equal(blocked.status, 429);
    const json = (await blocked.json()) as { error: { code: string } };
    assert.equal(json.error.code, ERROR_CODES.rateLimited);
    assert.equal(fakeDo.getFetchCount(), 1);
    assert.deepEqual(wsLimiter.calls, ["ip:192.0.2.5", "ip:192.0.2.5"]);
  });

  it("falls back to in-memory limiter when WS_RATE_LIMITER binding is absent", async () => {
    const fakeDo = createFakeRoomDoNamespace(200, { ok: true });
    const env: Env = { ROOM_DO: fakeDo.ROOM_DO };

    const makeReq = () =>
      new Request("https://watchparty.example/v1/rooms/ABCDEF/ws", {
        method: "GET",
        headers: {
          Upgrade: "websocket",
          "CF-Connecting-IP": "198.51.100.250",
        },
      });

    for (let i = 0; i < 60; i++) {
      assert.equal((await worker.fetch(makeReq(), env)).status, 200);
    }
    const blocked = await worker.fetch(makeReq(), env);
    assert.equal(blocked.status, 429);
    assert.equal(fakeDo.getFetchCount(), 60);
  });
});

describe("WatchPartyRoomDO pending WebSocket cap", () => {
  async function createRoomDo() {
    const state = new MockDurableObjectState();
    const env: Env = { ROOM_DO: {} as Env["ROOM_DO"] };
    const roomDo = new WatchPartyRoomDO(
      state as unknown as DurableObjectState,
      env,
    );
    const createRes = await roomDo.fetch(
      new Request("https://room.internal/internal/create", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ roomCode: "ABCDEF", displayName: "Host" }),
      }),
    );
    assert.equal(createRes.status, 201);
    const created = (await createRes.json()) as {
      memberId: string;
      memberToken: string;
    };
    return { roomDo, state, hostToken: created.memberToken };
  }

  it("caps concurrent pending:* WebSockets at MAX_PENDING_SOCKETS_PER_ROOM with 429", async () => {
    const { roomDo, state, hostToken } = await createRoomDo();
    const alarmsAfterCreate = state.alarms.length;

    for (let i = 0; i < MAX_PENDING_SOCKETS_PER_ROOM; i++) {
      const res = await roomDo.fetch(
        new Request("https://room.internal/internal/ws", {
          method: "GET",
          headers: { Upgrade: "websocket" },
        }),
      );
      assert.equal(res.status, 101);
    }

    assert.equal(state.accepted.length, MAX_PENDING_SOCKETS_PER_ROOM);
    assert.equal(state.alarms.length, alarmsAfterCreate + MAX_PENDING_SOCKETS_PER_ROOM);

    // Next unauthenticated upgrade must be rejected with 429 before acceptWebSocket / setAlarm.
    const rejected = await roomDo.fetch(
      new Request("https://room.internal/internal/ws", {
        method: "GET",
        headers: { Upgrade: "websocket" },
      }),
    );
    assert.equal(rejected.status, 429);
    const body = (await rejected.json()) as { error: { code: string } };
    assert.equal(body.error.code, ERROR_CODES.rateLimited);
    assert.equal(state.accepted.length, MAX_PENDING_SOCKETS_PER_ROOM);
    assert.equal(state.alarms.length, alarmsAfterCreate + MAX_PENDING_SOCKETS_PER_ROOM);

    // Promoting one pending socket frees a slot for a new unauthenticated upgrade
    // even though the promoted socket keeps its immutable `pending:` tag.
    const firstPending = state.accepted[0]!.ws;
    await roomDo.webSocketMessage(
      firstPending as unknown as WebSocket,
      JSON.stringify({ type: "auth", token: hostToken }),
    );
    assert.equal(state.getTags(firstPending)[0]?.startsWith("pending:"), true);

    const allowedAgain = await roomDo.fetch(
      new Request("https://room.internal/internal/ws", {
        method: "GET",
        headers: { Upgrade: "websocket" },
      }),
    );
    assert.equal(allowedAgain.status, 101);
    assert.equal(state.accepted.length, MAX_PENDING_SOCKETS_PER_ROOM + 1);

    // Authenticated ?token= upgrades bypass the pending cap.
    const authedUpgrade = await roomDo.fetch(
      new Request(`https://room.internal/internal/ws?token=${encodeURIComponent(hostToken)}`, {
        method: "GET",
        headers: { Upgrade: "websocket" },
      }),
    );
    assert.equal(authedUpgrade.status, 101);
  });
});
