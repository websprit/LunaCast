import assert from "node:assert/strict";
import test from "node:test";
import { createMeetingCleanup } from "../web/meeting_lifecycle.js";
import { CameraSendBudget } from "../web/camera_send.js";
import { LunaCastSession } from "../web/lunacast_client.js";
import { AudioFrameOrder } from "../web/audio_reorder.js";
import { MAX_VIDEO_DECODE_QUEUE, VideoFrameOrder, takeKeyframeSlot } from "../web/video_reorder.js";

function fixture() {
  const output = [];
  const gaps = [];
  const order = new VideoFrameOrder(ev => output.push(ev.objectId), ev => gaps.push(ev.groupId));
  const frame = (id, group = 1n, extra = {}) => ({
    track: {name: "cam"}, groupId: group, objectId: BigInt(id), isKeyframe: id === 0,
    payload: new Uint8Array(id === 0 ? 25_000 : 10), timestampUs: group * 1000n + BigInt(id),
    sframeKid: 12n, ...extra,
  });
  return {order, frame, output, gaps};
}

test("a delayed large keyframe releases only contiguous deltas, in order and once", () => {
  const {order, frame, output, gaps} = fixture();
  for (const id of [2, 1, 4, 2, 0, 0, 3, 2, 5]) order.push(frame(id));
  assert.deepEqual(output, [0n, 1n, 2n, 3n, 4n, 5n]);
  assert.deepEqual(gaps, []);
});

test("a late or unauthenticated delta interrupts only its own group", () => {
  for (const sframeKid of [12n, undefined]) {
    const {order, frame, output, gaps} = fixture();
    order.push(frame(0));
    order.push(frame(2, 2n));
    order.push(frame(1, 2n));
    order.dropped(frame(1, 1n, {sframeKid}));
    order.push(frame(1));
    order.push(frame(0, 2n));
    assert.deepEqual(output, [0n, 0n, 1n, 2n]);
    assert.deepEqual(gaps, [1n]);
  }
});

test("an earlier IDR cannot evict deltas waiting for a newer group", () => {
  const {order, frame, output, gaps} = fixture();
  order.push(frame(0));
  order.push(frame(1, 3n));
  order.push(frame(0, 2n));
  order.push(frame(1, 2n));
  order.push(frame(0));
  order.push(frame(0, 3n));
  assert.deepEqual(output, [0n, 0n, 1n, 0n, 1n]);
  assert.deepEqual(gaps, []);
});

test("future deltas wait up to 200 ms for an IDR without refreshing on old frames", t => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  const {order, frame, output, gaps} = fixture();
  order.push(frame(0));
  order.push(frame(1, 2n));
  t.mock.timers.tick(199);
  order.push(frame(0, 2n));
  assert.deepEqual(output, [0n, 0n, 1n]);
  order.push(frame(1, 4n));
  t.mock.timers.tick(100);
  order.push(frame(0, 3n));
  order.push(frame(2, 4n));
  t.mock.timers.tick(99);
  assert.deepEqual(gaps, []);
  t.mock.timers.tick(1);
  assert.deepEqual(gaps, [4n]);
  order.push(frame(0, 4n));
  assert.deepEqual(output, [0n, 0n, 1n, 0n, 0n]);
});

test("a missing delta after the IDR has the active group's 120 ms deadline", t => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  const {order, frame, output, gaps} = fixture();
  order.push(frame(2));
  t.mock.timers.tick(50);
  order.push(frame(0));
  t.mock.timers.tick(119);
  assert.deepEqual(gaps, []);
  t.mock.timers.tick(1);
  assert.deepEqual(gaps, [1n]);
  order.push(frame(1));
  assert.deepEqual(output, [0n]);
});

test("changing tracks or keys discards pending deltas and isolates known old KIDs", t => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  for (const replacement of [{track: {name: "other"}}, {sframeKid: 20n}]) {
    const {order, frame, output, gaps} = fixture();
    order.push(frame(0));
    order.push(frame(1, 3n));
    order.push(frame(0, 2n, replacement));
    order.dropped(frame(1, 2n));
    order.push(frame(1, 2n, replacement));
    t.mock.timers.tick(200);
    assert.deepEqual(output, [0n, 0n, 1n]);
    assert.deepEqual(gaps, []);
  }
});

