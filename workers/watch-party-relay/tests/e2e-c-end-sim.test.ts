import assert from "node:assert/strict";
import { describe, it, after } from "node:test";
import { WebSocket } from "ws";
import { createRelayServer, type RelayServerHandle } from "../src/node/server.js";
import { MAX_BODY_BYTES, PENDING_AUTH_TIMEOUT_MS } from "../src/core/constants.js";

interface Ctx {
  handle: RelayServerHandle;
  base: string;
  wsBase: string;
}

async function boot(): Promise<Ctx> {
  const handle = createRelayServer();
  const { port, host } = await handle.listen(0);
  return { handle, base: `http://${host}:${port}`, wsBase: `ws://${host}:${port}` };
}

async function postJson(url: string, body: unknown): Promise<{ status: number; json: any }> {
  const res = await fetch(url, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
  let json: any = null;
  try {
    json = await res.json();
  } catch {
    json = null;
  }
  return { status: res.status, json };
}

function waitForOpen(ws: WebSocket): Promise<void> {
  return new Promise((resolve, reject) => {
    ws.once("open", () => resolve());
    ws.once("error", reject);
    ws.once("unexpected-response", (_req: unknown, res: any) => {
      let body = "";
      res.on("data", (c: Buffer) => {
        body += c.toString("utf8");
      });
      res.on("end", () => {
        reject(new Error(`unexpected-response status=${res.statusCode} body=${body}`));
      });
    });
  });
}

function waitForClose(ws: WebSocket, timeoutMs = 2000): Promise<{ code: number; reason: string }> {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error("waitForClose timed out")), timeoutMs);
    ws.once("close", (code: number, reasonBuf: Buffer) => {
      clearTimeout(timer);
      resolve({ code, reason: reasonBuf.toString("utf8") });
    });
  });
}

// ---------------------------------------------------------------------------
// MessageCollector: the relay frequently sends two or more messages back to
// back with NO network round-trip in between (e.g. an `error` immediately
// followed by a fresh `state:snapshot`, or a `state:snapshot` pushed
// synchronously as part of completing a v1 query-token WS handshake). If a
// test sequentially does `await waitForX(); await waitForY();` using two
// separate one-shot `ws.on("message", ...)` listeners, the second message can
// arrive and be silently dropped by the EventEmitter before the second
// listener is even attached -- a real, reproducible hang, but a bug in the
// *test harness*, not the relay. A collector sidesteps this: it is armed
// once, at connection time, buffers every message in arrival order, and each
// `next(predicate)` call scans forward from a private cursor so nothing is
// ever missed, regardless of how tightly two server sends are packed.
// ---------------------------------------------------------------------------
function armCollector(ws: WebSocket) {
  const buffer: any[] = [];
  ws.on("message", (data: Buffer | string) => {
    const text = typeof data === "string" ? data : data.toString("utf8");
    if (text === "ping" || text === "pong") {
      buffer.push({ __raw: text });
      return;
    }
    try {
      buffer.push(JSON.parse(text));
    } catch {
      // Ignore malformed frames here; dedicated malformed-input assertions
      // send and check those directly without going through the collector.
    }
  });
  let cursor = 0;
  return {
    next(predicate: (m: any) => boolean, timeoutMs = 2000): Promise<any> {
      return new Promise((resolve, reject) => {
        const deadline = Date.now() + timeoutMs;
        const tick = () => {
          while (cursor < buffer.length) {
            const m = buffer[cursor];
            cursor += 1;
            if (predicate(m)) {
              resolve(m);
              return;
            }
          }
          if (Date.now() > deadline) {
            reject(new Error("MessageCollector.next timed out waiting for a matching message"));
            return;
          }
          setTimeout(tick, 5);
        };
        tick();
      });
    },
    all(): readonly any[] {
      return buffer;
    },
  };
}
type Collector = ReturnType<typeof armCollector>;

