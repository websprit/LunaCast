import assert from "node:assert/strict";
import test from "node:test";
import { setImmediate as tick } from "node:timers/promises";
import { LunaCastSession } from "../web/lunacast_client.js";
import { cameraOpenRecovery } from "../web/camera_send.js";

function setup(steps) {
  const s = new LunaCastSession({liveMedia: true});
  let requested = 0, headers = 0, current = true;
  const writes = [], opens = [];
  s.transportKind = "webtransport";
  s.client = {
    encodeLocFrameHeader() {
      headers++;
      return new Uint8Array([1, 2, 3]);
    },
  };
  s.wt = {
    createUnidirectionalStream(opts) {
      opens.push(opts);
      let step = steps.shift();
      if (typeof step === "function") step = step();
      if (step === "sync") throw new DOMException("Unavailable", "NetworkError");
      const error = {reject: "NetworkError", quota: "QuotaExceededError", closed: "InvalidStateError"}[step];
      if (error) return Promise.reject(new DOMException("Unavailable", error));
      const writer = {
        async write(buf) {
          writes.push([...buf]);
          if (step === "write") throw Error("write");
        },
        async close() {
          if (step === "close") throw Error("close");
        },
        async abort() {},
      };
      return Promise.resolve({getWriter: () => writer, async abort() {}});
    },
  };
  const recovery = {current: () => current, refresh: () => { requested++; }};
  async function run(opts = {}) {
    await s.publishLocFrame({
      trackAlias: 3n, groupId: 1n, objectId: 2n, isKeyframe: false, timestampUs: 23n,
      payload: new Uint8Array([4, 5]), openRecovery: recovery, ...opts,
    });
    await tick();
    assert.equal(s.uniClosing, 0);
    assert.equal(s.uniInFlight, 0);
    return {requested, headers, opens, writes};
  }
  return {s, run, stale() { current = false; }};
}

test("retry the same reference once with the original header and ciphertext", async () => {
  for (const initial of ["sync", "reject", "quota"]) {
    const r = await setup([initial, "ok"]).run();
    assert.equal(r.requested, 0);
    assert.equal(r.headers, 1);
    assert.deepEqual(r.writes, [[1, 2, 3, 4, 5]]);
    assert.equal(r.opens.length, 2);
    assert.ok(r.opens[0].sendOrder < r.opens[1].sendOrder && r.opens[1].sendOrder < 100);
  }
});

test("a second refusal requests an IDR without a third open", async () => {
  for (const isKeyframe of [false, true]) {
    const r = await setup(["reject", "reject"]).run({isKeyframe, objectId: isKeyframe ? 0n : 4n});
    assert.equal(r.requested, 1);
    assert.equal(r.opens.length, 2);
    assert.equal(r.writes.length, 0);
  }
});

test("write and FIN errors do not duplicate a frame, including a retried frame", async () => {
  for (const stage of ["write", "close"]) {
    const r = await setup(["reject", stage]).run();
    assert.equal(r.opens.length, 2);
    assert.equal(r.requested, 1);
    assert.equal(r.writes.length, 1);
    const first = await setup([stage]).run();
    assert.equal(first.opens.filter(o => o.sendOrder !== 85).length, 1);
    assert.equal(first.writes.length, 1);
    assert.equal(first.requested, 0);
  }
});

test("do not retry a stale session, audio, unmarked frames or invalid stream state", async () => {
  for (const stop of [x => x.stale(), x => { x.s.closed = true; }, x => { x.s.wt = {}; }]) {
    const x = setup([() => { stop(x); return "reject"; }]);
    const r = await x.run();
    assert.equal(r.opens.length, 1);
    assert.equal(r.requested, 0);
  }
  for (const r of [await setup(["reject"]).run({isAudio: true}),
      await setup(["reject"]).run({openRecovery: null}), await setup(["closed"]).run()]) {
    assert.equal(r.opens.length, 1);
    assert.equal(r.requested, 0);
  }
});

test("a failed reference can use a spare without waiting for a new grant", async () => {
  const x = setup(["ok", "ok", "reject"]);
  await x.run();
  const r = await x.run();
  assert.equal(r.requested, 0);
  assert.equal(r.writes.length, 2);
  assert.equal(r.opens.length, 3);
  assert.equal(r.opens[1].sendOrder, 85);
});

test("only live sessions request low latency on both pinned WebTransport attempts", async t => {
  const before = globalThis.WebTransport;
  t.after(() => {
    if (before === undefined) delete globalThis.WebTransport;
    else globalThis.WebTransport = before;
  });
  const attempts = [];
  globalThis.WebTransport = class {
    constructor(_url, opts) {
      attempts.push(opts);
      this.ready = Promise.reject(new DOMException("unavailable", "NetworkError"));
    }
    close() {}
  };
  const pin = new Uint8Array(32);
  for (const liveMedia of [true, false]) {
    const s = new LunaCastSession({liveMedia});
    await assert.rejects(s._connectWt("https://localhost:4443/moq", null, pin, 1000, true), {name: "NetworkError"});
  }
  assert.deepEqual(attempts.map(x => x.congestionControl), ["low-latency", "low-latency", undefined, undefined]);
  assert.ok(attempts.every(x => x.serverCertificateHashes[0].value === pin));
});

