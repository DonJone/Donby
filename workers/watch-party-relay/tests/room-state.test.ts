import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  BUFFERING_OVERRIDE_DURATION_MS,
  CHAT_RATE_LIMIT_WINDOW_MS,
  ERROR_CODES,
  HOST_FAILOVER_GRACE_MS,
  MAX_CHAT_MESSAGE_LENGTH,
  MAX_CHAT_MESSAGES_PER_WINDOW,
  MAX_MEMBERS_PER_ROOM,
  MAX_RECENT_CHAT_MESSAGES,
  SHARED_CONTROL_ARBITRATION_MS,
} from "../src/core/constants.js";
import type { WatchPartyMediaDescriptor } from "../src/core/protocol.js";
import { RelayError, RoomState } from "../src/core/room-state.js";

const SAMPLE_MEDIA: WatchPartyMediaDescriptor = {
  serverFingerprint: "https://media.example.com",
  itemId: "item-42",
  providerIds: { tmdb: "12345", imdb: "tt0123456" },
  seriesName: "Test Show",
  seasonNumber: 1,
  episodeNumber: 2,
  title: "Pilot Part 2",
  runtimeTicks: 27_000_000_000,
};

describe("RoomState membership, tokens, lock, and capacity", () => {
  it("creates a room with Swift-aligned snapshot schema and validates join tokens", () => {
    const t0 = 1_700_000_000_000;
    const { room, hostMemberId, hostToken } = RoomState.create(
      {
        displayName: "Alice",
        controlMode: "shared",
        media: SAMPLE_MEDIA,
      },
      t0,
      "ABC234",
    );

    const snap = room.buildSnapshot(hostMemberId, t0);
    assert.equal(snap.roomCode, "ABC234");
    assert.equal(snap.inviteCode, `ABC234:${room.joinToken}`);
    assert.equal(snap.backend, "universalRelay");
    assert.equal(snap.controlMode, "shared");
    assert.equal(snap.isLocked, false);
    assert.equal(snap.hostMemberId, hostMemberId);
    assert.equal(snap.localMemberId, hostMemberId);
    assert.equal(snap.epoch, 0);
    assert.equal(snap.playbackState, "paused");
    assert.equal(snap.positionSeconds, 0);
    assert.equal(snap.playbackRate, 1);
    assert.equal(snap.playbackAgeMs, 0);
    assert.equal(snap.pauseOnMemberBuffering, true);
    assert.deepEqual(snap.media, SAMPLE_MEDIA);
    assert.equal(snap.members.length, 1);
    assert.equal(snap.members[0]?.role, "host");
    assert.equal(room.findMemberByToken(hostToken)?.id, hostMemberId);

    // Wrong join token rejected.
    assert.throws(
      () => room.join("Bob", "wrong-token", t0 + 10),
      (err: unknown) => err instanceof RelayError && err.code === ERROR_CODES.invalidToken,
    );

    // Valid join token succeeds with role "member" (not "guest").
    const bob = room.join("Bob", room.joinToken, t0 + 20);
    assert.equal(bob.reconnected, false);
    assert.equal(room.findMember(bob.memberId)?.role, "member");
    assert.equal(room.findMemberByToken(bob.token)?.id, bob.memberId);
  });

  it("enforces room lock and maximum capacity", () => {
    const t0 = 1_700_000_000_000;
    const { room, hostMemberId } = RoomState.create({ displayName: "Host" }, t0);

    // Lock room -> new joins rejected.
    room.applyControl(hostMemberId, { action: "setLocked", isLocked: true }, t0 + 10);
    assert.throws(
      () => room.join("Intruder", room.joinToken, t0 + 20),
      (err: unknown) => err instanceof RelayError && err.code === ERROR_CODES.locked,
    );

    // Unlock room -> fill to MAX_MEMBERS_PER_ROOM.
    room.applyControl(hostMemberId, { action: "setLocked", isLocked: false }, t0 + 30);
    for (let i = 1; i < MAX_MEMBERS_PER_ROOM; i++) {
      room.join(`User ${i}`, room.joinToken, t0 + 30 + i);
    }
    assert.equal(room.memberCount, MAX_MEMBERS_PER_ROOM);

    // Exceeding capacity rejected.
    assert.throws(
      () => room.join("Overflow", room.joinToken, t0 + 100),
      (err: unknown) => err instanceof RelayError && err.code === ERROR_CODES.roomFull,
    );
  });

  it("preserves memberToken across disconnect and reconnect even when locked", () => {
    const t0 = 1_700_000_000_000;
    const { room, hostMemberId } = RoomState.create({ displayName: "Host" }, t0);
    const bob = room.join("Bob", room.joinToken, t0 + 10);
    room.markConnected(bob.memberId, true, t0 + 15);
    assert.equal(room.findMember(bob.memberId)?.isConnected, true);

    // Disconnect does not delete the member or invalidate their token.
    room.markConnected(bob.memberId, false, t0 + 20);
    assert.equal(room.findMember(bob.memberId)?.isConnected, false);
    assert.equal(room.findMemberByToken(bob.token)?.id, bob.memberId);

    // Lock room; Bob can still reconnect using preserved memberToken.
    room.applyControl(hostMemberId, { action: "setLocked", isLocked: true }, t0 + 25);
    const reconnected = room.join("Bob Reconnected", "ignored-when-reconnecting", t0 + 30, bob.token);
    assert.equal(reconnected.reconnected, true);
    assert.equal(reconnected.memberId, bob.memberId);
    assert.equal(reconnected.token, bob.token);
    assert.equal(room.findMember(bob.memberId)?.displayName, "Bob Reconnected");

    room.markConnected(bob.memberId, true, t0 + 35);
    assert.equal(room.findMember(bob.memberId)?.isConnected, true);
  });
});