test("an untrusted drop for a waiting group clears only that group's deltas", t => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  const {order, frame, output, gaps} = fixture();
  order.push(frame(0));
  order.push(frame(1, 2n));
  order.dropped(frame(2, 2n, {sframeKid: undefined}));
  order.push(frame(1));
  order.push(frame(0, 2n));
  t.mock.timers.tick(200);
  assert.deepEqual(output, [0n, 1n, 0n]);
  assert.deepEqual(gaps, [2n]);
});

test("waiting for an IDR respects both buffer limits without stopping the active group", t => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  const {order, frame, output, gaps} = fixture();
  order.push(frame(0));
  for (let i = 1; i <= 8; ++i) order.push(frame(i, 2n));
  assert.deepEqual(gaps, []);
  order.push(frame(9, 2n));
  order.push(frame(1, 3n, {payload: new Uint8Array(512 * 1024)}));
  assert.deepEqual(gaps, [2n]);
  order.push(frame(2, 3n));
  order.push(frame(1));
  order.push(frame(0, 3n));
  t.mock.timers.tick(200);
  assert.deepEqual(output, [0n, 1n, 0n]);
  assert.deepEqual(gaps, [2n, 3n]);
});

test("cutover isolates tracks, groups and authenticated SFrame keys", () => {
  const {order, frame, output} = fixture();
  order.push(frame(0, 2n));
  order.push(frame(1, 2n, {sframeKid: 20n}));
  order.push(frame(1, 2n, {track: {name: "other"}}));
  order.push(frame(1, 3n));
  order.push(frame(0, 3n));
  order.push(frame(0, 2n));
  order.push(frame(2, 2n));
  assert.deepEqual(output, [0n, 0n, 1n]);
  order.push(frame(0, 1n, {sframeKid: 20n}));
  order.push(frame(1, 1n));
  assert.deepEqual(output, [0n, 0n, 1n, 0n]);
});

test("expiration requests a keyframe; reset cancels a pending gap", (t) => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  const {order, frame, output, gaps} = fixture();
  order.push(frame(0));
  order.push(frame(2));
  t.mock.timers.tick(120);
  order.push(frame(1));
  assert.deepEqual(gaps, [1n]);
  assert.deepEqual(output, [0n]);
  order.push(frame(2, 2n));
  order.reset();
  t.mock.timers.tick(200);
  order.push(frame(0, 2n));
  order.push(frame(1, 2n));
  assert.deepEqual(gaps, [1n]);
  assert.deepEqual(output, [0n, 0n, 1n]);
});

test("both count and bytes are bounded and a failed decode stops draining", () => {
  const {order, frame, output, gaps} = fixture();
  order.push(frame(0));
  for (let i = 2; i <= 10; ++i) order.push(frame(i));
  order.push(frame(0, 2n));
  order.push(frame(2, 2n, {payload: new Uint8Array(512 * 1024 + 1)}));
  assert.deepEqual(gaps, [1n, 2n]);
  order.push(frame(0, 3n));
  order.push(frame(2, 3n));
  order.interrupt();
  order.push(frame(1, 3n));
  assert.deepEqual(output, [0n, 0n, 0n]);
});

function audioFixture() {
  const output = [];
  const order = new AudioFrameOrder(ev => {
    output.push([Number(ev.groupId), Number(ev.objectId), ev.payload[0]]);
  });
  const frame = (gid, oid = 0, extra = {}) => ({
    track: {name: "audio"}, groupId: BigInt(gid), objectId: BigInt(oid),
    timestampUs: BigInt(gid * 20_000 + oid), sframeKid: 12n,
    payload: new Uint8Array([gid]), ...extra,
  });
  return {order, frame, output};
}

test("Opus immediately plays contiguous groups and repairs out-of-order packets once", t => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  const {order, frame, output} = audioFixture();
  order.push(frame(1));
  order.push(frame(2));
  const waiting = frame(4);
  order.push(waiting);
  waiting.payload.fill(0);
  order.push(frame(5));
  order.push(frame(5));
  assert.deepEqual(output, [[1,0,1], [2,0,2]]);
  t.mock.timers.tick(59);
  order.push(frame(3));
  order.push(frame(4));
  t.mock.timers.tick(60);
  assert.deepEqual(output, [[1,0,1], [2,0,2], [3,0,3], [4,0,4], [5,0,5]]);
});

