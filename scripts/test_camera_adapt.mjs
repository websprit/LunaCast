import assert from "node:assert/strict";
import { setImmediate as nextTurn } from "node:timers/promises";
import test from "node:test";
import { CameraResolution, CameraSendBudget, CameraWrites } from "../web/camera_send.js";
import { LunaCastSession } from "../web/lunacast_client.js";

const floor = 1 / 8;
const normal = 8 / 32;
const critical = 17 / 32;

function samples(size, from, through, rate, occupancy = normal, boundary = true) {
  for (let at = from; at <= through; at += 50) size.sample(rate, occupancy, at, boundary);
}

test("single-camera fixed sizes and default stay fixed throughout congestion", () => {
  for (const [mode, w, h] of [[undefined,1280,720], ["720p",1280,720], ["540p",960,540], ["360p",640,360]]) {
    const size = new CameraResolution(mode);
    assert.equal(size.initialScale, 1);
    samples(size, 0, 10000, floor, critical);
    assert.deepEqual([size.width, size.height], [w, h]);
  }
  assert.throws(() => new CameraResolution("unknown"), RangeError);
});

test("adaptive-ramp starts at 360p and recovers via the existing rate and keyframe gates", () => {
  const size = new CameraResolution("adaptive-ramp");
  const budget = new CameraSendBudget(size.initialScale);
  assert.deepEqual([size.width, size.height, budget.scale], [640, 360, floor]);
  const changes = [];
  for (let now = 0; now <= 25000; now += 50) {
    const scale = budget.sample(normal, now);
    if (now === 2450) assert.equal(scale, floor);
    if (now === 2500) assert.equal(scale, floor * 1.25);
    const before = size.height;
    // Suppress the first eligible keyframe at 15 s to check the boundary.
    size.sample(scale, normal, now, now % 500 === 0 && now !== 15000);
    if (before !== size.height) changes.push([now, size.height]);
  }
  assert.deepEqual(changes, [[15500, 540], [22500, 720]]);
  assert.equal(budget.scale, 1);
});

test("adaptive-ramp holds 360p until writes drain and leaves the original adaptive start intact", () => {
  const size = new CameraResolution("adaptive-ramp");
  const budget = new CameraSendBudget(size.initialScale);
  const busy = 12 / 32;
  for (let now = 0; now <= 30000; now += 50) {
    size.sample(budget.sample(busy, now), busy, now, true);
    assert.equal(size.height, 360);
  }
  assert.equal(budget.scale, floor);
  const original = new CameraResolution("adaptive");
  assert.deepEqual([original.width, original.height, original.initialScale], [1280, 720, 1]);
});

test("a rate cut changes size only at a keyframe boundary after sustained pressure", () => {
  const size = new CameraResolution("adaptive");
  samples(size, 0, 1450, floor);
  assert.equal(size.height, 720);
  samples(size, 1500, 3000, floor, normal, false);
  assert.equal(size.height, 720);
  size.sample(floor, normal, 3050, true);
  assert.deepEqual([size.width, size.height], [960, 540]);
  samples(size, 3100, 6000, 1 / 3);
  assert.equal(size.height, 540);
  samples(size, 6050, 7550, floor);
  assert.equal(size.height, 360);
  samples(size, 7600, 11000, floor);
  assert.equal(size.height, 360);
  samples(size, 11050, 12550, floor, critical);
  assert.deepEqual([size.width, size.height], [480, 270]);
});

test("camera suspension and isolated congestion never count toward a size transition", () => {
  const size = new CameraResolution("adaptive");
  samples(size, 0, 1300, floor);
  size.sample(floor, normal, 5000, true);
  samples(size, 5050, 6100, floor);
  samples(size, 6150, 6200, 1);
  samples(size, 6250, 7500, floor);
  assert.equal(size.height, 720);
});

