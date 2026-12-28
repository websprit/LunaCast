import assert from "node:assert/strict";
import test from "node:test";
import { AutoTransportHealth, createAutoHandoff, prepareWebSocket } from "../web/meeting_transport.js";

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

function handoff({authorize, connect, probe} = {}) {
  let now = 0, cameras = "camera", active = true;
  const stats = {decodedVideoFrames: 0, rxVideoFrames: 0, decodedAudioFrames: 0, e2eeAuthFailures: 0};
  const events = [], adopted = [], sessions = [];
  const monitor = createAutoHandoff({
    now: () => now, current: () => active, cameras: () => cameras, stats, probe, wsUrl: "wss://example.test/ws",
    authorize: async signal => {
      events.push(["ticket", now]);
      return authorize ? authorize(signal) : {token: "fresh"};
    },
    create(token, draining) {
      assert.equal(token, "fresh");
      const session = {
        draining, closed: false,
        async connect() {
          events.push(["connect", now]);
          if (connect) await connect();
          return {transport: "ws"};
        },
        close() { this.closed = true; },
      };
      sessions.push(session);
      return session;
    },
    status: () => {},
    adopt(ready) { events.push(["adopt", now]); adopted.push(ready); },
  });
  function tick(ms, video = 0, rx = 4, audio = 25) {
    now = ms;
    stats.decodedVideoFrames += video;
    stats.rxVideoFrames += rx;
    stats.decodedAudioFrames += audio;
    return monitor.tick(false);
  }
  tick(0); tick(500, 10); tick(1000, 10);
  tick(1500); tick(2000); tick(2500);
  return {monitor, events, sessions, adopted, tick, stats,
    replace() { cameras = "other"; }, leave() { active = false; monitor.stop(); }};
}

test("complete silence needs a previously live camera and an unanswered catalog probe", async () => {
  let probes = 0;
  const h = handoff({probe: () => { probes++; return () => true; }});
  for (let t = 3000; t < 4500; t += 500) h.tick(t, 0, 0, 0);
  assert.equal(probes, 0);
  for (let t = 4500; t <= 6500; t += 500) await h.tick(t, 0, 0, 0);
  assert.equal(probes, 1);
  assert.deepEqual(h.events, [["ticket", 6500], ["connect", 6500]]);
  for (let t = 7000; t < 8500; t += 500) h.tick(t, 0, 0, 0);
  assert.equal(h.adopted.length, 0);
  h.tick(8500, 0, 0, 0);
  assert.equal(h.adopted[0].session, h.sessions[0]);
  assert.equal(probes, 1);
});

test("an answered or unavailable probe leaves an idle meeting alone", async () => {
  for (const result of [null, () => false]) {
    let probes = 0;
    const h = handoff({probe: () => { probes++; return result; }});
    for (let t = 3000; t <= 20000; t += 500) await h.tick(t, 0, 0, 0);
    assert.equal(probes, 1);
    assert.deepEqual(h.events, []);
  }
  const monitor = new AutoTransportHealth();
  const stats = {decodedVideoFrames: 0, rxVideoFrames: 0, decodedAudioFrames: 0, e2eeAuthFailures: 0};
  for (let t = 0; t <= 10000; t += 500) {
    assert.equal(monitor.observe(t, "cam", stats, false, () => assert.fail("idle from join")), "ok");
  }
});

test("an answer, resumed media or changed camera retires a speculative outage handoff", async () => {
  for (const event of ["response", "media", "camera", "auth", "hide"]) {
    let missing = true;
    const h = handoff({probe: () => () => missing});
    for (let t = 3000; t <= 8000; t += 500) await h.tick(t, 0, 0, 0);
    assert.equal(h.sessions.length, 1);
    if (event === "response") missing = false;
    if (event === "camera") h.replace();
    if (event === "auth") h.stats.e2eeAuthFailures++;
    if (event === "hide") h.monitor.reset();
    h.tick(8500, event === "media" ? 3 : 0, 0, 0);
    assert.equal(h.adopted.length, 0);
    assert.equal(h.sessions[0].closed, true);
  }
});

test("a catalog response during asynchronous setup prevents late adoption", async () => {
  const gate = Promise.withResolvers();
  let missing = true;
  const h = handoff({probe: () => () => missing, connect: () => gate.promise});
  for (let t = 3000; t < 6500; t += 500) h.tick(t, 0, 0, 0);
  const warming = h.tick(6500, 0, 0, 0);
  await new Promise(resolve => setImmediate(resolve));
  for (let t = 7000; t <= 8500; t += 500) h.tick(t, 0, 0, 0);
  missing = false;
  gate.resolve();
  await warming;
  assert.equal(h.adopted.length, 0);
  assert.equal(h.sessions[0].closed, true);
});