test("audio timeout is anchored at the first gap and resumes after permanent loss", t => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  const {order, frame, output} = audioFixture();
  order.push(frame(10));
  order.push(frame(14));
  t.mock.timers.tick(40);
  order.push(frame(11));
  order.push(frame(13));
  t.mock.timers.tick(19);
  assert.deepEqual(output, [[10,0,10], [11,0,11]]);
  t.mock.timers.tick(1);
  order.push(frame(12));
  order.push(frame(15));
  assert.deepEqual(output, [[10,0,10], [11,0,11], [13,0,13], [14,0,14], [15,0,15]]);
});

test("audio subgroups order by object as well as group and clear pending on abort", t => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  const {order, frame, output} = audioFixture();
  for (const id of [0, 3, 2, 1, 3]) order.push(frame(4, id));
  order.push(frame(5, 1));
  order.push(frame(5, 0));
  order.push(frame(5, 3));
  order.clearPending();
  t.mock.timers.tick(80);
  assert.deepEqual(output.map(([g,o]) => [g, o]), [[4,0],[4,1],[4,2],[4,3],[5,0],[5,1]]);
});

test("audio cannot restart under the same authenticated KID or drain across a key change", t => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  const {order, frame, output} = audioFixture();
  order.push(frame(50));
  order.push(frame(52));
  order.push(frame(1));
  order.push(frame(1, 0, {sframeKid: 24n}));
  order.push(frame(3, 0, {sframeKid: 24n}));
  order.reset();
  t.mock.timers.tick(120);
  assert.deepEqual(output, [[50,0,50],[1,0,1]]);
});

test("audio drains in order under queue and byte pressure instead of extending the deadline", t => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  const {order, frame, output} = audioFixture();
  order.push(frame(1));
  for (let k = 3; k <= 8; ++k) order.push(frame(k));
  order.push(frame(10, 0, {payload: new Uint8Array(65_536)}));
  assert.deepEqual(output.map(([g]) => g), [1,3,4,5,6,7,8,10]);
  t.mock.timers.tick(60);
  assert.equal(output.length, 8);
});

test("a second video gap has its own deadline after the first is repaired", t => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  const {order, frame, output, gaps} = fixture();
  order.push(frame(0));
  order.push(frame(2));
  t.mock.timers.tick(90);
  order.push(frame(4));
  order.push(frame(1));
  t.mock.timers.tick(60);
  order.push(frame(3));
  assert.deepEqual(output, [0n,1n,2n,3n,4n]);
  assert.deepEqual(gaps, []);
});

test("an active video gap survives deltas in the next GOP and vice versa", t => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  const {order, frame, output, gaps} = fixture();
  order.push(frame(0));
  order.push(frame(2));
  order.push(frame(1, 2n));
  order.push(frame(1));
  order.push(frame(4));
  order.push(frame(3));
  order.push(frame(0, 2n));
  t.mock.timers.tick(200);
  assert.deepEqual(output, [0n,1n,2n,3n,4n,0n,1n]);
  assert.deepEqual(gaps, []);
});

test("video repairs a late reference without rendering it or reviving stale duplicates", t => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  const {frame, gaps} = fixture();
  const submitted = [];
  const sent = new Map();
  const order = new VideoFrameOrder((ev, hidden) => submitted.push([ev.objectId, hidden]), ev => {
    if (takeKeyframeSlot(sent, ev.track.name, 0)) gaps.push(ev.groupId);
  });
  order.push(frame(0));
  order.push(frame(2));
  order.push(frame(1, 1n, {schedule: {kind: "DropLate", lateByUs: 143_000n}}));
  order.dropped(frame(1));
  order.push(frame(3));
  order.push(frame(4, 1n, {schedule: {kind: "DropLate", lateByUs: 500_000n}}));
  order.push(frame(5));
  assert.deepEqual(submitted, [[0n,false],[1n,true],[2n,false],[3n,false]]);
  assert.deepEqual(gaps, [1n]);
});

test("oversized future delta requests an IDR even with no existing queue", () => {
  const {order, frame, gaps, output} = fixture();
  order.push(frame(0));
  order.push(frame(1, 2n, {payload: new Uint8Array(512 * 1024 + 1)}));
  order.push(frame(1));
  assert.deepEqual(gaps, [2n]);
  assert.deepEqual(output, [0n,1n]);
});