describe("RoomState shared-mode 1200ms arbitration and hostOnly gating", () => {
  it("arbitrates conflicting non-host controls within 1200ms in shared mode", () => {
    const t0 = 1_700_000_000_000;
    const { room, hostMemberId } = RoomState.create(
      { displayName: "Host", controlMode: "shared" },
      t0,
    );
    const alice = room.join("Alice", room.joinToken, t0 + 10);
    const bob = room.join("Bob", room.joinToken, t0 + 20);

    // Alice plays at t0 + 1000.
    const r1 = room.applyControl(alice.memberId, { action: "play", positionSeconds: 10 }, t0 + 1000);
    assert.equal(r1.applied, true);
    assert.equal(room.buildSnapshot(alice.memberId, t0 + 1000).playbackState, "playing");

    // Bob tries to pause 500ms later (< 1200ms) -> rejected by arbitration.
    const r2 = room.applyControl(bob.memberId, { action: "pause" }, t0 + 1500);
    assert.equal(r2.applied, false);
    assert.equal(room.buildSnapshot(bob.memberId, t0 + 1500).playbackState, "playing");

    // Alice (same member) can still seek within 1200ms.
    const r3 = room.applyControl(alice.memberId, { action: "seek", positionSeconds: 50 }, t0 + 1600);
    assert.equal(r3.applied, true);
    assert.equal(r3.explicitSeek, true);

    // Host can override within 1200ms.
    const r4 = room.applyControl(hostMemberId, { action: "pause" }, t0 + 1800);
    assert.equal(r4.applied, true);
    assert.equal(room.buildSnapshot(hostMemberId, t0 + 1800).playbackState, "paused");

    // Bob is still blocked within 1200ms of host's action.
    const r5 = room.applyStateUpdate(
      bob.memberId,
      { action: "play", positionSeconds: 50 },
      t0 + 1800 + SHARED_CONTROL_ARBITRATION_MS - 1,
    );
    assert.equal(r5.applied, false);

    // At exactly >= 1200ms later, Bob succeeds via state:update with action.
    const r6 = room.applyStateUpdate(
      bob.memberId,
      { action: "play", positionSeconds: 50 },
      t0 + 1800 + SHARED_CONTROL_ARBITRATION_MS,
    );
    assert.equal(r6.applied, true);
    assert.equal(room.buildSnapshot(bob.memberId, t0 + 1800 + SHARED_CONTROL_ARBITRATION_MS).playbackState, "playing");
  });

  it("enforces hostOnly gating, rate changes, host transfer, and kick", () => {
    const t0 = 1_700_000_000_000;
    const { room, hostMemberId } = RoomState.create(
      { displayName: "Host", controlMode: "hostOnly" },
      t0,
    );
    const guest = room.join("Guest", room.joinToken, t0 + 10);

    // Non-host cannot control playback in hostOnly mode.
    for (const action of [
      { action: "play" as const },
      { action: "pause" as const },
      { action: "seek" as const, positionSeconds: 20 },
      { action: "rate" as const, playbackRate: 1.5 },
    ]) {
      assert.throws(
        () => room.applyControl(guest.memberId, action, t0 + 20),
        (err: unknown) => err instanceof RelayError && err.code === ERROR_CODES.notHost,
      );
    }

    // Host plays at 10s, advances 4s at 1x -> 14s, then changes rate to 2x.
    room.applyControl(hostMemberId, { action: "play", positionSeconds: 10 }, t0 + 1000);
    room.applyControl(hostMemberId, { action: "rate", playbackRate: 2.0 }, t0 + 5000);
    const snap = room.buildSnapshot(hostMemberId, t0 + 7000);
    assert.equal(snap.playbackRate, 2.0);
    assert.equal(snap.positionSeconds, 14);
    assert.equal(snap.playbackAgeMs, 2000);
    // Swift extrapolatedPositionSeconds: 14 + (2000/1000) * 2.0 = 18.
    assert.equal(room.projectPositionSeconds(t0 + 7000), 18);

    // Transfer host to guest.
    room.applyControl(hostMemberId, { action: "transferHost", memberId: guest.memberId }, t0 + 8000);
    assert.equal(room.hostMemberId, guest.memberId);
    assert.equal(room.findMember(hostMemberId)?.role, "member");
    assert.equal(room.findMember(guest.memberId)?.role, "host");

    // New host can kick old host.
    const kickRes = room.applyControl(guest.memberId, { action: "kick", memberId: hostMemberId }, t0 + 9000);
    assert.equal(kickRes.applied, true);
    assert.equal(kickRes.kickedMemberId, hostMemberId);
    assert.equal(room.findMember(hostMemberId), undefined);
  });
});