test("Auto prepares an authorized backup during a freeze but waits for the switch threshold", async () => {
  const h = handoff();
  await h.tick(3000);
  assert.deepEqual(h.events, [["ticket", 3000], ["connect", 3000]]);
  for (let t = 3500; t < 5000; t += 500) h.tick(t);
  assert.equal(h.adopted.length, 0);
  h.tick(5000);
  assert.deepEqual(h.events.at(-1), ["adopt", 5000]);
  assert.equal(h.adopted[0].requestedAt, 3000);
  assert.equal(h.adopted[0].session, h.sessions[0]);
  h.monitor.stop();
  assert.equal(h.sessions[0].closed, false);
});

test("Auto discards a speculative session on recovery, camera changes, GOAWAY and leave", async () => {
  for (const cancel of [
    h => h.tick(3500, 15), h => { h.replace(); h.tick(3500); },
    h => { h.stats.e2eeAuthFailures++; h.tick(3500); }, h => h.sessions[0].draining(),
    h => h.monitor.reset(), h => h.leave(),
  ]) {
    const h = handoff();
    await h.tick(3000);
    cancel(h);
    assert.equal(h.sessions[0].closed, true);
    assert.equal(h.adopted.length, 0);
  }
});

test("a transport failure reuses in-flight authorization and setup exactly once", async () => {
  let finish;
  const h = handoff({connect: () => new Promise(resolve => { finish = resolve; })});
  const pending = h.tick(3000);
  await new Promise(resolve => setImmediate(resolve));
  h.monitor.lost();
  finish();
  await pending;
  assert.deepEqual(h.events.map(e => e[0]), ["ticket", "connect", "adopt"]);
  assert.equal(h.adopted[0].session, h.sessions[0]);
});

test("a cancelled authorization cannot create a socket or replace a newer attempt", async () => {
  let release, cancelled;
  const h = handoff({authorize: signal => {
    cancelled = signal;
    return new Promise(resolve => { release = resolve; });
  }});
  const pending = h.tick(3000);
  h.monitor.reset();
  assert.equal(cancelled.aborted, true);
  release({token: "fresh"});
  await pending;
  assert.equal(h.sessions.length, 0);
  assert.equal(h.adopted.length, 0);
});

test("a rejected warm-up never opens WSS and does not hammer the issuer", async () => {
  const h = handoff({authorize: async () => { throw new Error("revoked"); }});
  await h.tick(3000);
  for (let t = 3500; t < 12000; t += 500) h.tick(t);
  assert.deepEqual(h.events, [["ticket", 3000]]);
});

test("a single empty tick keeps the prepared connection, sustained silence releases it", async () => {
  const h = handoff();
  await h.tick(3000);
  h.tick(3500, 0, 0, 0);
  assert.equal(h.sessions[0].closed, false);
  h.tick(4000); h.tick(4500); await h.tick(5000);
  assert.equal(h.adopted[0].session, h.sessions[0]);
  assert.equal(h.sessions.length, 1);

  const silent = handoff();
  await silent.tick(3000);
  for (let t = 3500; t <= 6500; t += 500) silent.tick(t, 0, 0, 0);
  assert.equal(silent.sessions[0].closed, true);
  assert.equal(silent.adopted.length, 0);
});

test("a recovery while WSS is still connecting cancels even a confirmed handoff", async () => {
  let release;
  const h = handoff({connect: () => new Promise(resolve => { release = resolve; })});
  const pending = h.tick(3000);
  await new Promise(resolve => setImmediate(resolve));
  for (let t = 3500; t <= 5000; t += 500) h.tick(t);
  assert.equal(h.adopted.length, 0);
  h.tick(5500, 16);
  assert.equal(h.sessions[0].closed, true);
  release();
  await pending;
  assert.equal(h.adopted.length, 0);
});

test("an immediate loss without a warm connection invokes the regular reconnect once", () => {
  const h = handoff();
  h.monitor.lost();
  h.monitor.lost();
  assert.deepEqual(h.adopted, [undefined]);
});

test("a dead WebTransport cannot strand the UI or retry a revoked ticket", async () => {
  for (const action of ["hide", "denied", "leave"]) {
    let reject, ended = 0;
    const h = handoff({authorize: () => new Promise((_, fail) => { reject = fail; })});
    const pending = h.tick(3000);
    h.monitor.lost(() => ended++);
    if (action === "hide") h.monitor.reset();
    if (action === "leave") h.leave();
    reject(new Error("revoked"));
    await pending;
    assert.equal(ended, action === "leave" ? 0 : 1);
    assert.equal(h.adopted.length, 0);
    assert.equal(h.sessions.length, 0);
  }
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