test("recovery uses a higher bitrate threshold and a longer dwell at every step", () => {
  const size = new CameraResolution("adaptive");
  samples(size, 0, 5000, floor, critical);
  assert.equal(size.height, 270);
  samples(size, 5050, 10000, floor);
  assert.equal(size.height, 270);
  size.sample(floor, normal, 10050, true);
  assert.equal(size.height, 360);
  samples(size, 10100, 17000, 0.25);
  assert.equal(size.height, 360);
  samples(size, 17050, 22050, 1 / 3);
  assert.equal(size.height, 540);
  samples(size, 22100, 27050, 1);
  size.sample(1, critical, 27100, true);
  assert.equal(size.height, 540);
  samples(size, 27150, 32150, 1);
  assert.equal(size.height, 720);
});

function layerWith(writes) {
  return {
    bps: 1_500_000, encodedCount: 1, lastKeyframeMs: 0, needsKeyframe: false,
    streamState: {cameraWrites: writes},
  };
}

test("camera pacing uses pending bytes and releases early deltas as the IDR drains", () => {
  const writes = new CameraWrites();
  const layer = layerWith(writes);
  const budget = new CameraSendBudget();
  budget.sample(critical, 0);
  const idr = writes.begin(6800, true, 5);
  idr.written = true;
  for (let i = 1; i <= 3; i++) {
    layer.encodedCount = i;
    const last = (i - 1) * 84;
    assert.equal(budget.captureScale(normal, last + 42, last, false, [layer]), 0);
    assert.equal(budget.captureScale(normal, last + 84, last, false, [layer]), floor);
  }
  layer.encodedCount = 4;
  assert.equal(budget.captureScale(normal, 294, 252, false, [layer]), floor);
  writes.finish(idr, true, 300);
  assert.equal(writes.pendingBytes, 0);
  assert.equal(writes.idr, null);
  const small = writes.begin(2400, true, 306);
  layer.encodedCount = 1;
  layer.lastKeyframeMs = 305;
  small.written = true;
  assert.equal(budget.captureScale(normal, 347, 305, false, [layer]), floor);
});

test("refresh requests bypass experimental spacing but not the hard stop", () => {
  const writes = new CameraWrites();
  const layer = layerWith(writes);
  const budget = new CameraSendBudget();
  writes.begin(6800, true, 1);
  assert.equal(budget.captureScale(normal, 39, 0, false, [layer]), 0);
  assert.equal(budget.captureScale(normal, 40, 0, true, [layer]), 1);
  layer.needsKeyframe = true;
  assert.equal(budget.captureScale(normal, 41, 0, false, [layer]), 1);
  assert.equal(budget.captureScale(1, 42, 0, true, [layer]), 0);
});

test("a previous keyframe completing out of order cannot retire the current one", () => {
  const writes = new CameraWrites();
  const old = writes.begin(4000, true, 5);
  const current = writes.begin(6000, true, 405);
  const layer = layerWith(writes);
  current.written = true;
  layer.lastKeyframeMs = 400;
  assert.equal(writes.shouldSpace(layer, 442, 1), false);
  writes.finish(old, true, 505);
  assert.equal(writes.pendingBytes, 6000);
  assert.equal(writes.bytesPerMs, 8);
  assert.equal(writes.shouldSpace(layer, 526, 1), true);
  layer.lastKeyframeMs = 550;
  assert.equal(writes.shouldSpace(layer, 560, 1), false);
  writes.finish(current, false, 600);
  assert.equal(writes.pendingBytes, 0);
  assert.equal(writes.drainedBytes, 0);
  writes.begin(1000, false, 1100);
  assert.equal(writes.bytesPerMs, 0);
});

function sender(t, open, options) {
  const session = new LunaCastSession(options);
  session.transportKind = "webtransport";
  session.client = {encodeLocFrameHeader: () => new Uint8Array(25), close() {}};
  session.wt = {createUnidirectionalStream: open, close() {}};
  t.after(() => session.close());
  return session;
}