describe("RoomState media epoch and pauseOnMemberBuffering", () => {
  it("increments epoch and resets playback on setMedia", () => {
    const t0 = 1_700_000_000_000;
    const { room, hostMemberId } = RoomState.create({ displayName: "Host" }, t0);
    room.applyControl(hostMemberId, { action: "play", positionSeconds: 120 }, t0 + 1000);
    const beforeEpoch = room.buildSnapshot(hostMemberId, t0 + 2000).epoch;

    const res = room.applyControl(
      hostMemberId,
      { action: "setMedia", media: SAMPLE_MEDIA },
      t0 + 3000,
    );
    assert.equal(res.applied, true);
    assert.equal(res.explicitSeek, true);

    const after = room.buildSnapshot(hostMemberId, t0 + 3000);
    assert.equal(after.epoch, beforeEpoch + 1);
    assert.equal(after.positionSeconds, 0);
    assert.equal(after.playbackState, "paused");
    assert.deepEqual(after.media, SAMPLE_MEDIA);
  });

  it("pauses on member buffering when enabled and respects setPauseOnBuffering", () => {
    const t0 = 1_700_000_000_000;
    const { room, hostMemberId } = RoomState.create(
      { displayName: "Host", pauseOnMemberBuffering: true },
      t0,
    );
    const bob = room.join("Bob", room.joinToken, t0 + 10);
    room.markConnected(hostMemberId, true, t0 + 20);
    room.markConnected(bob.memberId, true, t0 + 20);

    room.applyControl(hostMemberId, { action: "play", positionSeconds: 30 }, t0 + 1000);
    const epochBefore = room.buildSnapshot(hostMemberId, t0 + 1000).epoch;

    // Bob starts buffering at t0 + 3000 -> room freezes at 32s and enters "buffering".
    const u1 = room.applyStateUpdate(
      bob.memberId,
      { positionSeconds: 31.8, playbackState: "buffering", isBuffering: true },
      t0 + 3000,
    );
    assert.equal(u1.broadcast, true);
    const s1 = room.buildSnapshot(hostMemberId, t0 + 4000);
    assert.equal(s1.playbackState, "buffering");
    assert.equal(s1.positionSeconds, 32);
    assert.equal(s1.epoch, epochBefore + 1);

    // Bob finishes buffering at t0 + 5000 -> room resumes "playing" from 32s.
    const u2 = room.applyStateUpdate(
      bob.memberId,
      { positionSeconds: 32, playbackState: "playing", isBuffering: false },
      t0 + 5000,
    );
    assert.equal(u2.broadcast, true);
    const s2 = room.buildSnapshot(hostMemberId, t0 + 5000);
    assert.equal(s2.playbackState, "playing");
    assert.equal(s2.positionSeconds, 32);
    assert.equal(s2.epoch, epochBefore + 2);

    // Bob buffers again, then host disables pauseOnMemberBuffering -> room resumes immediately.
    room.applyStateUpdate(bob.memberId, { isBuffering: true }, t0 + 6000);
    assert.equal(room.buildSnapshot(hostMemberId, t0 + 6000).playbackState, "buffering");

    room.applyControl(
      hostMemberId,
      { action: "setPauseOnBuffering", pauseOnMemberBuffering: false },
      t0 + 7000,
    );
    const s3 = room.buildSnapshot(hostMemberId, t0 + 7000);
    assert.equal(s3.pauseOnMemberBuffering, false);
    assert.equal(s3.playbackState, "playing");
  });
});

