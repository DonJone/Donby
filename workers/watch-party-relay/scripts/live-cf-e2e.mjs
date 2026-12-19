#!/usr/bin/env node
// Standalone live Cloudflare Worker (v2 + v1-compat) end-to-end verification
// script for watch-party-relay. NOT wired into `npm test` / CI — run it
// manually against a live deployment, normally right after deploying
// protocol v2 to confirm nothing regressed for v1 clients and that all new
// v2 behavior works against the real Durable Object (not just the Node
// relay used by tests/e2e-c-end-sim.test.ts and the Swift loopback tests).
//
// Usage:
//   node workers/watch-party-relay/scripts/live-cf-e2e.mjs [--url https://watchparty.donnny.dpdns.org]
//
// Safety / hygiene:
//   - Creates at most MAX_ROOMS (12) rooms for the entire run; refuses to
//     create more so a misbehaving scenario can never room-spam the live
//     deployment.
//   - Every room created is torn down in a `finally` block (room:end over
//     the wire, or a plain socket close when no authenticated socket is
//     available), independent of whether its scenario passed or failed.
//   - Read-only towards everything except the rooms it creates itself.

import { WebSocket } from "ws";

const args = process.argv.slice(2);
function argValue(name, fallback) {
  const idx = args.indexOf(`--${name}`);
  return idx >= 0 && args[idx + 1] ? args[idx + 1] : fallback;
}

const BASE = argValue("url", "https://watchparty.donnny.dpdns.org").replace(/\/+$/, "");
const WS_BASE = BASE.replace(/^http/, "ws");

const MAX_ROOMS = 12;
let roomsCreated = 0;

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function assert(cond, msg) {
  if (!cond) throw new Error(msg || "assertion failed");
}

async function postJson(path, body) {
  const res = await fetch(`${BASE}${path}`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
  let json = null;
  try {
    json = await res.json();
  } catch {
    json = null;
  }
  return { status: res.status, json };
}

async function createRoom(displayName, opts = {}) {
  if (roomsCreated >= MAX_ROOMS) {
    throw new Error(
      `Refusing to create room #${roomsCreated + 1}: live-cf-e2e.mjs budget is ${MAX_ROOMS} rooms per run.`,
    );
  }
  roomsCreated += 1;
  const { status, json } = await postJson("/v1/rooms", { displayName, ...opts });
  if (status !== 201) throw new Error(`createRoom(${displayName}) failed: ${status} ${JSON.stringify(json)}`);
  return json;
}

function waitForOpen(ws) {
  return new Promise((resolve, reject) => {
    ws.once("open", resolve);
    ws.once("error", reject);
    ws.once("unexpected-response", (_req, res) => {
      let body = "";
      res.on("data", (c) => {
        body += c.toString("utf8");
      });
      res.on("end", () => reject(new Error(`unexpected-response status=${res.statusCode} body=${body}`)));
    });
  });
}

function waitForClose(ws, timeoutMs = 5000) {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error("waitForClose timed out")), timeoutMs);
    ws.once("close", (code, reasonBuf) => {
      clearTimeout(timer);
      resolve({ code, reason: reasonBuf ? reasonBuf.toString("utf8") : "" });
    });
  });
}

// Same buffered-message collector pattern as tests/e2e-c-end-sim.test.ts:
// the relay frequently sends two or more messages back to back with no
// network round-trip in between, so sequential one-shot `ws.on("message")`
// listeners can silently drop the second message. A collector buffers every
// message in arrival order and scans forward from a private cursor.
function armCollector(ws) {
  const buffer = [];
  ws.on("message", (data) => {
    const text = typeof data === "string" ? data : data.toString("utf8");
    if (text === "ping" || text === "pong") {
      buffer.push({ __raw: text });
      return;
    }
    try {
      buffer.push(JSON.parse(text));
    } catch {
      // Ignore malformed frames here.
    }
  });
  let cursor = 0;
  return {
    next(predicate, timeoutMs = 5000) {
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
          setTimeout(tick, 25);
        };
        tick();
      });
    },
    all() {
      return buffer;
    },
  };
}

async function connectV2Auth(roomCode, token) {
  const ws = new WebSocket(`${WS_BASE}/v1/rooms/${roomCode}/ws`);
  const collector = armCollector(ws);
  await waitForOpen(ws);
  ws.send(JSON.stringify({ type: "auth", token }));
  const initialSnapshot = await collector.next((m) => m.type === "state:snapshot");
  return { ws, collector, initialSnapshot };
}