test("camera capture distinguishes high RTT from an open or write backlog", async t => {
  const write = Promise.withResolvers(), close = Promise.withResolvers();
  t.after(() => { write.resolve(); close.resolve(); });
  const session = sender(t, async () => new WritableStream({
    write: () => write.promise, close: () => close.promise,
  }), {liveMedia: true});
  for (let i = 0; i < 24; i++) {
    await session.publishLocFrame({isAudio: true, payload: new Uint8Array(80)});
  }
  await nextTurn();
  assert.equal(session.cameraSendOccupancy(), 24 / 32);
  assert.equal(session.hasMediaWriteBacklog, true);
  write.resolve();
  await nextTurn();
  assert.equal(session.uniClosing, 24);
  assert.equal(session.hasMediaWriteBacklog, false);
  assert.equal(session.mediaSendOccupancy, 24 / 32, "keep repair traffic conservative");
  const budget = new CameraSendBudget();
  const start = performance.now();
  for (let i = 0; i < 9; i++) {
    const now = start + 42 * i;
    assert.equal(budget.captureScale(session.cameraSendOccupancy(now), now,
      i ? now - 42 : null, false, [{}], session.cameraProbeSlots), 1);
  }
  assert.equal(session.cameraSendOccupancy(start + 1000), 24 / 32, "stalled FINs cost full slots");
  close.resolve();
  await session._waitForUniDrain();
  assert.equal(session.cameraSendOccupancy(), 0);
});

test("steady close progress at 440 ms RTT permits camera recovery after a bitrate cut", t => {
  const session = sender(t, null, {liveMedia: true});
  const budget = new CameraSendBudget(floor);
  // 74 media objects/s, 440 ms RTT, occasional retransmissions. One
  // current writer is typical even when the media queue stays empty.
  for (let i = 0; i < 64; i++) {
    session.lastCloseProgress = i * 42;
    session.uniClosing = 32 + i % 9;
    session.uniInFlight = session.uniClosing + 1;
    budget.sample(session.cameraSendOccupancy(i * 42), i * 42);
  }
  assert.ok(budget.scale > floor);
  session.uniClosing = session.uniInFlight = 54;
  assert.ok(session.cameraSendOccupancy(2700) >= critical, "excess FINs still apply pressure");
});

test("mixed FINs and opens restore full pressure immediately on a real backlog", async t => {
  const write = Promise.withResolvers(), close = Promise.withResolvers();
  t.after(() => { write.resolve(); close.resolve(); });
  let hold = false;
  const session = sender(t, async () => new WritableStream({
    write: () => hold ? write.promise : undefined, close: () => close.promise,
  }), {liveMedia: true});
  const send = () => session.publishLocFrame({isAudio: true, payload: new Uint8Array(80)});
  for (let i = 0; i < 20; i++) await send();
  await nextTurn();
  hold = true;
  for (let i = 0; i < 4; i++) await send();
  await nextTurn();
  assert.equal(session.cameraSendOccupancy(), 9 / 32);
  await send();
  await nextTurn();
  assert.equal(session.cameraSendOccupancy(), 25 / 32);
  assert.equal(session.cameraProbeSlots, 0);
  write.resolve();
  await nextTurn();
  assert.equal(session.cameraSendOccupancy(), 6.25 / 32);
  close.resolve();
  await session._waitForUniDrain();
});

test("probe headroom distinguishes pending writes from a delayed FIN with an empty queue", async t => {
  const writing = Promise.withResolvers(), closing = Promise.withResolvers();
  t.after(() => { writing.resolve(); closing.resolve(); });
  const session = sender(t, async () => new WritableStream({
    write: () => writing.promise, close: () => closing.promise,
  }), {liveMedia: true});
  const send = () => session.publishLocFrame({isAudio: true, payload: new Uint8Array(80)});
  for (let i = 0; i < 4; ++i) await send();
  await nextTurn();
  assert.equal(session.cameraProbeSlots, 21);
  await send();
  await nextTurn();
  assert.equal(session.uniQueue.length, 0);
  assert.equal(session.cameraProbeSlots, 0);
  writing.resolve();
  for (let i = 5; i < 64; ++i) await send();
  await nextTurn();
  assert.equal(session.uniClosing, 64);
  assert.equal(session.cameraProbeSlots, 1);
  assert.equal(session.cameraSendOccupancy(), 1);
  await send();
  await nextTurn();
  assert.equal(session.uniClosing, 65);
  assert.equal(session.uniQueue.length, 0);
  assert.equal(session.cameraProbeSlots, 0);
  closing.resolve();
  await session._waitForUniDrain();
});