describe("RoomState chat sanitization, length, rate-limit, and ring buffer", () => {
  it("sanitizes control characters, clamps length, and uses Swift field names", () => {
    const t0 = 1_700_000_000_000;
    const { room, hostMemberId } = RoomState.create({ displayName: "Alice" }, t0);

    // Control characters stripped, newlines collapsed to single space.
    const msg = room.addChatMessage(hostMemberId, "  Hello\u0000\u0007\nworld\t!  ", t0 + 10);
    assert.equal(msg.senderId, hostMemberId);
    assert.equal(msg.senderName, "Alice");
    assert.equal(msg.text, "Hello world !");
    assert.equal(msg.timestampMs, t0 + 10);

    // Empty / control-only rejected.
    assert.throws(
      () => room.addChatMessage(hostMemberId, " \u0000\n\t ", t0 + 20),
      (err: unknown) => err instanceof RelayError && err.code === ERROR_CODES.invalidRequest,
    );

    // Clamped to MAX_CHAT_MESSAGE_LENGTH (500).
    const longText = "a".repeat(MAX_CHAT_MESSAGE_LENGTH + 150);
    const clamped = room.addChatMessage(hostMemberId, longText, t0 + 30);
    assert.equal(clamped.text.length, MAX_CHAT_MESSAGE_LENGTH);
  });

  it("enforces per-member rate limit and keeps a 50-message ring buffer", () => {
    const t0 = 1_700_000_000_000;
    const { room, hostMemberId } = RoomState.create({ displayName: "Alice" }, t0);

    // Send MAX_CHAT_MESSAGES_PER_WINDOW messages within the window.
    for (let i = 0; i < MAX_CHAT_MESSAGES_PER_WINDOW; i++) {
      room.addChatMessage(hostMemberId, `burst ${i}`, t0 + i * 100);
    }

    // Next message inside the same 5s window is rate-limited.
    assert.throws(
      () => room.addChatMessage(hostMemberId, "too fast", t0 + 1000),
      (err: unknown) => err instanceof RelayError && err.code === ERROR_CODES.rateLimited,
    );

    // After the rate-limit window expires, sending succeeds again.
    let now = t0 + CHAT_RATE_LIMIT_WINDOW_MS + 1000;
    const totalToSend = MAX_RECENT_CHAT_MESSAGES + 15;
    for (let i = 0; i < totalToSend; i++) {
      room.addChatMessage(hostMemberId, `msg-${i}`, now);
      // Advance beyond rate limit window every batch.
      now += CHAT_RATE_LIMIT_WINDOW_MS;
    }

    const recent = room.buildSnapshot(hostMemberId, now).recentChat;
    assert.equal(recent.length, MAX_RECENT_CHAT_MESSAGES);
    assert.equal(recent[0]?.text, `msg-${totalToSend - MAX_RECENT_CHAT_MESSAGES}`);
    assert.equal(recent[recent.length - 1]?.text, `msg-${totalToSend - 1}`);
  });
});