async function connectV1Query(roomCode, token) {
  const qp = new URLSearchParams({ token }).toString();
  const ws = new WebSocket(`${WS_BASE}/v1/rooms/${roomCode}/ws?${qp}`);
  // Armed before awaiting open: a v1 query-token connection can get its
  // initial state:snapshot pushed synchronously as part of completing the
  // WS handshake.
  const collector = armCollector(ws);
  await waitForOpen(ws);
  const initialSnapshot = await collector.next((m) => m.type === "state:snapshot");
  return { ws, collector, initialSnapshot };
}

// Best-effort room teardown: sends room:end over an authenticated socket if
// one is given and still open, then closes it. Never throws.
async function endRoomQuietly(ws) {
  try {
    if (ws && ws.readyState === ws.OPEN) {
      ws.send(JSON.stringify({ type: "room:end" }));
      await sleep(150);
    }
  } catch {
    // Best effort only.
  }
  try {
    if (ws) ws.close();
  } catch {
    // Already closed.
  }
}

const results = [];
async function scenario(name, fn) {
  process.stdout.write(`\n\u25b6 ${name}\n`);
  try {
    await fn();
    results.push({ name, ok: true });
    console.log(`  \u2714 ${name}`);
  } catch (err) {
    results.push({ name, ok: false, error: err });
    console.log(`  \u2716 ${name}: ${err && err.message ? err.message : err}`);
  }
}