test("a keyframe with a nonzero location prunes all buffered older deltas", t => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  const {order, frame, output, gaps} = fixture();
  order.push(frame(2));
  order.push(frame(5, 1n, {isKeyframe: true}));
  order.push(frame(6));
  t.mock.timers.tick(250);
  assert.deepEqual(output, [5n,6n]);
  assert.deepEqual(gaps, []);
  assert.equal(order.bytes, 0);
});

function meetingFixture() {
  const calls = [];
  const ctx = {
    state: "suspended",
    async suspend() { calls.push("suspend"); this.state = "suspended"; },
  };
  const cleanup = createMeetingCleanup({
    release: async () => { calls.push("release"); },
    activateAudio: () => { calls.push("activate"); ctx.state = "running"; },
    audioContext: () => ctx,
  });
  return {calls, ctx, cleanup};
}

test("joining unlocks audio synchronously and only leaving suspends playback", async () => {
  const {ctx, calls, cleanup} = meetingFixture();
  const ready = cleanup({joining: true});
  assert.deepEqual(calls, ["activate"]);
  await ready;
  assert.deepEqual(calls, ["activate", "release"]);
  assert.equal(ctx.state, "running");
  await cleanup();
  assert.equal(ctx.state, "suspended");
  assert.deepEqual(calls, ["activate", "release", "release", "suspend"]);
});

test("an in-flight leave cannot suspend a new meeting after join finishes", async () => {
  const {ctx, calls, cleanup} = meetingFixture();
  ctx.state = "running";
  let complete, started;
  const suspending = new Promise(resolve => { started = resolve; });
  ctx.suspend = async () => {
    started();
    await new Promise(resolve => { complete = resolve; });
    ctx.state = "suspended";
  };
  const leaving = cleanup();
  await suspending;
  const joining = cleanup({joining: true});
  assert.equal(calls.at(-1), "activate");
  complete();
  await Promise.all([leaving, joining]);
  assert.equal(ctx.state, "running");
});

test("a superseded join cannot reactivate the audio context after leave", async () => {
  const {ctx, cleanup} = meetingFixture();
  await Promise.all([cleanup({joining: true}), cleanup()]);
  assert.equal(ctx.state, "suspended");
});

test("an active broken GOP retries on new traffic and stops on IDR, reset or idle", t => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  const {order, frame, gaps, output} = fixture();
  order.push(frame(0));
  order.push(frame(2));
  t.mock.timers.tick(120);
  assert.deepEqual(gaps, [1n]);
  t.mock.timers.tick(900);
  order.push(frame(2));
  order.push(frame(1));
  order.push(frame(3, 1n, {sframeKid: 70n}));
  assert.deepEqual(gaps, [1n]);
  order.push(frame(3));
  assert.deepEqual(gaps, [1n, 1n]);
  order.push(frame(0, 2n));
  order.push(frame(4));
  order.push(frame(1, 2n));
  order.reset();
  t.mock.timers.tick(900);
  assert.deepEqual(gaps, [1n, 1n]);
  assert.deepEqual(output, [0n, 0n, 1n]);
});

test("IDR requests start at page time zero and a throttled gap retries at 400 ms", t => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  const sent = new Map();
  const requests = [];
  const {frame} = fixture();
  let now = 0;
  const order = new VideoFrameOrder(() => {}, ev => {
    if (takeKeyframeSlot(sent, ev.track.name, now)) requests.push(now);
  });
  order.push(frame(0));
  order.dropped(frame(1));
  assert.deepEqual(requests, [0]);
  assert.equal(takeKeyframeSlot(sent, "screen", 0), true);
  order.push(frame(0, 2n));
  order.push(frame(2, 2n));
  now = 120;
  t.mock.timers.tick(120);
  now = 399;
  order.push(frame(3, 2n));
  assert.deepEqual(requests, [0]);
  now = 400;
  order.push(frame(4, 2n));
  now = 800;
  order.push(frame(5, 2n, {schedule: {kind: "DropLate", lateByUs: 400_000n}}));
  order.push(frame(6, 2n));
  assert.deepEqual(requests, [0, 400, 800]);
  now = 1300;
  order.push(frame(0, 3n));
  order.push(frame(7, 2n));
  order.push(frame(1, 3n));
  assert.deepEqual(requests, [0, 400, 800]);
});