async function connectV2Auth(
  wsBase: string,
  roomCode: string,
  token: string,
): Promise<{ ws: WebSocket; collector: Collector; initialSnapshot: any }> {
  const ws = new WebSocket(`${wsBase}/v1/rooms/${roomCode}/ws`);
  const collector = armCollector(ws);
  await waitForOpen(ws);
  ws.send(JSON.stringify({ type: "auth", token }));
  const initialSnapshot = await collector.next((m) => m.type === "state:snapshot");
  return { ws, collector, initialSnapshot };
}

async function connectV1Query(
  wsBase: string,
  roomCode: string,
  token: string,
): Promise<{ ws: WebSocket; collector: Collector; initialSnapshot: any }> {
  const qp = new URLSearchParams({ token }).toString();
  const ws = new WebSocket(`${wsBase}/v1/rooms/${roomCode}/ws?${qp}`);
  // Armed BEFORE awaiting open: a v1 query-token connection gets its initial
  // state:snapshot pushed synchronously as part of completing the WS
  // handshake (no round trip needed first), so the listener must already be
  // in place by the time "open" fires.
  const collector = armCollector(ws);
  await waitForOpen(ws);
  const initialSnapshot = await collector.next((m) => m.type === "state:snapshot");
  return { ws, collector, initialSnapshot };
}