async function main() {
  console.log(`live-cf-e2e: target = ${BASE}`);

  await scenario("1) /v1/health reports protocolVersion 2 on cloudflare-do", async () => {
    const res = await fetch(`${BASE}/v1/health`);
    const body = await res.json();
    assert(body.ok === true, "ok !== true");
    assert(body.runtime === "cloudflare-do", `expected runtime=cloudflare-do, got ${body.runtime}`);
    assert(body.protocolVersion === "2", `expected protocolVersion=2, got ${body.protocolVersion}`);
    assert(body.minClientVersion === "1", `expected minClientVersion=1, got ${body.minClientVersion}`);
  });

  await scenario("2) v1 ?token= auth + text ping/pong", async () => {
    const created = await createRoom("V1Host");
    let ws;
    try {
      const conn = await connectV1Query(created.roomCode, created.memberToken);
      ws = conn.ws;
      assert(conn.initialSnapshot.snapshot.roomCode === created.roomCode, "v1 snapshot roomCode mismatch");
      ws.send("ping");
      await conn.collector.next((m) => m.__raw === "pong", 5000);
    } finally {
      await endRoomQuietly(ws);
    }
  });

  await scenario("3) v2 first-frame auth + localFilename stripped on create", async () => {
    const created = await createRoom("V2Host", {
      media: { title: "Pilot", localFilename: "/Users/alice/secret.mkv", providerIds: {}, tvdbId: "81189" },
    });
    assert(created.snapshot.media?.localFilename === undefined, "localFilename leaked in create response");
    assert(created.snapshot.media?.tvdbId === "81189", "tvdbId did not survive create");
    let ws;
    try {
      const conn = await connectV2Auth(created.roomCode, created.memberToken);
      ws = conn.ws;
      assert(
        conn.initialSnapshot.snapshot.media?.localFilename === undefined,
        "localFilename leaked over v2 first-frame auth snapshot",
      );
    } finally {
      await endRoomQuietly(ws);
    }
  });

  await scenario("4) v2 pending socket with no auth frame closes 4008 (~10s)", async () => {
    const created = await createRoom("SilentHost");
    const ws = new WebSocket(`${WS_BASE}/v1/rooms/${created.roomCode}/ws`);
    try {
      await waitForOpen(ws);
      const closed = await waitForClose(ws, 16000);
      assert(closed.code === 4008, `expected close 4008, got ${closed.code}`);
    } finally {
      let cleanupWs;
      try {
        const conn = await connectV2Auth(created.roomCode, created.memberToken);
        cleanupWs = conn.ws;
      } catch {
        // Room may already be gone / idle-reaped; nothing to clean up.
      }
      await endRoomQuietly(cleanupWs);
    }
  });

  await scenario("5) v2 JSON ping/pong NTP with sane serverTimeMs bounds", async () => {
    const created = await createRoom("PingHost");
    let ws;
    try {
      const conn = await connectV2Auth(created.roomCode, created.memberToken);
      ws = conn.ws;
      const clientTimeMs = Date.now();
      const beforeSendMs = Date.now();
      ws.send(JSON.stringify({ type: "ping", clientTimeMs }));
      const pong = await conn.collector.next((m) => m.type === "pong", 5000);
      const afterReceiveMs = Date.now();
      assert(pong.clientTimeMs === clientTimeMs, "pong did not echo clientTimeMs");
      assert(typeof pong.serverTimeMs === "number", "pong.serverTimeMs missing");
      assert(
        pong.serverTimeMs >= beforeSendMs - 1000 && pong.serverTimeMs <= afterReceiveMs + 1000,
        "serverTimeMs out of sane bounds for a live round trip",
      );
    } finally {
      await endRoomQuietly(ws);
    }
  });

  await scenario("6) stale baseEpoch on room:control is rejected with stale_epoch", async () => {
    const created = await createRoom("EpochHost", { media: { title: "Pilot", providerIds: {} } });
    let ws;
    try {
      const conn = await connectV2Auth(created.roomCode, created.memberToken);
      ws = conn.ws;
      const baseEpoch0 = conn.initialSnapshot.snapshot.epoch;
      ws.send(
        JSON.stringify({
          type: "room:control",
          action: "setMedia",
          media: { title: "Next", providerIds: {} },
          baseEpoch: baseEpoch0,
        }),
      );
      await conn.collector.next((m) => m.type === "state:snapshot" && m.snapshot.epoch === baseEpoch0 + 1, 5000);
      ws.send(
        JSON.stringify({
          type: "room:control",
          action: "setMedia",
          media: { title: "Stale", providerIds: {} },
          baseEpoch: baseEpoch0,
        }),
      );
      const err = await conn.collector.next((m) => m.type === "error", 5000);
      assert(err.code === "stale_epoch", `expected stale_epoch, got ${err.code}`);
    } finally {
      await endRoomQuietly(ws);
    }
  });

  await scenario("7) host disconnect triggers ~15s host failover to guest", async () => {
    const created = await createRoom("FailoverHost");
    let guestWs;
    try {
      const hostConn = await connectV2Auth(created.roomCode, created.memberToken);
      const joined = await postJson(`/v1/rooms/${created.roomCode}/join`, {
        joinToken: created.joinToken,
        displayName: "Guest",
      });
      assert(joined.status === 200, `join failed: ${joined.status}`);
      const guestConn = await connectV2Auth(created.roomCode, joined.json.memberToken);
      guestWs = guestConn.ws;

      hostConn.ws.close();

      const failoverSnap = await guestConn.collector.next(
        (m) => m.type === "state:snapshot" && m.snapshot.hostMemberId === joined.json.memberId,
        20000,
      );
      assert(failoverSnap.snapshot.hostMemberId === joined.json.memberId, "guest never promoted to host after ~15s");
    } finally {
      await endRoomQuietly(guestWs);
    }
  });

  await scenario("8) member buffering pauses room; room:resume_anyway overrides", async () => {
    const created = await createRoom("BufferHost", { pauseOnMemberBuffering: true });
    let hostWs, guestWs;
    try {
      const hostConn = await connectV2Auth(created.roomCode, created.memberToken);
      hostWs = hostConn.ws;
      const joined = await postJson(`/v1/rooms/${created.roomCode}/join`, {
        joinToken: created.joinToken,
        displayName: "Guest",
      });
      assert(joined.status === 200, `join failed: ${joined.status}`);
      const guestConn = await connectV2Auth(created.roomCode, joined.json.memberToken);
      guestWs = guestConn.ws;

      hostWs.send(JSON.stringify({ type: "room:control", action: "play", positionSeconds: 10 }));
      await hostConn.collector.next((m) => m.type === "state:snapshot" && m.snapshot.playbackState === "playing", 5000);

      guestWs.send(JSON.stringify({ type: "state:update", isBuffering: true, playbackState: "buffering" }));
      await hostConn.collector.next((m) => m.type === "state:snapshot" && m.snapshot.playbackState === "buffering", 5000);

      hostWs.send(JSON.stringify({ type: "room:resume_anyway" }));
      await hostConn.collector.next((m) => m.type === "state:snapshot" && m.snapshot.playbackState !== "buffering", 5000);
    } finally {
      await endRoomQuietly(hostWs);
    }
  });

  await scenario("9) two-member member:media mismatch reflected per-member", async () => {
    const created = await createRoom("MediaHost");
    let hostWs;
    try {
      const hostConn = await connectV2Auth(created.roomCode, created.memberToken);
      hostWs = hostConn.ws;
      const joined = await postJson(`/v1/rooms/${created.roomCode}/join`, {
        joinToken: created.joinToken,
        displayName: "Guest",
      });
      assert(joined.status === 200, `join failed: ${joined.status}`);
      const guestConn = await connectV2Auth(created.roomCode, joined.json.memberToken);

      hostWs.send(JSON.stringify({ type: "member:media", mediaKey: "media-A" }));
      guestConn.ws.send(JSON.stringify({ type: "member:media", mediaKey: "media-B" }));

      const snap = await hostConn.collector.next((m) => {
        if (m.type !== "state:snapshot") return false;
        const byId = Object.fromEntries(m.snapshot.members.map((mm) => [mm.id, mm.mediaKey]));
        return byId[created.memberId] === "media-A" && byId[joined.json.memberId] === "media-B";
      }, 5000);
      assert(snap, "mediaKey mismatch never reflected in snapshot");
    } finally {
      await endRoomQuietly(hostWs);
    }
  });

  await scenario(
    "10) duplicate 4000 / lock 403 / room:end 4001 / kick 4003 / oversized frame reject",
    async () => {
      const roomA = await createRoom("DupLockEndHost");
      let firstWs, secondWs;
      try {
        const first = await connectV2Auth(roomA.roomCode, roomA.memberToken);
        firstWs = first.ws;
        const dupClosePromise = waitForClose(firstWs, 5000);
        const second = await connectV2Auth(roomA.roomCode, roomA.memberToken);
        secondWs = second.ws;
        const dupClosed = await dupClosePromise;
        assert(dupClosed.code === 4000, `duplicate connection: expected close 4000, got ${dupClosed.code}`);

        secondWs.send(JSON.stringify({ type: "room:control", action: "setLocked", isLocked: true }));
        await second.collector.next((m) => m.type === "state:snapshot" && m.snapshot.isLocked === true, 5000);
        const lockedJoin = await postJson(`/v1/rooms/${roomA.roomCode}/join`, {
          joinToken: roomA.joinToken,
          displayName: "Blocked",
        });
        assert(lockedJoin.status === 403, `locked join: expected 403, got ${lockedJoin.status}`);

        const endClosePromise = waitForClose(secondWs, 5000);
        secondWs.send(JSON.stringify({ type: "room:end" }));
        const endClosed = await endClosePromise;
        assert(endClosed.code === 4001, `room:end: expected close 4001, got ${endClosed.code}`);
      } finally {
        try {
          firstWs?.close();
        } catch {
          // Already closed.
        }
        try {
          secondWs?.close();
        } catch {
          // Already closed.
        }
      }

      const roomB = await createRoom("KickOversizeHost");
      let hostWs;
      try {
        const hostConn = await connectV2Auth(roomB.roomCode, roomB.memberToken);
        hostWs = hostConn.ws;
        const joined = await postJson(`/v1/rooms/${roomB.roomCode}/join`, {
          joinToken: roomB.joinToken,
          displayName: "Guest",
        });
        assert(joined.status === 200, `join failed: ${joined.status}`);
        const guestConn = await connectV2Auth(roomB.roomCode, joined.json.memberToken);

        const kickClosePromise = waitForClose(guestConn.ws, 5000);
        hostWs.send(JSON.stringify({ type: "room:control", action: "kick", memberId: joined.json.memberId }));
        const kickClosed = await kickClosePromise;
        assert(kickClosed.code === 4003, `kick: expected close 4003, got ${kickClosed.code}`);

        const oversizedClosePromise = waitForClose(hostWs, 5000);
        hostWs.send(JSON.stringify({ type: "chat:send", text: "x".repeat(32 * 1024) }));
        const oversizedClosed = await oversizedClosePromise;
        assert(oversizedClosed.code !== 1000, "oversized frame: expected a non-clean close, got 1000");

        const health = await fetch(`${BASE}/v1/health`);
        assert(health.status === 200, "relay unhealthy after an oversized frame on a different room");
      } finally {
        await endRoomQuietly(hostWs);
      }
    },
  );

  console.log(`\nlive-cf-e2e: created ${roomsCreated}/${MAX_ROOMS} rooms this run.`);
  const failed = results.filter((r) => !r.ok);
  console.log(`\n${results.length - failed.length}/${results.length} scenarios passed.`);
  if (failed.length > 0) {
    console.log("\nFailures:");
    for (const r of failed) {
      console.log(`  - ${r.name}: ${r.error && r.error.message ? r.error.message : r.error}`);
    }
    process.exitCode = 1;
  }
}

main().catch((err) => {
  console.error("live-cf-e2e: fatal error:", err);
  process.exitCode = 1;
});