test("reordered late deltas can repair a short gap but never appear on screen", t => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  const {frame, gaps} = fixture();
  const output = [];
  const order = new VideoFrameOrder((ev, hidden) => output.push([ev.objectId, hidden]),
    ev => gaps.push(ev.groupId));
  const late = {schedule: {kind: "DropLate", lateByUs: 153_000n}};
  order.push(frame(0));
  order.push(frame(3));
  order.push(frame(2, 1n, late));
  t.mock.timers.tick(40);
  order.push(frame(1, 1n, late));
  assert.deepEqual(output, [[0n,false],[1n,true],[2n,true],[3n,false]]);
  assert.deepEqual(gaps, []);
  order.push(frame(5, 1n, {schedule: {kind: "DropLate", lateByUs: 479_000n}}));
  t.mock.timers.tick(1);
  assert.deepEqual(gaps, [1n]);
  assert.equal(order.bytes, 0);
});

test("a retransmitted encrypted delta may precede the IDR without breaking the GOP", t => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  const {frame, gaps} = fixture();
  const output = [];
  const order = new VideoFrameOrder((ev, hidden) => output.push([ev.objectId, hidden]),
    ev => gaps.push(ev.groupId));
  const late = us => ({schedule: {kind: "DropLate", lateByUs: BigInt(us)}});
  order.push(frame(0));
  order.push(frame(2, 2n, late(136_000)));
  t.mock.timers.tick(16);
  order.push(frame(0, 2n));
  order.push(frame(3, 2n));
  t.mock.timers.tick(163);
  order.push(frame(1, 2n, late(356_000)));
  assert.deepEqual(output, [[0n,false],[0n,false],[1n,true],[2n,true],[3n,false]]);
  assert.deepEqual(gaps, []);
  assert.equal(order.bytes, 0);
});

test("an IDR cannot extend the repair deadline even if the event loop runs timers late", t => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  let now = 0;
  t.mock.method(performance, "now", () => now);
  const {order, frame, output, gaps} = fixture();
  order.push(frame(1, 2n, {schedule: {kind: "DropLate", lateByUs: 430_000n}}));
  now = 55;
  order.push(frame(0, 2n));
  assert.deepEqual(gaps, [2n]);
  order.push(frame(2, 2n));
  assert.deepEqual(output, [0n]);
  assert.equal(order.bytes, 0);
});

test("a loss burst admits twelve small references with the same byte cap, then decays", t => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  let now = 0;
  t.mock.method(performance, "now", () => now);
  const {order, frame, gaps} = fixture();
  order.push(frame(0));
  order.push(frame(1, 1n, {schedule: {kind: "DropLate", lateByUs: 140_000n}}));
  for (let i = 3; i <= 14; i++) order.push(frame(i));
  assert.equal(order.pending.size, 12);
  order.push(frame(15));
  assert.deepEqual(gaps, [1n]);
  assert.equal(order.bytes, 0);
  order.push(frame(0, 2n));
  order.push(frame(2, 2n, {payload: new Uint8Array(512 * 1024 + 1)}));
  assert.deepEqual(gaps, [1n,2n]);
  now = 4100;
  order.push(frame(0, 3n));
  order.push(frame(2, 3n));
  t.mock.timers.tick(120);
  assert.deepEqual(gaps, [1n,2n,3n]);
});

test("an outstanding WebTransport stream contributes pressure until its writer closes", async () => {
  const session = new LunaCastSession();
  session.transportKind = "webtransport";
  const fin = Promise.withResolvers();
  session.wt = {
    async createUnidirectionalStream() {
      return {getWriter: () => ({close: () => fin.promise})};
    },
    close() {},
  };
  const send = () => session.uniQueue.push({fin: true});
  for (let i = 0; i < 16; i++) send();
  session._pumpUniQueue();
  assert.equal(session.mediaSendOccupancy, 0.5);
  for (let i = 0; i < 17; i++) send();
  session._pumpUniQueue();
  assert.equal(session.uniQueue.length, 1);
  assert.equal(session.mediaSendOccupancy, 1);
  fin.resolve();
  await session._waitForUniDrain();
  assert.equal(session.mediaSendOccupancy, 0);
  session.close();
});