test("a camera can make bounded progress while audio FINs remain unsettled", async t => {
  const close = Promise.withResolvers();
  t.after(() => close.resolve());
  const session = sender(t, async () => new WritableStream({close: () => close.promise}), {liveMedia: true});
  const layer = {dynacastPaused: false};
  const budget = new CameraSendBudget(floor);
  const frames = [];
  const publish = isAudio => session.publishLocFrame({payload: new Uint8Array(isAudio ? 80 : 900), isAudio});
  // 24 fps capture, 50 audio writes/s. All writes complete immediately,
  // but the FIN completions stay pending for almost a second.
  const started = performance.now();
  for (let time = 0; time < 960; time += 2) {
    if (time % 20 === 0) await publish(true);
    if (time % 42 === 0) {
      const scale = budget.captureScale(session.cameraSendOccupancy(started + time), time, frames.at(-1) ?? null,
        false, [layer], session.cameraProbeSlots);
      if (scale) {
        assert.equal(scale, floor);
        frames.push(time);
        await publish(false);
      }
    }
    await nextTurn();
  }
  const gaps = [...frames, 960].slice(1).map((time, i) => time - frames[i]);
  assert.equal(frames[0], 0);
  assert.ok(Math.max(...gaps) <= 160, JSON.stringify(frames));
  assert.ok(budget.stalled);
  assert.ok(session.uniInFlight > 32 && session.uniInFlight <= 72);
  assert.equal(session.uniQueue.length, 0);
  assert.equal(session.mediaSendOccupancy, 1);
  let drained = false;
  const idle = session._waitForUniDrain().then(() => { drained = true; });
  await nextTurn();
  assert.equal(drained, false);
  close.resolve();
  await idle;
  assert.equal(session.uniInFlight, 0);
  assert.equal(session.uniClosing, 0);
});

test("a recovered write slot permits a sparse probe without releasing the pause latch", () => {
  const budget = new CameraSendBudget();
  let last = null;
  const frames = [];
  for (let t = 0; t <= 672; t += 42) {
    const slots = t === 0 ? 23 : t === 42 ? 25 : t === 672 ? 12 : 18;
    if (budget.captureScale(slots / 32, t, last, false, [{}], 5)) {
      frames.push(t);
      last = t;
    }
    if (t >= 42 && t < 672) assert.equal(budget.stalled, true);
  }
  assert.deepEqual(frames, [0, 126, 252, 378, 504, 630, 672]);
  assert.equal(budget.stalled, false);
});

test("a probe needs room for every active rendition, including a requested IDR", () => {
  const budget = new CameraSendBudget();
  const layers = [{needsKeyframe: true}, {}, {dynacastPaused: true}];
  assert.equal(budget.captureScale(1, 1000, 0, true, layers, 0), 0);
  assert.equal(budget.captureScale(1, 1000, 0, true, layers, 1), 0);
  assert.equal(budget.captureScale(1, 1000, 0, true, layers, 2), floor);
  assert.equal(budget.captureScale(1, 1050, 1000, true, layers, 3), 0);
  assert.equal(budget.captureScale(1, 1200, 1000, true, [{dynacastPaused: true}], 1), 0);
});

test("FIN loans are bounded, remain charged to drain, and respect a control gate", async t => {
  const gate = Promise.withResolvers(), closed = Promise.withResolvers();
  t.after(() => { gate.resolve(); closed.resolve(); });
  const session = sender(t, async () => new WritableStream({close: () => closed.promise}), {liveMedia: true});
  session.actionChain = gate.promise;
  const send = () => session.publishLocFrame({isAudio: true, payload: new Uint8Array(80)});
  for (let i = 0; i < 80; ++i) await send();
  assert.equal(session.cameraProbeSlots, 0);
  assert.equal(session.uniInFlight, 0);
  assert.equal(session.cameraSendOccupancy(), 1, "control gate");
  gate.resolve();
  await nextTurn();
  assert.equal(session.uniClosing, 72);
  assert.equal(session.uniInFlight, 72);
  assert.equal(session.uniQueue.length, 8);
  assert.equal(session.cameraProbeSlots, 0);
  closed.resolve();
  await session._waitForUniDrain();
  assert.equal(session.uniInFlight, 0);
  assert.equal(session.uniClosing, 0);
  assert.equal(session.uniQueue.length, 0);
});