describe("RoomState v2: media sanitization, baseEpoch guard, host failover, resumeAnyway, mediaKey", () => {
  it("strips localFilename, keeps tvdbId, and sanitizes serverFingerprint on create and setMedia", () => {
    const t0 = 1_700_000_000_000;
    const dirtyMedia: WatchPartyMediaDescriptor = {
      ...SAMPLE_MEDIA,
      localFilename: "/Users/alice/secret/path.mkv",
      tvdbId: "tvdb-99",
      serverFingerprint: "https://media.example.com\u0000\n",
    } as WatchPartyMediaDescriptor;

    const { room, hostMemberId } = RoomState.create({ displayName: "Host", media: dirtyMedia }, t0);
    const snap0 = room.buildSnapshot(hostMemberId, t0);
    assert.equal((snap0.media as any)?.localFilename, undefined);
    assert.equal(snap0.media?.tvdbId, "tvdb-99");
    assert.equal(snap0.media?.serverFingerprint, "https://media.example.com");

    const res = room.applyControl(
      hostMemberId,
      { action: "setMedia", media: dirtyMedia },
      t0 + 1000,
    );
    assert.equal(res.applied, true);
    const snap1 = room.buildSnapshot(hostMemberId, t0 + 1000);
    assert.equal((snap1.media as any)?.localFilename, undefined);
    assert.equal(snap1.media?.tvdbId, "tvdb-99");
  });

  it("rejects stale baseEpoch on applyStateUpdate and on setMedia/setControlMode/setLocked", () => {
    const t0 = 1_700_000_000_000;
    const { room, hostMemberId } = RoomState.create({ displayName: "Host" }, t0);
    room.applyControl(hostMemberId, { action: "play", positionSeconds: 1 }, t0 + 10); // epoch -> 1
    room.applyControl(hostMemberId, { action: "pause" }, t0 + 20); // epoch -> 2
    const currentEpoch = room.buildSnapshot(hostMemberId, t0 + 20).epoch;
    assert.equal(currentEpoch, 2);

    const staleUpdate = room.applyStateUpdate(
      hostMemberId,
      { positionSeconds: 5, baseEpoch: currentEpoch - 1 },
      t0 + 30,
    );
    assert.equal(staleUpdate.ok, false);
    assert.equal(staleUpdate.code, ERROR_CODES.staleEpoch);
    assert.equal(staleUpdate.currentEpoch, currentEpoch);
    assert.equal(staleUpdate.applied, false);

    const staleLock = room.applyControl(
      hostMemberId,
      { action: "setLocked", isLocked: true },
      t0 + 40,
      currentEpoch - 1,
    );
    assert.equal(staleLock.ok, false);
    assert.equal(staleLock.code, ERROR_CODES.staleEpoch);
    assert.equal(staleLock.currentEpoch, currentEpoch);

    const staleMode = room.applyControl(
      hostMemberId,
      { action: "setControlMode", controlMode: "hostOnly" },
      t0 + 50,
      currentEpoch - 1,
    );
    assert.equal(staleMode.ok, false);

    const staleMedia = room.applyControl(
      hostMemberId,
      { action: "setMedia", media: SAMPLE_MEDIA },
      t0 + 60,
      currentEpoch - 1,
    );
    assert.equal(staleMedia.ok, false);

    // Fresh baseEpoch succeeds.
    const fresh = room.applyControl(
      hostMemberId,
      { action: "setLocked", isLocked: true },
      t0 + 70,
      currentEpoch,
    );
    assert.equal(fresh.applied, true);
    assert.equal(fresh.ok, undefined);
  });

  it("auto-fails-over to a new host after the grace period when the host disconnects", () => {
    const t0 = 1_700_000_000_000;
    const { room, hostMemberId } = RoomState.create({ displayName: "Host" }, t0);
    const bob = room.join("Bob", room.joinToken, t0 + 10);
    room.markConnected(hostMemberId, true, t0 + 10);
    room.markConnected(bob.memberId, true, t0 + 10);

    room.markConnected(hostMemberId, false, t0 + 20);
    assert.equal(room.getNextDeadlineMs(), t0 + 20 + HOST_FAILOVER_GRACE_MS);

    // Not yet past the grace period: no failover.
    const tooEarly = room.checkHostFailover(t0 + 20 + HOST_FAILOVER_GRACE_MS - 1);
    assert.equal(tooEarly.changed, false);
    assert.equal(room.hostMemberId, hostMemberId);

    const result = room.checkHostFailover(t0 + 20 + HOST_FAILOVER_GRACE_MS);
    assert.equal(result.changed, true);
    assert.equal(result.previousHostId, hostMemberId);
    assert.equal(result.newHostId, bob.memberId);
    assert.equal(room.hostMemberId, bob.memberId);
    assert.equal(room.findMember(bob.memberId)?.role, "host");
    assert.equal(room.getNextDeadlineMs(), null);

    // Reconnecting the old host clears any pending deadline and does not revert role.
    room.markConnected(hostMemberId, true, t0 + 30);
    assert.equal(room.hostMemberId, bob.memberId);
  });

  it("graceful host leave() bumps epoch to match auto-failover's structural-change signal", () => {
    const t0 = 1_700_000_000_000;
    const { room, hostMemberId } = RoomState.create({ displayName: "Host" }, t0);
    const bob = room.join("Bob", room.joinToken, t0 + 10);
    const epochBeforeLeave = room.buildSnapshot(bob.memberId, t0 + 10).epoch;

    room.leave(hostMemberId, t0 + 20);

    assert.equal(room.hostMemberId, bob.memberId);
    assert.equal(room.findMember(bob.memberId)?.role, "host");
    assert.equal(room.buildSnapshot(bob.memberId, t0 + 20).epoch, epochBeforeLeave + 1);
  });

  it("leave() of the last member ends the room", () => {
    const t0 = 1_700_000_000_000;
    const { room, hostMemberId } = RoomState.create({ displayName: "Host" }, t0);

    room.leave(hostMemberId, t0 + 10);

    assert.equal(room.isEnded, true);
    assert.equal(room.findMember(hostMemberId), undefined);
  });

  it("checkHostFailover() returns changed=true when solo disconnected host ends the room", () => {
    const t0 = 1_700_000_000_000;
    const { room, hostMemberId } = RoomState.create({ displayName: "Host" }, t0);
    room.markConnected(hostMemberId, true, t0 + 10);
    room.markConnected(hostMemberId, false, t0 + 20);

    const tooEarly = room.checkHostFailover(t0 + 20 + HOST_FAILOVER_GRACE_MS - 1);
    assert.equal(tooEarly.changed, false);
    assert.equal(room.isEnded, false);

    const ended = room.checkHostFailover(t0 + 20 + HOST_FAILOVER_GRACE_MS);
    assert.equal(ended.changed, true);
    assert.equal(ended.previousHostId, hostMemberId);
    assert.equal(room.isEnded, true);
    assert.equal(room.getNextDeadlineMs(), null);

    // Subsequent calls remain idempotent.
    const repeat = room.checkHostFailover(t0 + 20 + HOST_FAILOVER_GRACE_MS + 1000);
    assert.equal(repeat.changed, false);
  });

  it("resumeAnyway overrides pauseOnMemberBuffering for BUFFERING_OVERRIDE_DURATION_MS", () => {
    const t0 = 1_700_000_000_000;
    const { room, hostMemberId } = RoomState.create(
      { displayName: "Host", pauseOnMemberBuffering: true },
      t0,
    );
    const bob = room.join("Bob", room.joinToken, t0 + 10);
    room.markConnected(hostMemberId, true, t0 + 10);
    room.markConnected(bob.memberId, true, t0 + 10);
    room.applyControl(hostMemberId, { action: "play", positionSeconds: 0 }, t0 + 1000);

    room.applyStateUpdate(bob.memberId, { isBuffering: true }, t0 + 2000);
    assert.equal(room.buildSnapshot(hostMemberId, t0 + 2000).playbackState, "buffering");

    const res = room.resumeAnyway(hostMemberId, t0 + 2500);
    assert.equal(res.applied, true);
    assert.equal(room.buildSnapshot(hostMemberId, t0 + 2500).playbackState, "playing");
    assert.equal(room.getNextDeadlineMs(), t0 + 2500 + BUFFERING_OVERRIDE_DURATION_MS);

    // Bob buffers again during the override window: room does NOT re-pause.
    room.applyStateUpdate(bob.memberId, { isBuffering: true }, t0 + 2600);
    assert.equal(room.buildSnapshot(hostMemberId, t0 + 2600).playbackState, "playing");

    // After the override window expires, buffering pauses again.
    room.applyStateUpdate(bob.memberId, { isBuffering: true }, t0 + 2500 + BUFFERING_OVERRIDE_DURATION_MS + 10);
    assert.equal(
      room.buildSnapshot(hostMemberId, t0 + 2500 + BUFFERING_OVERRIDE_DURATION_MS + 10).playbackState,
      "buffering",
    );

    // Non-host cannot resumeAnyway.
    assert.throws(
      () => room.resumeAnyway(bob.memberId, t0 + 3000),
      (err: unknown) => err instanceof RelayError && err.code === ERROR_CODES.notHost,
    );
  });

  it("tracks member mediaKey via updateMemberMediaKey and state:update, reflected in snapshot", () => {
    const t0 = 1_700_000_000_000;
    const { room, hostMemberId } = RoomState.create({ displayName: "Host" }, t0);
    const bob = room.join("Bob", room.joinToken, t0 + 10);

    const ok = room.updateMemberMediaKey(bob.memberId, "key-abc", t0 + 20);
    assert.equal(ok, true);
    let snap = room.buildSnapshot(hostMemberId, t0 + 20);
    assert.equal(snap.members.find((m) => m.id === bob.memberId)?.mediaKey, "key-abc");

    room.applyStateUpdate(bob.memberId, { mediaKey: "key-xyz" }, t0 + 30);
    snap = room.buildSnapshot(hostMemberId, t0 + 30);
    assert.equal(snap.members.find((m) => m.id === bob.memberId)?.mediaKey, "key-xyz");

    room.applyStateUpdate(bob.memberId, { mediaKey: null }, t0 + 40);
    snap = room.buildSnapshot(hostMemberId, t0 + 40);
    assert.equal(snap.members.find((m) => m.id === bob.memberId)?.mediaKey, null);

    assert.equal(room.updateMemberMediaKey("nonexistent", "x", t0 + 50), false);
  });

  it("applyStateUpdate reports structuralChange=false for pure heartbeats", () => {
    const t0 = 1_700_000_000_000;
    const { room, hostMemberId } = RoomState.create({ displayName: "Host" }, t0);
    room.markConnected(hostMemberId, true, t0 + 10);

    const heartbeat = room.applyStateUpdate(
      hostMemberId,
      { positionSeconds: 0, clientTimeMs: t0 + 100 },
      t0 + 100,
    );
    assert.equal(heartbeat.structuralChange, false);
    assert.equal(heartbeat.broadcast, false);

    const bufferingStart = room.applyStateUpdate(hostMemberId, { isBuffering: true }, t0 + 200);
    assert.equal(bufferingStart.structuralChange, true);
  });

  it("prepareBroadcastSnapshot matches canonical state:snapshot wire format for all members", () => {
    const t0 = 1_700_000_000_000;
    const { room, hostMemberId } = RoomState.create(
      { displayName: "Host", media: SAMPLE_MEDIA },
      t0,
      "BRD234",
    );
    const bob = room.join("Bob", room.joinToken, t0 + 10);
    const carol = room.join("Carol", room.joinToken, t0 + 20);
    room.addChatMessage(hostMemberId, "hello", t0 + 30);

    for (const explicitSeek of [false, true]) {
      const prepared = room.prepareBroadcastSnapshot(t0 + 40, explicitSeek);
      assert.equal(prepared.memberIds.size, 3);
      assert.equal(prepared.memberIds.has("unknown"), false);

      for (const memberId of [hostMemberId, bob.memberId, carol.memberId]) {
        assert.equal(prepared.memberIds.has(memberId), true);
        const parsed = JSON.parse(prepared.serializeFor(memberId));
        const expected = explicitSeek
          ? {
              type: "state:snapshot",
              snapshot: room.buildSnapshot(memberId, t0 + 40),
              relayElapsedMs: 0,
              explicitSeek: true,
            }
          : {
              type: "state:snapshot",
              snapshot: room.buildSnapshot(memberId, t0 + 40),
              relayElapsedMs: 0,
            };
        assert.deepEqual(parsed, expected);
      }
    }
  });
});
