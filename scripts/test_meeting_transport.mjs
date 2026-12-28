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

test("Auto uses decoded video over consecutive windows, not RTT or a brief outage", () => {
  const tick = call();
  assert.equal(tick(0), "ok");
  assert.equal(tick(3), "poor");
  assert.equal(tick(6, {rx: 70}), "poor");
  assert.equal(tick(51), "ok");
  assert.equal(tick(0, {rx: 30}), "poor");
  assert.equal(tick(0, {rx: 42}), "poor");
  assert.equal(tick(0, {rx: 52}), "switch");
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

test("allow extra time for a missing video track while audio still advances", () => {
  const tick = call();
  tick(0);
  for (let i = 0; i < 4; i++) assert.equal(tick(0), "poor");
  assert.equal(tick(0), "switch");
  const blocked = call();
  blocked(45);
  for (let i = 1; i <= 3; i++) {
    assert.equal(blocked(0, {audio: 0, blocked: true}), i === 3 ? "switch" : "poor");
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