test("camera keeps the configured rate for a transient stream backlog", () => {
  const budget = new CameraSendBudget();
  assert.equal(budget.sample(0.3, 0), 1);
  assert.equal(budget.sample(0.5, 100), 1);
  assert.equal(budget.sample(0.3, 150), 1);
  assert.equal(budget.sample(0.5, 1000), 1);
  assert.equal(budget.sample(0.3, 1100), 1);
});

test("persistent pressure reduces the rate before saturation and restores it gradually", () => {
  const budget = new CameraSendBudget();
  assert.equal(budget.sample(0.5, 0), 1);
  const reduced = budget.sample(0.5, 125);
  assert.ok(reduced > 0 && reduced < 1);
  assert.equal(budget.sample(0.5, 160), reduced);
  const floor = budget.sample(0.75, 650);
  assert.ok(floor > 0 && floor < reduced);
  assert.equal(budget.sample(0.75, 1650), floor);
  assert.equal(budget.sample(0.25, 1700), floor);
  assert.equal(budget.sample(0.25, 2500), floor);
  const partial = budget.sample(0.25, 5000);
  assert.ok(partial > floor && partial < 1);
  for (let t = 5100; t <= 40000; t += 100) budget.sample(0.25, t);
  assert.equal(budget.sample(0.25, 40000), 1);
});

test("a full transport stops camera capture submissions until there is headroom", () => {
  const budget = new CameraSendBudget();
  assert.equal(budget.sample(1, 0), 0);
  assert.equal(budget.sample(0.85, 50), 0);
  const resumed = budget.sample(0.4, 200);
  assert.ok(resumed > 0 && resumed < 1);
  assert.equal(budget.sample(0.3, 250), resumed);
});

test("sustained 150 ms of outstanding meeting media cuts rate before a large IDR burst", () => {
  const budget = new CameraSendBudget();
  const busy = 11 / 32;
  assert.equal(budget.sample(busy, 0), 1);
  assert.equal(budget.sample(busy, 85), 1);
  const reduced = budget.sample(busy, 125);
  assert.ok(reduced > 0 && reduced < 1);
  assert.ok(budget.sample(17 / 32, 160) < reduced);
  assert.equal(budget.sample(25 / 32, 200), 0);
  assert.equal(budget.sample(14 / 32, 240), 0);
  assert.ok(budget.sample(13 / 32, 280) > 0);
});

test("camera thins only under sustained backlog and protects requested IDRs", () => {
  const budget = new CameraSendBudget();
  assert.equal(budget.keyframeDue(0, null, 0), true);
  assert.equal(budget.keyframeDue(12, 0, 500), true);
  assert.equal(budget.captureScale(15 / 32, 41, 0, false), 1);
  const floor = budget.captureScale(17 / 32, 90, null, false);
  assert.ok(floor > 0 && floor < 0.25);
  assert.equal(budget.keyframeDue(12, 0, 500), false);
  assert.equal(budget.keyframeDue(16, 0, 600), true);
  assert.equal(budget.keyframeDue(9, 100, 724), false);
  assert.equal(budget.keyframeDue(9, 100, 725), true);
  assert.equal(budget.captureScale(13 / 32, 131, 90, false), 0);
  assert.equal(budget.captureScale(15 / 32, 149, 90, true), floor);
  assert.equal(budget.captureScale(15 / 32, 150, 90, false), floor);
  assert.equal(budget.captureScale(12 / 32, 192, 150, false), floor);
  assert.equal(budget.captureScale(25 / 32, 255, 192, true), 0);
  for (let now = 300; now < 20000; now += 2500) budget.sample(0, now);
  assert.equal(budget.keyframeDue(12, 0, 500), true);
});

function recoveryBurst(t) {
  t.mock.timers.enable({apis: ["setTimeout"]});
  let now = 0;
  t.mock.method(performance, "now", () => now);
  const {frame, gaps} = fixture();
  const output = [];
  const order = new VideoFrameOrder((ev, hidden) => output.push([ev.objectId, hidden]),
    ev => gaps.push(ev.groupId));
  function deliver(id, at, pts, extra = {}) {
    now = at;
    order.push(frame(id, 1n, {
      receivedAtMs: at, timestampUs: BigInt(pts) * 1000n,
      schedule: {kind: "RenderAt", presentAtUs: BigInt(at + 240) * 1000n}, ...extra,
    }));
  }
  return {order, deliver, output, gaps};
}