test("a new camera group invalidates old retries and IDR is requested once per group", () => {
  const st = {groupId: 4n, closed: false};
  let forced = 0;
  const recovery = () => cameraOpenRecovery(st, 4n, () => true, () => { forced++; });
  const a = recovery(), b = recovery();
  assert.ok(a.current());
  st.encodingGroup = 5n;
  assert.equal(a.current(), false);
  a.refresh();
  assert.equal(forced, 0);
  st.encodingGroup = null;
  b.refresh();
  a.refresh();
  assert.equal(forced, 1);
  assert.equal(a.current(), false);
  st.groupId = 5n;
  assert.equal(b.current(), false);
  const stopped = cameraOpenRecovery(st, 5n, () => false, () => { forced++; });
  stopped.refresh();
  st.closed = true;
  cameraOpenRecovery(st, 5n, () => true, () => { forced++; }).refresh();
  assert.equal(forced, 1);
});

test("only one speculative stream is pending and a late grant goes back on teardown", async () => {
  const x = setup([]);
  let attempts = 0, freed = 0;
  const ready = Promise.withResolvers();
  x.s.wt.createUnidirectionalStream = async opts => {
    if (opts.sendOrder === 85) {
      attempts++;
      return ready.promise;
    }
    return {getWriter: () => ({async write() {}, async close() {}})};
  };
  await x.run();
  await x.run();
  assert.equal(attempts, 1);
  x.s.closed = true;
  ready.resolve({async abort() { freed++; }});
  await tick();
  assert.equal(freed, 1);
});

test("a retry that resolves after a new group is aborted without writing the old ciphertext", async () => {
  const x = setup([]);
  let attempts = 0, freed = 0;
  x.s.wt.createUnidirectionalStream = async () => {
    if (!attempts++) throw new DOMException("unavailable", "NetworkError");
    x.stale();
    return {async abort() { freed++; }};
  };
  const r = await x.run();
  assert.equal(r.requested, 0);
  assert.equal(attempts, 2);
  assert.equal(freed, 1);
});

test("immediate IDR stays armed while consecutive failed groups back off", () => {
  const st = {groupId: 4n};
  let requests = 0;
  const retry = () => cameraOpenRecovery(st, st.groupId, () => true, () => { requests++; });
  retry().refresh(1000);
  assert.equal(requests, 1);
  assert.equal(st.openRetryAfter, 0);
  st.groupId++;
  retry().refresh(1040);
  assert.equal(requests, 2);
  assert.equal(st.openRetryAfter, 1140);
  st.groupId++;
  retry().refresh(1550);
  assert.equal(requests, 3);
  assert.equal(st.openRetryAfter, 0);
});

test("the spare respects queued media and the seven audio slots, and is released on close", async () => {
  const {s} = setup([]);
  let attempts = 0, released = 0;
  s.wt.createUnidirectionalStream = async () => {
    attempts++;
    return {async abort() { released++; }};
  };
  s.client.close = () => {};
  s.wt.close = () => {};
  s.uniQueue.push({isVital: true});
  await s._reserveCameraStream(s.wt);
  s.uniQueue.pop();
  s.uniInFlight = 25;
  await s._reserveCameraStream(s.wt);
  assert.equal(attempts, 0);
  s.uniInFlight--;
  await s._reserveCameraStream(s.wt);
  assert.equal(attempts, 1);
  assert.equal(s._freeUniSlots(), 7);
  s.uniInFlight = 0;
  assert.equal(s.cameraProbeSlots, 24);
  s.close();
  s.close();
  assert.equal(released, 1);
});

test("speculative open failures preserve the current frame and throttle refills", async () => {
  const x = setup(["ok", "reject", "ok"]);
  const r = await x.run();
  assert.equal(r.writes.length, 1);
  assert.equal(r.requested, 0);
  assert.equal(r.opens.length, 2);
  assert.equal(x.s.cameraProbeSlots, 25);
  assert.ok(x.s.spareBackoffUntil > 0);
  x.s.spareBackoffUntil = Infinity;
  const next = await x.run();
  assert.equal(next.opens.length, 3);
  assert.equal(next.writes.length, 2);
});

test("the legacy Wasm path attaches recovery only to the appended media action", async () => {
  const x = setup(["reject", "reject", "ok"]);
  x.s.client = {
    publishLocFrame() {},
    pollActions() {
      return [1, 2].map(byte => ({type: "OpenUniDataStream", data: Uint8Array.of(byte), fin: true}));
    },
  };
  const r = await x.run();
  assert.equal(r.requested, 0);
  assert.equal(r.opens.length, 3);
  assert.deepEqual(r.writes, [[2]]);
});

test("offline publishers never open speculative streams or retry", async () => {
  const x = setup(["ok", "reject"]);
  x.s.liveMedia = false;
  await x.run();
  const r = await x.run();
  assert.equal(r.requested, 0);
  assert.equal(r.opens.length, 2);
  assert.equal(r.writes.length, 1);
});

test("a spare reduces capacity without adding an outstanding media write", async () => {
  const x = setup([]);
  const {s} = x;
  s.uniInFlight = 9;
  assert.equal(s.mediaSendOccupancy, 9 / 32);
  const ready = Promise.withResolvers();
  s.wt.createUnidirectionalStream = () => ready.promise;
  const reserving = s._reserveCameraStream(s.wt);
  try {
    assert.equal(s.mediaSendOccupancy, 9 / 31);
    assert.equal(s._freeUniSlots(), 22);
  } finally {
    ready.resolve({async abort() {}});
    await reserving;
  }
  assert.equal(s.mediaSendOccupancy, 9 / 31);
  s.uniInFlight = 0;
  assert.equal(s.mediaSendOccupancy, 0);
});
