import assert from "node:assert/strict";
import test from "node:test";
import { AutoTransportHealth, prepareWebSocket } from "../web/meeting_transport.js";

function call() {
  const monitor = new AutoTransportHealth();
  let now = 0;
  const stats = {rxVideoFrames: 0, decodedVideoFrames: 0, decodedAudioFrames: 0, e2eeAuthFailures: 0};
  return (video, {rx = video, audio = 145, ms = 3000, track = "camera", errors = 0,
    blocked = false} = {}) => {
    now += ms;
    stats.rxVideoFrames += rx;
    stats.decodedVideoFrames += video;
    stats.decodedAudioFrames += audio;
    stats.e2eeAuthFailures += errors;
    return monitor.observe(now, track, stats, blocked);
  };
}

test("Auto detects a frozen camera within six seconds of the last decoded frame", () => {
  const tick = call();
  // One-second deltas on the receiving side of an encrypted cross-SFU call.
  const video = [17, 3, 0, 13, 6, 10, 5, 0, 0, 0, 0, 0, 0];
  const audio = [30, 13, 0, 18, 12, 20, 13, 36, 39, 49, 33, 45, 7];
  const samples = video.map((v, i) => tick(v, {ms: 1000, audio: audio[i]}));
  assert.equal(samples.slice(0, 10).includes("switch"), false);
  assert.ok(samples.includes("switch"), samples.join(","));
});

test("Auto measures sustained low FPS in wall time and ignores a brief outage", () => {
  const tick = call();
  assert.equal(tick(0), "ok");
  assert.equal(tick(3), "poor");
  assert.equal(tick(6, {rx: 70}), "switch");
  const short = call();
  short(0);
  assert.equal(short(0, {rx: 30}), "poor");
  assert.equal(short(51), "ok");
  assert.equal(short(0, {rx: 42}), "poor");
  assert.equal(short(0, {rx: 52}), "switch");
});

test("a short UDP outage and the following keyframe do not cause a switch", () => {
  const tick = call();
  const samples = [0, 20, 20, 0, 0, 1, 16, 24, 24];
  for (const video of samples) {
    assert.notEqual(tick(video, {ms: 1000}), "switch");
  }
  assert.equal(tick(51), "ok");
});

test("one skipped audio sample does not restart a freeze, prolonged silence stays idle", () => {
  const tick = call();
  const sample = (video, audio) => tick(video, {audio, ms: 1000});
  sample(0, 0);
  sample(24, 50);
  for (const audio of [12, 34, 0, 50]) assert.notEqual(sample(0, audio), "switch");
  assert.equal(sample(0, 46), "switch");
  const quiet = call();
  quiet(0);
  quiet(20);
  for (let i = 0; i < 12; i++) assert.notEqual(quiet(0, {ms: 1000, audio: 0}), "switch");
  assert.notEqual(quiet(0, {ms: 1000}), "switch");
});

test("a decoder freeze or write backlog can switch in four seconds even without sound", () => {
  for (const blocked of [false, true]) {
    const tick = call();
    tick(0);
    tick(24, {ms: 1000});
    for (let i = 1; i <= 4; i++) {
      const state = tick(0, {ms: 1000, audio: 0, blocked, rx: blocked ? 0 : 25});
      assert.equal(state, i === 4 ? "switch" : i >= 2 ? "poor" : "ok");
    }
  }
});

test("very low FPS cannot evade fallback with a single picture every few seconds", () => {
  const tick = call();
  tick(0);
  tick(18, {ms: 1000});
  for (let i = 1; i <= 6; i++) {
    const state = tick(i % 3 === 0 ? 1 : 0, {ms: 1000});
    assert.equal(state === "switch", i === 6);
  }
});

test("recovery at the end of a slow window prevents a late switch", () => {
  const tick = call();
  tick(0);
  for (let i = 0; i < 5; i++) assert.notEqual(tick(1, {ms: 1000}), "switch");
  assert.equal(tick(10, {ms: 1000}), "ok");
  assert.equal(tick(12, {ms: 1000}), "ok");
});

test("no accepted camera, inactivity, auth failures and a background gap cannot trip Auto", () => {
  const tick = call();
  for (let i = 0; i < 8; i++) assert.equal(tick(0, {track: null}), "ok");
  for (let i = 0; i < 8; i++) assert.equal(tick(0, {audio: 0}), "ok");
  for (let i = 0; i < 8; i++) assert.equal(tick(0, {rx: 25, errors: 2}), "ok");
  assert.equal(tick(1), "poor");
  assert.equal(tick(1, {ms: 16000}), "ok");
  assert.equal(tick(1), "poor");
  assert.equal(tick(1, {track: "different"}), "ok");
  assert.equal(tick(1, {track: "different"}), "poor");
  assert.equal(tick(1, {track: null}), "ok");
  assert.equal(tick(1, {track: "different"}), "ok");
});