test("a slow IDR is decoded but a ready successor gets the paint", t => {
  const {order, deliver, output, gaps} = recoveryBurst(t);
  deliver(2, 250, 200);
  deliver(1, 260, 100);
  deliver(0, 445, 0);
  assert.deepEqual(output, [[0n, true], [1n, false], [2n, false]]);
  assert.deepEqual(gaps, []);
  assert.equal(order.bytes, 0);
});

test("an old reference still draws without a contiguous displayable successor", t => {
  const {order, deliver, output} = recoveryBurst(t);
  deliver(0, 50, 0);
  deliver(1, 550, 100);
  deliver(4, 560, 400);
  deliver(2, 650, 200);
  assert.deepEqual(output, [[0n, false], [1n, false], [2n, false]]);
  order.reset();
});

test("a successor needed only for reference cannot replace an eligible picture", t => {
  const {deliver, output} = recoveryBurst(t);
  deliver(0, 50, 0);
  deliver(2, 460, 200, {schedule: {kind: "DropLate", lateByUs: 130_000n}});
  deliver(1, 550, 100);
  assert.deepEqual(output, [[0n, false], [1n, false], [2n, true]]);
});

test("reordering does not hide a picture on a path with high fixed delay", t => {
  const {deliver, output} = recoveryBurst(t);
  deliver(1, 800, 100);
  deliver(0, 820, 0);
  assert.deepEqual(output, [[0n, false], [1n, false]]);
});

test("clock discontinuities, old arrival samples and new KIDs reset catch-up", t => {
  const {order, deliver, output} = recoveryBurst(t);
  for (const [at, pts, kid] of [[1500, 100, 12n], [4600, 4100, 12n], [600, 100, 99n]]) {
    order.reset();
    output.length = 0;
    deliver(0, 50, 0);
    const group = {groupId: 2n, sframeKid: kid};
    deliver(0, at, pts, group);
    deliver(2, at + 20, pts + 20, group);
    deliver(1, at + 30, pts + 10, group);
    assert.deepEqual(output, [[0n, false], [0n, false], [1n, false], [2n, false]]);
  }
});

test("a queued delta cannot reach the canvas after its local display window", t => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  let now = 0;
  t.mock.method(performance, "now", () => now);
  const {frame, gaps} = fixture();
  const output = [];
  const order = new VideoFrameOrder((ev, hidden) => output.push([ev.objectId, hidden]),
    ev => gaps.push(ev.groupId));
  const scheduled = {schedule: {kind: "RenderAt", presentAtUs: 10_000n}};
  order.push(frame(1, 1n, scheduled));
  now = 145;
  order.push(frame(0));
  order.push(frame(2));
  assert.deepEqual(output, [[0n,false],[1n,true],[2n,false]]);
  assert.equal(order.bytes, 0);
  assert.deepEqual(gaps, []);
});

test("an authenticated scheduled delta survives a two-RTT repair of its reference", t => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  let now = 0;
  t.mock.method(performance, "now", () => now);
  const {frame, gaps} = fixture();
  const output = [];
  const order = new VideoFrameOrder((ev, hidden) => output.push([ev.objectId, hidden]),
    ev => gaps.push(ev.groupId));
  order.push(frame(0));
  order.push(frame(2, 1n, {schedule: {kind: "RenderAt", presentAtUs: 100_000n}}));
  now = 171;
  t.mock.timers.tick(now);
  order.push(frame(1, 1n, {schedule: {kind: "DropLate", lateByUs: 165_000n}}));
  assert.deepEqual(output, [[0n, false], [1n, true], [2n, false]]);
  assert.deepEqual(gaps, []);
  assert.equal(order.bytes, 0);
});

for (const [lead, deadline] of [[0, 320], [80, 400], [260, 460]]) {
  test(`IDR arrival preserves the absolute repair deadline with ${lead} ms of headroom`, t => {
    t.mock.timers.enable({apis: ["setTimeout"]});
    let now = 0;
    t.mock.method(performance, "now", () => now);
    const {frame, order, gaps} = fixture();
    order.push(frame(2, 1n, {schedule: {kind: "RenderAt", presentAtUs: BigInt(lead * 1000)}}));
    now = 210;
    t.mock.timers.tick(210);
    assert.deepEqual(gaps, []);
    order.push(frame(0));
    now = deadline - 1;
    t.mock.timers.tick(now - 210);
    assert.deepEqual(gaps, []);
    now++;
    t.mock.timers.tick(1);
    assert.deepEqual(gaps, [1n]);
    assert.equal(order.bytes, 0);
  });
}