describe("Real C-End Multi-Client E2E Simulation (real Node relay, zero mocks)", () => {
  let ctx: Ctx;

  after(async () => {
    if (ctx) await ctx.handle.close();
  });

  it("1) health check reports protocolVersion 2 / minClientVersion 1 / runtime node", async () => {
    ctx = await boot();
    const res = await fetch(`${ctx.base}/v1/health`);
    const body = (await res.json()) as any;
    assert.equal(body.ok, true);
    assert.equal(body.protocolVersion, "2");
    assert.equal(body.minClientVersion, "1");
    assert.equal(body.runtime, "node");
  });

  it("2) localFilename is stripped server-side; tvdbId + protocolVersion survive create", async () => {
    const { status, json: created } = await postJson(`${ctx.base}/v1/rooms`, {
      displayName: "Alice",
      controlMode: "shared",
      media: {
        title: "Pilot",
        localFilename: "/Users/alice/secret.mkv",
        tvdbId: "81189",
        providerIds: {},
      },
    });
    assert.equal(status, 201);
    assert.equal(created.protocolVersion, "2");
    assert.equal(created.snapshot.media.localFilename, undefined);
    assert.equal(created.snapshot.media.tvdbId, "81189");

    const roomCode: string = created.roomCode;
    const joinToken: string = created.joinToken;
    const hostToken: string = created.memberToken;
    const { ws: hostWs, collector: hostC } = await connectV2Auth(ctx.wsBase, roomCode, hostToken);

    // 3) Guest1 + Guest2 via v2 first-frame auth, LegacyV1Guest via ?token= query -- all synced.
    const g1Join = await postJson(`${ctx.base}/v1/rooms/${roomCode}/join`, {
      joinToken,
      displayName: "Guest1",
    });
    const g2Join = await postJson(`${ctx.base}/v1/rooms/${roomCode}/join`, {
      joinToken,
      displayName: "Guest2",
    });
    const legacyJoin = await postJson(`${ctx.base}/v1/rooms/${roomCode}/join`, {
      joinToken,
      displayName: "LegacyV1Guest",
    });
    assert.equal(g1Join.status, 200);
    assert.equal(g2Join.status, 200);
    assert.equal(legacyJoin.status, 200);

    const { ws: guest1Ws, collector: g1C } = await connectV2Auth(ctx.wsBase, roomCode, g1Join.json.memberToken);
    const { ws: guest2Ws, collector: g2C } = await connectV2Auth(ctx.wsBase, roomCode, g2Join.json.memberToken);
    const { ws: legacyWs } = await connectV1Query(ctx.wsBase, roomCode, legacyJoin.json.memberToken);

    for (const ws of [hostWs, guest1Ws, guest2Ws, legacyWs]) {
      assert.equal(ws.readyState, ws.OPEN);
    }

    // 4) Unauthenticated WS: bad token on v2 first frame -> closed 4008.
    const badWs = new WebSocket(`${ctx.wsBase}/v1/rooms/${roomCode}/ws`);
    await waitForOpen(badWs);
    badWs.send(JSON.stringify({ type: "auth", token: "not-a-real-token" }));
    const badClose = await waitForClose(badWs);
    assert.equal(badClose.code, 4008);

    // 4b) Unauthenticated WS sending a non-auth frame first -> also closed 4008.
    const badWs2 = new WebSocket(`${ctx.wsBase}/v1/rooms/${roomCode}/ws`);
    await waitForOpen(badWs2);
    badWs2.send(JSON.stringify({ type: "chat:send", text: "hi" }));
    const badClose2 = await waitForClose(badWs2);
    assert.equal(badClose2.code, 4008);

    // 5) ping/pong round trip. NOTE: the actual relay protocol uses a
    // plain-text "ping" -> "pong" echo (PING_TEXT/PONG_TEXT in
    // core/constants.ts), NOT a JSON {clientTimeMs, serverTimeMs} message --
    // there is no NTP-style timestamped ping message type in protocol.ts
    // today. Testing the actual wire behavior:
    hostWs.send("ping");
    await hostC.next((m) => m.__raw === "pong");

    // 6) Host plays, advances to 1800s at 1.25x, LateGuest3 joins mid-session
    // and immediately gets positionSeconds >= 1800 & playbackRate 1.25.
    hostWs.send(JSON.stringify({ type: "room:control", action: "play", positionSeconds: 1800 }));
    await hostC.next((m) => m.type === "state:snapshot" && m.snapshot.positionSeconds === 1800);
    hostWs.send(JSON.stringify({ type: "room:control", action: "rate", playbackRate: 1.25 }));
    await hostC.next((m) => m.type === "state:snapshot" && m.snapshot.playbackRate === 1.25);

    const late3Join = await postJson(`${ctx.base}/v1/rooms/${roomCode}/join`, {
      joinToken,
      displayName: "LateGuest3",
    });
    assert.equal(late3Join.status, 200);
    assert.ok(late3Join.json.snapshot.positionSeconds >= 1800);
    assert.equal(late3Join.json.snapshot.playbackRate, 1.25);
    const {
      ws: late3Ws,
      collector: late3C,
      initialSnapshot: late3Snap,
    } = await connectV2Auth(ctx.wsBase, roomCode, late3Join.json.memberToken);
    assert.ok(late3Snap.snapshot.positionSeconds >= 1800);
    assert.equal(late3Snap.snapshot.playbackRate, 1.25);

    // 7) Stale baseEpoch CAS rejection on room:control -> typed error + fresh snapshot.
    const currentEpoch = late3Snap.snapshot.epoch;
    hostWs.send(
      JSON.stringify({
        type: "room:control",
        action: "setLocked",
        isLocked: true,
        baseEpoch: currentEpoch - 1,
      }),
    );
    const staleErr = await hostC.next((m) => m.type === "error");
    assert.equal(staleErr.code, "stale_epoch");
    assert.equal(staleErr.currentEpoch, currentEpoch);
    const freshAfterStale = await hostC.next((m) => m.type === "state:snapshot");
    assert.equal(freshAfterStale.snapshot.isLocked, false);

    // 8) hostOnly gating, shared allows guest control, hostOnly re-gates.
    hostWs.send(JSON.stringify({ type: "room:control", action: "setControlMode", controlMode: "hostOnly" }));
    await hostC.next((m) => m.type === "state:snapshot" && m.snapshot.controlMode === "hostOnly");

    guest1Ws.send(JSON.stringify({ type: "room:control", action: "pause" }));
    // Non-host playback mutation under hostOnly throws RelayError(notHost) inside
    // applyControl, which the registry's catch-all answers with only an `error`
    // message (no follow-up snapshot) -- assert on the actual wire behavior.
    const rejectedErr = await g1C.next((m) => m.type === "error");
    assert.equal(rejectedErr.code, "not_host");

    hostWs.send(JSON.stringify({ type: "room:control", action: "setControlMode", controlMode: "shared" }));
    await hostC.next((m) => m.type === "state:snapshot" && m.snapshot.controlMode === "shared");

    // Clear the shared-mode 1200ms control-arbitration window (SHARED_CONTROL_ARBITRATION_MS)
    // left over from the host's earlier play/rate calls, so guest1's own pause below is
    // evaluated on its merits rather than silently arbitration-blocked.
    await new Promise((resolve) => setTimeout(resolve, 1300));

    guest1Ws.send(JSON.stringify({ type: "room:control", action: "pause" }));
    const sharedPause = await g1C.next((m) => m.type === "state:snapshot" && m.snapshot.playbackState === "paused");
    assert.equal(sharedPause.snapshot.playbackState, "paused");
    guest1Ws.send(JSON.stringify({ type: "room:control", action: "seek", positionSeconds: 1850 }));
    await g1C.next((m) => m.type === "state:snapshot" && m.snapshot.positionSeconds === 1850);

    hostWs.send(JSON.stringify({ type: "room:control", action: "setControlMode", controlMode: "hostOnly" }));
    await hostC.next((m) => m.type === "state:snapshot" && m.snapshot.controlMode === "hostOnly");
    hostWs.send(JSON.stringify({ type: "room:control", action: "play", positionSeconds: 1850 }));
    const regatedSnap = await hostC.next((m) => m.type === "state:snapshot" && m.snapshot.playbackState === "playing");

    guest1Ws.send(JSON.stringify({ type: "room:control", action: "pause" }));
    const regatedErr = await g1C.next((m) => m.type === "error");
    assert.equal(regatedErr.code, "not_host");

    // 9) Guest2 buffering pauses room; host room:resume_anyway resumes it.
    guest2Ws.send(JSON.stringify({ type: "state:update", isBuffering: true }));
    await g2C.next((m) => m.type === "state:snapshot" && m.snapshot.playbackState === "buffering");
    hostWs.send(JSON.stringify({ type: "room:resume_anyway" }));
    await hostC.next((m) => m.type === "state:snapshot" && m.snapshot.playbackState === "playing");

    // 10) member:media mismatch is exposed on the member's mediaKey in snapshots.
    guest1Ws.send(JSON.stringify({ type: "member:media", mediaKey: "wrong-media-key-xyz" }));
    const mediaKeySnap = await hostC.next((m) => m.type === "state:snapshot");
    const guest1Member = mediaKeySnap.snapshot.members.find((mm: any) => mm.displayName === "Guest1");
    assert.equal(guest1Member.mediaKey, "wrong-media-key-xyz");

    // 11) Chat burst + malformed non-string chat:send does not crash the server;
    // control characters are sanitized out.
    guest2Ws.send(JSON.stringify({ type: "chat:send", text: "hello\u0007world\u0000!" }));
    const chatMsg = await hostC.next((m) => m.type === "chat:message");
    assert.ok(!/[\u0000-\u001F\u007F]/.test(chatMsg.message.text));

    guest2Ws.send(JSON.stringify({ type: "chat:send", text: 12345 as unknown as string }));
    // Server must still be alive and respond to subsequent valid traffic.
    guest2Ws.send("ping");
    await g2C.next((m) => m.__raw === "pong");

    // 12) Replaced connection: Guest2 opens a second WS -> old Guest2 WS gets 4000.
    const guest2OldClosePromise = waitForClose(guest2Ws);
    const { ws: guest2SecondWs, collector: g2SecondC } = await connectV2Auth(
      ctx.wsBase,
      roomCode,
      g2Join.json.memberToken,
    );
    const guest2OldClose = await guest2OldClosePromise;
    assert.equal(guest2OldClose.code, 4000);
    assert.equal(guest2SecondWs.readyState, guest2SecondWs.OPEN);

    // 13) Kick Guest1 -> Guest1 WS closed with 4003.
    const guest1ClosePromise = waitForClose(guest1Ws);
    hostWs.send(JSON.stringify({ type: "room:control", action: "kick", memberId: g1Join.json.memberId }));
    const guest1Close = await guest1ClosePromise;
    assert.equal(guest1Close.code, 4003);

    // 14) Episode switch via setMedia (new tvdbId, episode 2) -> epoch increments,
    // remaining guests (Guest2, LateGuest3) receive the new media.
    const epochBeforeSwitch = regatedSnap.snapshot.epoch;
    hostWs.send(
      JSON.stringify({
        type: "room:control",
        action: "setMedia",
        media: {
          title: "Episode 2",
          tvdbId: "81190",
          episodeNumber: 2,
          seasonNumber: 1,
          providerIds: {},
        },
      }),
    );
    const guest2NewMedia = await g2SecondC.next((m) => m.type === "state:snapshot" && m.snapshot.media?.episodeNumber === 2);
    const late3NewMedia = await late3C.next((m) => m.type === "state:snapshot" && m.snapshot.media?.episodeNumber === 2);
    assert.equal(guest2NewMedia.snapshot.media.tvdbId, "81190");
    assert.equal(late3NewMedia.snapshot.media.tvdbId, "81190");
    assert.ok(guest2NewMedia.snapshot.epoch > epochBeforeSwitch);

    // 15) Lock room -> new HTTP /join rejected with 403 room_locked.
    hostWs.send(JSON.stringify({ type: "room:control", action: "setLocked", isLocked: true }));
    await hostC.next((m) => m.type === "state:snapshot" && m.snapshot.isLocked === true);
    const lockedJoin = await postJson(`${ctx.base}/v1/rooms/${roomCode}/join`, {
      joinToken,
      displayName: "Intruder",
    });
    assert.equal(lockedJoin.status, 403);
    assert.equal(lockedJoin.json.error.code, "room_locked");

    // 16) Host ends room -> all remaining sockets closed.
    const guest2ClosePromise = waitForClose(guest2SecondWs);
    const late3ClosePromise = waitForClose(late3Ws);
    hostWs.send(JSON.stringify({ type: "room:end" }));
    const guest2EndClose = await guest2ClosePromise;
    const late3EndClose = await late3ClosePromise;
    // room:end now closes remaining member sockets with WS_CLOSE_ROOM_ENDED
    // (4001) per a04/a05's fix (swarm #149/#150), matching the v2 close-code
    // taxonomy; the pre-close room:ended{reason:"host_ended"} broadcast is unchanged.
    assert.equal(guest2EndClose.code, 4001);
    assert.equal(late3EndClose.code, 4001);

    for (const ws of [hostWs, badWs, badWs2]) {
      try {
        ws.close();
      } catch {
        // Ignore.
      }
    }
  });

  it("17) per-IP rate limit on room creation returns 429 on rapid burst", async () => {
    const burst: Promise<{ status: number; json: any }>[] = [];
    for (let i = 0; i < 25; i++) {
      burst.push(postJson(`${ctx.base}/v1/rooms`, { displayName: `Burst${i}` }));
    }
    const results = await Promise.all(burst);
    const rateLimited = results.filter((r) => r.status === 429);
    assert.ok(rateLimited.length > 0, "expected at least one 429 rate_limited response in a 25-request burst");
    for (const r of rateLimited) {
      assert.equal(r.json.error.code, "rate_limited");
    }
  });

  // Tests 18-20 each boot their OWN isolated relay server (rather than reusing
  // the shared `ctx` / shared client IP) so they can never be collaterally
  // 429-rate-limited by test 17's deliberate room-creation burst against the
  // same create-rate-limiter bucket, regardless of execution order.
  it("18) JSON {type:'ping'} NTP-style ping returns {type:'pong'} with sane serverTimeMs bounds", async () => {
    const local = await boot();
    try {
      const created = await postJson(`${local.base}/v1/rooms`, { displayName: "PingHost" });
      assert.equal(created.status, 201);
      const { ws, collector } = await connectV2Auth(local.wsBase, created.json.roomCode, created.json.memberToken);

      const clientTimeMs = Date.now();
      const beforeSendMs = Date.now();
      ws.send(JSON.stringify({ type: "ping", clientTimeMs }));
      const pong = await collector.next((m) => m.type === "pong");
      const afterReceiveMs = Date.now();

      assert.equal(pong.clientTimeMs, clientTimeMs);
      assert.equal(typeof pong.serverTimeMs, "number");
      // serverTimeMs must be a real wall-clock timestamp taken between when we
      // sent and when we received the reply, not an echo of clientTimeMs and
      // not some fixed/zero sentinel.
      assert.ok(pong.serverTimeMs >= beforeSendMs - 50 && pong.serverTimeMs <= afterReceiveMs + 50);

      // JSON ping/pong must not disturb the plain-text PING_TEXT/PONG_TEXT path
      // used for the CF auto-response heartbeat -- both forms must coexist.
      ws.send("ping");
      await collector.next((m) => m.__raw === "pong");

      ws.close();
    } finally {
      await local.handle.close();
    }
  });

  it("19) oversized WS text frame (> MAX_BODY_BYTES) is rejected without crashing the relay", async () => {
    const local = await boot();
    try {
      const created = await postJson(`${local.base}/v1/rooms`, { displayName: "OversizeHost" });
      assert.equal(created.status, 201);
      const { ws } = await connectV2Auth(local.wsBase, created.json.roomCode, created.json.memberToken);

      const oversizedPayload = JSON.stringify({
        type: "chat:send",
        text: "x".repeat(MAX_BODY_BYTES + 1024),
      });
      ws.send(oversizedPayload);
      const closed = await waitForClose(ws, 4000);
      // The underlying `ws` server enforces `maxPayload` itself (not a typed
      // app-level error frame), so the exact close code is whatever the `ws`
      // library uses for an over-limit frame -- assert only that it is NOT a
      // normal 1000 clean close, i.e. the oversized frame was rejected rather
      // than silently accepted.
      assert.notEqual(closed.code, 1000);

      // The relay process itself must still be healthy for other clients.
      const res = await fetch(`${local.base}/v1/health`);
      assert.equal(res.status, 200);
    } finally {
      await local.handle.close();
    }
  });

  it(
    "20) v2 pending socket with no auth frame is closed 4008 after PENDING_AUTH_TIMEOUT_MS",
    { timeout: PENDING_AUTH_TIMEOUT_MS + 10000 },
    async () => {
      const local = await boot();
      try {
        const created = await postJson(`${local.base}/v1/rooms`, { displayName: "SilentHost" });
        assert.equal(created.status, 201);
        const silentWs = new WebSocket(`${local.wsBase}/v1/rooms/${created.json.roomCode}/ws`);
        await waitForOpen(silentWs);
        // Send nothing at all -- not even a ping -- and wait past
        // PENDING_AUTH_TIMEOUT_MS; the pending socket must be closed
        // unauthorized on its own, with no client action required.
        const closed = await waitForClose(silentWs, PENDING_AUTH_TIMEOUT_MS + 5000);
        assert.equal(closed.code, 4008);
      } finally {
        await local.handle.close();
      }
    },
  );
});