test("large payloads, pending opens and unfinished writes never earn FIN loans", async t => {
  for (const stage of ["open", "write", "large", "generic"]) {
    const gate = Promise.withResolvers();
    t.after(() => gate.resolve());
    const session = sender(t, async () => {
      if (stage === "open") await gate.promise;
      return new WritableStream({
        write: () => stage === "write" ? gate.promise : undefined,
        close: () => gate.promise,
      });
    }, {liveMedia: stage !== "generic"});
    const payload = new Uint8Array(stage === "large" ? 16 * 1024 : 100);
    for (let i = 0; i < 33; i++) await session.publishLocFrame({payload});
    await nextTurn();
    assert.equal(session.uniInFlight, 32, stage);
    assert.equal(session.uniClosing, 0, stage);
    assert.equal(session.uniQueue.length, 1, stage);
    assert.equal(session.cameraSendOccupancy(), 1, stage);
    assert.equal(session.cameraProbeSlots, 0, stage);
    gate.resolve();
    await session._waitForUniDrain();
    assert.equal(session.uniInFlight, 0);
  }
});

test("closing a live session or rejecting a FIN cannot leak capacity or report a successful write", async t => {
  const closed = Promise.withResolvers();
  const writes = new CameraWrites();
  const session = sender(t, async () => ({getWriter: () => ({
    write: async () => {}, close: () => closed.promise, abort: async () => { throw Error("gone"); },
  })}), {liveMedia: true});
  await session.publishLocFrame({payload: new Uint8Array(100), cameraWrites: writes});
  await nextTurn();
  assert.equal(session.uniClosing, 1);
  session.close();
  assert.equal(session.cameraProbeSlots, 0);
  closed.reject(Error("reset"));
  await nextTurn();
  assert.equal(session.uniInFlight, 0);
  assert.equal(session.uniClosing, 0);
  assert.equal(writes.pendingBytes, 0);
  assert.equal(writes.drainedBytes, 0);
});

test("meter includes header and ciphertext only while WT open, write or close is pending", async t => {
  const writes = new CameraWrites();
  const open = Promise.withResolvers();
  const writable = Promise.withResolvers();
  const closed = Promise.withResolvers();
  const session = sender(t, () => open.promise);
  const gate = Promise.withResolvers();
  session.actionChain = gate.promise;
  await session.publishLocFrame({payload: new Uint8Array(4000), isKeyframe: true, cameraWrites: writes});
  assert.equal(writes.pendingBytes, 0);
  gate.resolve();
  await nextTurn();
  assert.equal(writes.pendingBytes, 4025);
  assert.equal(writes.idr.written, false);
  open.resolve({getWriter: () => ({write: () => writable.promise, close: () => closed.promise})});
  await nextTurn();
  assert.equal(writes.idr.written, false);
  writable.resolve();
  await nextTurn();
  assert.equal(writes.idr.written, true);
  assert.equal(writes.pendingBytes, 4025);
  closed.resolve();
  await session._waitForUniDrain();
  assert.equal(writes.pendingBytes, 0);
  assert.equal(writes.idr, null);
});

test("failed WT streams release bytes without increasing the drain rate", async t => {
  const writes = new CameraWrites();
  for (const stage of ["open", "write", "close"]) {
    const attempt = name => { if (name === stage) throw new Error(stage); };
    const session = sender(t, async () => {
      attempt("open");
      return {getWriter: () => ({
        write: async () => attempt("write"), close: async () => attempt("close"), abort: async () => {},
      })};
    });
    await session.publishLocFrame({payload: new Uint8Array(9000), isKeyframe: true, cameraWrites: writes});
    await session._waitForUniDrain();
    assert.equal(writes.pendingBytes, 0);
    assert.equal(writes.idr, null);
    assert.equal(writes.drainedBytes, 0);
  }
});