test("a scheduled repair fits one decoder submission burst and keeps both memory limits", t => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  t.mock.method(performance, "now", () => 0);
  const {order, frame, output, gaps} = fixture();
  const scheduled = {schedule: {kind: "RenderAt", presentAtUs: 260_000n}};
  for (let id = 1; id <= 16; id++) order.push(frame(id, 1n, scheduled));
  order.push(frame(0));
  assert.deepEqual(output, Array.from({length: 17}, (_, index) => BigInt(index)));
  assert.equal(output.length, MAX_VIDEO_DECODE_QUEUE);
  assert.equal(order.bytes, 0);
  for (let id = 1; id <= 17; id++) order.push(frame(id, 2n, scheduled));
  assert.deepEqual(gaps, [2n]);
  assert.equal(order.pending.size, 0);
  order.push(frame(1, 3n, {...scheduled, payload: new Uint8Array(512 * 1024)}));
  order.push(frame(2, 3n, scheduled));
  assert.deepEqual(gaps, [2n, 3n]);
  assert.equal(order.bytes, 0);
});

test("a stale IDR clears only its own deltas and asks for a fresh picture", t => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  let now = 0;
  t.mock.method(performance, "now", () => now);
  const {order, frame, output, gaps} = fixture();
  order.push(frame(0));
  now = 500;
  order.push(frame(2));
  order.push(frame(1, 2n));
  order.push(frame(0, 2n, {schedule: {kind: "RenderAt", presentAtUs: 1_000n}}));
  order.push(frame(1));
  assert.deepEqual(output, [0n,1n,2n]);
  assert.deepEqual(gaps, [2n]);
  assert.equal(order.bytes, 0);
  order.push(frame(0, 3n));
  order.push(frame(1, 3n));
  assert.deepEqual(output, [0n,1n,2n,0n,1n]);
});

test("authentication and reorder wait share the same stale reference deadline", t => {
  t.mock.timers.enable({apis: ["setTimeout"]});
  let now = 450;
  t.mock.method(performance, "now", () => now);
  const {order, frame, gaps} = fixture();
  order.push(frame(0));
  order.push(frame(2, 1n, {schedule: {kind: "RenderAt", presentAtUs: 0n}}));
  t.mock.timers.tick(29);
  assert.deepEqual(gaps, []);
  t.mock.timers.tick(1);
  assert.deepEqual(gaps, [1n]);
  assert.equal(order.bytes, 0);
});

test("a late delta that expires during authentication breaks the old GOP", t => {
  t.mock.method(performance, "now", () => 150);
  const {order, frame, output, gaps} = fixture();
  order.push(frame(0));
  order.push(frame(1, 1n, {receivedAtMs: 50, schedule: {kind: "DropLate", lateByUs: 390_000n}}));
  order.push(frame(0, 2n));
  order.push(frame(1, 2n));
  assert.deepEqual(gaps, [1n]);
  assert.deepEqual(output, [0n,0n,1n]);
});

test("small LOC frames write the exact header and payload together before FIN", async () => {
  const session = new LunaCastSession();
  session.transportKind = "webtransport";
  const writes = [];
  session.wt = {
    async createUnidirectionalStream() {
      return {getWriter: () => ({write: data => writes.push([...data]), close: () => writes.push("fin")})};
    },
    close() {},
  };
  const buf = Uint8Array.of(0,1,2,3,4,5);
  await session._execUniAction({header: buf.subarray(1,3), payload: buf.subarray(3,5), fin: true});
  assert.deepEqual(writes, [[1,2,3,4],"fin"]);
  session.close();
});

test("large media objects retain their original WebTransport buffers", async () => {
  const session = new LunaCastSession();
  session.transportKind = "webtransport";
  const writes = [];
  session.wt = {
    async createUnidirectionalStream() {
      return {getWriter: () => ({write: data => writes.push(data), close: () => writes.push("fin")})};
    },
    close() {},
  };
  const header = Uint8Array.of(1, 2);
  const payload = new Uint8Array(25_000);
  await session._execUniAction({header, payload, fin: true});
  assert.equal(writes.length, 3);
  assert.equal(writes[0], header);
  assert.equal(writes[1], payload);
  assert.equal(writes[2], "fin");
  session.close();
});