test("allow eight seconds for the first picture when only audio arrives", () => {
  const tick = call();
  tick(0);
  for (let i = 1; i < 8; i++) assert.notEqual(tick(0, {ms: 1000}), "switch");
  assert.equal(tick(0, {ms: 1000}), "switch");
});

test("the first IDR after a slow join starts a fresh frame-rate window", () => {
  const tick = call();
  tick(0);
  for (let i = 1; i <= 6; i++) assert.notEqual(tick(0, {ms: 1000}), "switch");
  assert.notEqual(tick(1, {ms: 1000}), "switch");
  assert.equal(tick(16, {ms: 1000}), "ok");
});

test("idle foreground calls never show a video warning", () => {
  const tick = call();
  for (let i = 0; i < 10; i++) assert.equal(tick(0, {ms: 1000, audio: 0}), "ok");
});

test("slightly early timer callbacks cannot add an entire window to a freeze", () => {
  const tick = call();
  tick(0);
  tick(45);
  for (let i = 1; i <= 6; i++) {
    assert.equal(tick(0, {ms: 999}) === "switch", i === 6);
  }
});

test("replacement or muted subscriptions discard prior stall evidence", () => {
  for (const change of [{track: null}, {track: "new"}, {errors: 1}, {ms: 9000}]) {
    const tick = call();
    tick(0);
    tick(20, {ms: 1000});
    for (let i = 1; i <= 4; i++) assert.notEqual(tick(0, {ms: 1000}), "switch");
    assert.equal(tick(0, {ms: 1000, ...change}), "ok");
    assert.notEqual(tick(0, {ms: 1000}), "switch");
  }
});

test("quality uses wall time and restarts cleanly on counter reset", () => {
  const monitor = new AutoTransportHealth();
  const stats = {decodedAudioFrames: 0, decodedVideoFrames: 0, rxVideoFrames: 0, e2eeAuthFailures: 0};
  for (let i = 0; i < 12; i++) {
    stats.decodedVideoFrames = stats.rxVideoFrames = i * 2;
    assert.equal(monitor.observe(i * 500, "camera", stats), "ok");
  }
  stats.decodedVideoFrames = stats.rxVideoFrames = 0;
  assert.equal(monitor.observe(6010, "camera", stats), "ok");
});

test("avoid switching a recovered call even when authorization takes several seconds", () => {
  const monitor = new AutoTransportHealth();
  const stats = {decodedAudioFrames: 50, decodedVideoFrames: 30, rxVideoFrames: 40, e2eeAuthFailures: 0};
  monitor.observe(0, "cam", stats);
  stats.decodedVideoFrames = 33;
  assert.equal(monitor.recoveredDuringSetup(100, stats), false);
  stats.decodedVideoFrames = 39;
  assert.equal(monitor.recoveredDuringSetup(500, stats), true);
  assert.equal(monitor.recoveredDuringSetup(4000, stats), false);
  stats.decodedVideoFrames = 42;
  assert.equal(monitor.recoveredDuringSetup(4000, stats), true);
});

test("leave and failed reauthorization never open a new transport", async () => {
  const args = {
    current: () => false,
    authorize: async () => { throw new Error("revoked"); },
    create: () => assert.fail("must not open"),
  };
  assert.equal(await prepareWebSocket(args), undefined);
  await assert.rejects(prepareWebSocket({...args, current: () => true}), /revoked/);
});

test("prepare a backup only for a current ticket, and close it on cancellation or failure", async () => {
  for (const stop of ["ticket", "connect", "failure", "none"]) {
    let current = true;
    const calls = [];
    const session = {
      async connect(args) {
        calls.push("connect");
        assert.deepEqual(args, {mode: "ws", wsUrl: "wss://example.test/meeting/ws"});
        if (stop === "connect") current = false;
        if (stop === "failure") throw new Error("unavailable");
        return {transport: "ws"};
      },
      close() { calls.push("close"); },
    };
    const result = prepareWebSocket({
      current: () => current,
      authorize: async () => {
        calls.push("authorize");
        if (stop === "ticket") current = false;
        return {token: "new"};
      },
      create: token => { assert.equal(token, "new"); return session; },
      wsUrl: "wss://example.test/meeting/ws",
    });
    if (stop === "failure") await assert.rejects(result, /unavailable/);
    else assert.equal((await result)?.session, stop === "none" ? session : undefined);
    assert.deepEqual(calls, stop === "ticket" ? ["authorize"] : stop === "none" ?
      ["authorize", "connect"] : ["authorize", "connect", "close"]);
  }
});
