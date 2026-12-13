import test from "node:test";
import assert from "node:assert/strict";
import {CameraRepair} from "../web/camera_repair.js";
import {CameraTemporal} from "../web/camera_temporal.js";
import {VideoFrameOrder} from "../web/video_reorder.js";
import {LunaCastSession} from "../web/lunacast_client.js";
import {encodeSFrameHeader} from "../web/e2ee_crypto.js";

function fixture(t, layers = 1, options = {}) {
  t.mock.timers.enable({apis: ["setTimeout"]});
  let now = 0;
  t.mock.method(performance, "now", () => now);
  const tick = ms => { now += ms; t.mock.timers.tick(ms); };
  const requests = [], refreshes = [], output = [], cancelled = [], deliveries = [];
  const track = {name: "video-720p-sframe", namespace: ["room", "room1", "bob"]};
  const session = {
    transportKind: "webtransport", targetBufferMs: 240, clockOffsetUs: () => 0n,
    mediaSendOccupancy: 0, flushActions: async () => {},
    client: {
      requestRepair(...args) { requests.push(args); return BigInt((requests.length - 1) * 4); },
      cancelRepair(sid) { cancelled.push(sid); },
    },
  };
  const repair = new CameraRepair({session, room: "room1", uid: "bob",
    deliver: ev => deliveries.push(ev), delayMs: 100, refreshMs: 200, ...options});
  const temporal = layers === 1 ? null : new CameraTemporal(layers);
  const order = new VideoFrameOrder(e => output.push(e.objectId), (_, g) => refreshes.push(g),
    () => ({repair, temporal}));
  const frame = (oid, gid = 1n, extra = {}) => ({
    track, groupId: gid, objectId: BigInt(oid), isKeyframe: oid === 0,
    timestampUs: BigInt(oid * 41000), payload: encodeSFrameHeader(12n, BigInt(oid)),
    schedule: {kind: "RenderAt", presentAtUs: 250000n}, sframeKid: 12n, ...extra,
  });
  const block = () => [0,1,2,3,4,6,7].forEach(n => order.push(frame(n)));
  t.after(() => { repair.close(); order.reset(); });
  return {frame, tick, block, repair, session, temporal, order, requests, refreshes, output, cancelled, deliveries};
}

test("P5 repair races a delayed original without changing the rest of the chain", t => {
  const {frame, tick, block, repair, order, requests, refreshes, output, deliveries} = fixture(t);
  block();
  tick(99);
  assert.equal(requests.length, 0);
  tick(1);
  assert.deepEqual(requests, [[frame(0).track.namespace, frame(0).track.name, 1n, 5n]]);
  repair.receive({...frame(5), streamId: 0n});
  const copy = deliveries[0];
  assert.equal(repair.duplicate(copy), false);
  repair.authenticated(copy);
  order.push(copy);
  assert.deepEqual(output, [0n,1n,2n,3n,4n,5n,6n,7n]);
  tick(843);
  assert.equal(repair.duplicate(frame(5)), true);
  assert.equal(repair.duplicate({...frame(5), payload: new Uint8Array(4)}), false);
  assert.deepEqual(refreshes, []);
});

test("an original awaiting WebCrypto wins a concurrent FETCH response", t => {
  const {frame, tick, block, repair, deliveries} = fixture(t);
  block();
  tick(100);
  repair.receive({...frame(5), streamId: 0n});
  repair.authenticated(frame(5));
  assert.equal(repair.duplicate(deliveries[0]), true);
  assert.equal(repair.stats.recovered, 0);
  assert.equal(repair.stats.late, 1);
});

test("one successor, future GOP, key change and normal reordering do not trigger requests", t => {
  const {frame, tick, order, requests} = fixture(t);
  order.push(frame(0));
  order.push(frame(2));
  order.push(frame(3, 2n));
  order.push(frame(4, 1n, {sframeKid: 13n}));
  tick(150);
  order.push(frame(1));
  order.push(frame(4));
  order.push(frame(5));
  tick(99);
  order.push(frame(0, 2n, {sframeKid: 13n}));
  tick(210);
  assert.equal(requests.length, 0);
});

test("a persistent gap escalates once to the blocked group plus one and retires the fetch", t => {
  const {tick, block, order, requests, refreshes, cancelled} = fixture(t);
  block();
  tick(100);
  tick(100);
  assert.deepEqual(refreshes, [2n]);
  order.interrupt();
  tick(400);
  assert.deepEqual(cancelled, [0n]);
  assert.equal(requests.length, 1);
});

test("a wrong track, object or KID never enters the repair path", t => {
  const {frame, tick, block, repair, deliveries} = fixture(t);
  block();
  tick(100);
  for (const extra of [{objectId: 4n}, {groupId: 2n}, {track: {namespace: [], name: 'video'}},
    {payload: encodeSFrameHeader(13n, 12n)}, {payload: new Uint8Array()}]) {
    repair.receive({...frame(5), streamId: 0n, ...extra});
  }
  assert.equal(deliveries.length, 0);
  assert.equal(repair.stats.invalid, 5);
});

test("publisher serves only recent admitted ciphertext at bounded cost", t => {
  const {frame, tick, repair, session} = fixture(t);
  const key = frame(0, 1n, {payload: new Uint8Array(1000)});
  const p = frame(5, 1n, {payload: new Uint8Array(96)});
  repair.source(p.track.name, p);
  assert.equal(repair.lookup(p), null);
  repair.source(p.track.name, key);
  session.mediaSendOccupancy = 1;
  assert.equal(repair.lookup(p), null);
  session.mediaSendOccupancy = 0;
  assert.equal(repair.lookup({...p, track: {...p.track, namespace: ["room","room2","bob"]}}), null);
  assert.deepEqual(repair.lookup(p).payload, p.payload);
  assert.equal(repair.lookup(p), null);
  repair.source(p.track.name, key);
  tick(1001);
  assert.equal(repair.lookup(p), null);
  assert.equal(repair.cache.size, 0);
});

test("an authenticated temporal base can bypass only a missing enhancement", t => {
  const {frame, tick, order, output, temporal} = fixture(t, 3);
  const wrap = (n, tid) => {
    const ev = frame(n);
    const {data} = temporal.wrap(ev.payload, ev.objectId, tid);
    return temporal.unwrap({...ev, payload: data});
  };
  order.push(wrap(0,0));
  order.push(wrap(1,2));
  order.push(wrap(2,1));
  order.push(wrap(4,0));
  tick(174);
  assert.deepEqual(output,[0n,1n,2n]);
  tick(1);
  assert.deepEqual(output,[0n,1n,2n,4n]);
  assert.equal(temporal.stats.skipped, 1);
  wrap(8,0);
  order.push(wrap(12,0));
  tick(200);
  assert.deepEqual(output,[0n,1n,2n,4n]);
});

test("a missing server FETCH writer cannot open a new client bidi stream", async () => {
  const s = new LunaCastSession();
  s.transportKind = "webtransport";
  s.wt = {createBidirectionalStream() { assert.fail("unexpected client request"); }};
  await s._execAction({type: "WriteStream", streamId: 1n, data: new Uint8Array(1), fin: true});
});

test("a T1 frame skips T2 only with an authenticated matching predecessor", t => {
  const {frame, tick, order, output, temporal} = fixture(t, 3);
  const layers = [0,2,1,2,0,2,1,2,0];
  const encoded = layers.map((tid, n) => {
    const ev = frame(n);
    const {data} = temporal.wrap(ev.payload, ev.objectId, tid);
    return temporal.unwrap({...ev, payload: data});
  });
  for (const n of [0,2,4]) order.push(encoded[n]);
  tick(175);
  assert.deepEqual(output, [0n,2n,4n]);
  assert.equal(temporal.stats.skipped, 2);
  order.push(encoded[7]);
  tick(175);
  assert.deepEqual(output, [0n,2n,4n]);
  order.push(encoded[8]);
  assert.deepEqual(output, [0n,2n,4n,8n]);
});

test("targeted keyframes coalesce during encode and after admission; resume is unconditional", async () => {
  const {applyCameraUpdate, recoveryBitrate} = await import("../web/camera_send.js");
  const layer = {needsKeyframe: false, lastKeyframeMs: 0,
    streamState: {encodingGroup: 12n, encodingSince: 1000, admittedGroup: 11n}};
  const req = {requestKeyframe: true, requestedGroup: 12n, paused: null};
  assert.equal(applyCameraUpdate(layer, req, 1199), true);
  assert.equal(layer.needsKeyframe, false);
  assert.equal(applyCameraUpdate(layer, req, 1200), false);
  assert.equal(layer.needsKeyframe, true);
  assert.equal(recoveryBitrate(layer, 180000, 1200, 16 / 32), 180000);
  assert.equal(recoveryBitrate(layer, 180000, 1200, 17 / 32), 126000);
  layer.needsKeyframe = false;
  assert.equal(recoveryBitrate(layer, 180000, 1449, 0), 126000);
  assert.equal(recoveryBitrate(layer, 180000, 1450, 0), 180000);
  layer.streamState.admittedGroup = 12n;
  layer.streamState.admittedAt = 1450;
  assert.equal(applyCameraUpdate(layer, req, 1600), true);
  assert.equal(applyCameraUpdate(layer, req, 1850), false);
  layer.needsKeyframe = false;
  layer.dynacastPaused = true;
  assert.equal(applyCameraUpdate(layer, {...req, paused: false}, 1600), false);
  assert.equal(layer.needsKeyframe, true);
  layer.needsKeyframe = false;
  assert.equal(applyCameraUpdate(layer, {...req, requestedGroup: 0n}, 1610), false);
  assert.equal(layer.needsKeyframe, true);
});

test("reply to an inbound bidi request keeps the writable half and never waits for FIN ACK", async () => {
  const session = new LunaCastSession();
  session.transportKind = "webtransport";
  session.wt = {};
  const never = new Promise(() => {});
  const events = [], data = new Uint8Array([9]);
  session.client = {
    onBidiData(sid, bytes, fin) { events.push([sid, bytes.length, fin]); },
    pollEvents: () => [], pollActions: () => [],
  };
  await session._acceptWtRequests(new ReadableStream({start(out) {
    for (let n = 0; n < 2; ++n) out.enqueue({
      readable: new ReadableStream({start(input) { input.enqueue(data); input.close(); }}),
      writable: new WritableStream({close: () => never}),
    });
    out.close();
  }}));
  await new Promise(resolve => setImmediate(resolve));
  assert.deepEqual(events.filter(e => e[2]), [[1n,0,true],[5n,0,true]]);
  assert.equal(session.wtBidiReaders.size, 0);
  for (const streamId of [1n,5n]) {
    assert.ok(session.wtBidiWriters.has(streamId));
    await session._execAction({type: "WriteStream", streamId, data, fin: true, repair: true});
  }
  assert.equal(session.wtBidiWriters.size, 0);
});

test("timeouts back off one lane without interfering with other cameras", t => {
  const {repair, tick, requests, frame} = fixture(t);
  repair.request(frame(7), 5n);
  tick(500);
  repair.request(frame(9), 8n);
  assert.equal(requests.length, 1);
  const other = {...frame(4), track: {name: "video-360p-sframe", namespace: ["room","room1","alice"]}};
  repair.request(other, 3n);
  assert.equal(requests.length, 2);
  tick(300);
  repair.request(frame(9), 8n);
  assert.equal(requests.length, 3);
  tick(50);
  repair.receive({...frame(8), streamId: 8n});
  repair.retire(8n);
  tick(350);
  repair.request(frame(22), 20n);
  assert.equal(requests.length, 4);
});

test("a stalled crypto queue drops a retired FETCH before it consumes a replay counter", t => {
  const {frame, tick, block, repair, deliveries} = fixture(t);
  block();
  tick(100);
  repair.receive({...frame(5), streamId: 0n});
  tick(500);
  repair.authenticated(frame(5));
  assert.equal(repair.duplicate(deliveries[0]), true);
  assert.equal(repair.stats.recovered, 0);
  assert.equal(repair.stats.late, 1);
});

test("a stale repair timestamp leaves the real reference usable", t => {
  const {frame, tick, block, repair, deliveries} = fixture(t);
  block();
  tick(100);
  repair.receive({...frame(5), streamId: 0n, timestampUs: frame(3).timestampUs});
  assert.equal(deliveries.length, 0);
  assert.equal(repair.duplicate(frame(5)), false);
});

test("a blocked gap can retry once as the per-camera request interval expires", t => {
  const {frame, tick, block, repair, requests} = fixture(t);
  repair.request(frame(7, 0n), 5n);
  tick(220);
  block();
  tick(100);
  assert.equal(requests.length, 1);
  tick(80);
  assert.equal(requests.length, 2);
  assert.equal(requests.at(-1).at(-2), 1n);
});

test("repair keeps an early P1 for an IDR delayed by 481 ms without extending display", t => {
  const {frame, tick, repair, requests} = fixture(t);
  const submitted = [];
  const order = new VideoFrameOrder((ev, hidden) => submitted.push([ev.objectId, hidden]),
    () => {}, () => ({repair}));
  t.after(() => order.reset());
  const push = n => order.push(frame(n, 1n, {
    schedule: {kind: "RenderAt", presentAtUs: BigInt(213000 + n * 41000)},
  }));
  push(1);
  tick(465);
  push(4);
  tick(16);
  push(0);
  push(2);
  push(3);
  push(5);
  tick(101);
  assert.deepEqual(submitted, [[0n,true],[1n,true],[2n,true],[3n,true],[4n,false],[5n,false]]);
  assert.equal(requests.length, 0);
});

test("an authenticated P1 evicted before its late IDR must not be fetched and replayed", t => {
  const {frame, tick, repair, order, refreshes, requests} = fixture(t);
  const receive = n => {
    const ev = frame(n, 1n, {schedule: {kind: "RenderAt", presentAtUs: BigInt(600000 + n * 41000)}});
    repair.authenticated(ev, ev.sframeKid);
    order.push(ev);
  };
  receive(1);
  tick(605);
  assert.equal(order.pending.size, 0);
  receive(4);
  tick(16);
  receive(0);
  tick(72);
  receive(6);
  tick(101);
  assert.equal(requests.length, 0);
  tick(100);
  assert.ok(refreshes.includes(2n));
  repair.request(frame(4, 1n, {sframeKid: 13n}), 1n);
  assert.equal(requests.length, 1);
});

test("the first missing IDR gets one refresh at the original deadline while its P1 survives", t => {
  const {frame, tick, order, output, refreshes, requests} = fixture(t);
  order.push(frame(1));
  tick(10);
  order.push(frame(2));
  tick(449);
  assert.deepEqual(refreshes, []);
  tick(1);
  assert.deepEqual(refreshes, [undefined]);
  tick(21);
  order.push(frame(0));
  tick(200);
  assert.deepEqual(output, [0n, 1n, 2n]);
  assert.deepEqual(refreshes, [undefined]);
  assert.deepEqual(requests, []);
});

test("an early IDR keeps P3 through the feedback deadline until P2 arrives", t => {
  const {frame, tick, order, output, refreshes} = fixture(t);
  order.push(frame(3));
  tick(10);
  order.push(frame(0));
  tick(10);
  order.push(frame(1));
  tick(439);
  assert.deepEqual(refreshes, []);
  tick(1);
  assert.deepEqual(refreshes, [2n]);
  tick(40);
  order.push(frame(2));
  assert.deepEqual(output, [0n, 1n, 2n, 3n]);
  tick(200);
  assert.deepEqual(refreshes, [2n]);
  assert.equal(order.bytes, 0);
});

test("an IDR cannot restart the 600 ms absolute retention limit for a missing reference", t => {
  const {frame, tick, order, output} = fixture(t);
  order.push(frame(3));
  tick(100);
  order.push(frame(0));
  order.push(frame(1));
  tick(360);
  tick(139);
  assert.equal(order.pending.size, 1);
  tick(1);
  assert.equal(order.pending.size, 0);
  order.push(frame(2));
  assert.deepEqual(output, [0n, 1n]);
});

test("a fresh subscription can repair the same object while an old FETCH awaits WebCrypto", t => {
  const {frame, tick, repair, requests, deliveries, cancelled} = fixture(t);
  const client = new LunaCastSession();
  client.cameraRepair = repair;
  const before = frame(5);
  const after = frame(5, 1n, {sframeKid: 13n, payload: encodeSFrameHeader(13n, 5n)});
  const other = {...before.track, namespace: ["room", "room1", "alice"]};
  client.streamIdToTrack.set(20n, before.track);
  client.streamIdToAlias.set(20n, 55n);
  client.client = {pollEvents: () => [{type: "TrackEnded", streamId: 20n}]};
  repair.request(frame(7), 5n);
  repair.request(frame(7, 1n, {track: other}), 5n);
  repair.receive({...before, streamId: 0n});
  client.drainEvents();
  tick(100);
  repair.request(frame(7, 1n, {sframeKid: 13n}), 5n);
  assert.equal(requests.length, 3);
  assert.equal(repair.duplicate(deliveries[0]), true);
  repair.receive({...after, streamId: 8n});
  repair.receive({...before, track: other, streamId: 4n});
  assert.equal(deliveries.length, 3);
  assert.equal(repair.duplicate(deliveries[1]), false);
  assert.equal(repair.duplicate(deliveries[2]), false);
  tick(600);
  assert.deepEqual(cancelled, []);
  assert.equal(repair.stats.timedOut, 0);
});

test("only an accepted subscription owns FETCH cleanup on local unsubscribe", async t => {
  const {frame, tick, repair, cancelled} = fixture(t);
  const client = new LunaCastSession();
  client.cameraRepair = repair;
  client.client = {
    pollEvents: () => [{type: "RequestRejected", streamId: 24n}],
    unsubscribeTrack: sid => sid === 20n,
    pollActions: () => [],
  };
  client.streamIdToTrack.set(20n, frame(7).track);
  client.streamIdToAlias.set(20n, 55n);
  client.streamIdToTrack.set(24n, frame(7).track);
  repair.request(frame(7), 5n);
  client.drainEvents();
  assert.equal(repair.pending.size, 1);
  assert.equal(await client.unsubscribeTrack(20n), true);
  assert.equal(repair.pending.size, 0);
  tick(600);
  assert.deepEqual(cancelled, []);
  assert.equal(repair.stats.timedOut, 0);
});

test("authenticated history and exact ciphertext races survive overlapping KIDs", t => {
  const {frame, tick, repair, deliveries, requests} = fixture(t);
  for (const [index, kid] of [12n, 13n].entries()) {
    const ev = frame(5, 1n, {sframeKid: undefined, payload: encodeSFrameHeader(kid, 5n)});
    repair.request(frame(7, 1n, {sframeKid: kid}), 5n);
    repair.receive({...ev, streamId: BigInt(index * 4)});
    const copy = deliveries[index];
    assert.equal(repair.duplicate(copy), false);
    repair.authenticated(copy, kid);
    tick(400);
  }
  for (const kid of [12n, 13n]) {
    repair.request(frame(7, 1n, {sframeKid: kid}), 5n);
    assert.equal(requests.length, 2);
    const original = frame(5, 1n, {sframeKid: undefined, payload: encodeSFrameHeader(kid, 5n)});
    assert.equal(repair.duplicate(original), true);
    assert.equal(repair.duplicate({...original, payload: encodeSFrameHeader(kid, 6n)}), false);
  }
  assert.equal(repair.duplicate(frame(5, 1n, {payload: new Uint8Array()})), false);
  tick(2200);
  repair.request(frame(7), 5n);
  assert.equal(requests.length, 3);
});

test("selective FETCH preserves the first P5 trigger and rewards only authenticated decoder input", t => {
  const {frame, tick, block, repair, order, requests, deliveries, output} = fixture(t, 1, {selective: true});
  block();
  tick(99);
  assert.equal(requests.length, 0);
  tick(1);
  assert.equal(requests.length, 1);
  tick(80);
  repair.receive({...frame(5), streamId: 0n});
  const copy = deliveries[0];
  assert.equal(repair.duplicate(copy), false);
  repair.authenticated(copy);
  assert.equal(repair.stats.useful, 0);
  order.push(copy);
  assert.deepEqual(output, [0n, 1n, 2n, 3n, 4n, 5n, 6n, 7n]);
  assert.equal(repair.stats.useful, 1);
  tick(843);
  assert.equal(repair.duplicate(frame(5)), true);
  assert.equal(repair.stats.useful, 1);
});

test("selective FETCH cancels on authenticated original arrival, preserving lane and KID isolation", t => {
  const {frame, tick, block, repair, cancelled, deliveries} = fixture(t, 1, {selective: true});
  block();
  tick(100);
  const track = {...frame(5).track, namespace: ["room", "room1", "alice"]};
  repair.request(frame(7, 1n, {track}), 5n);
  repair.authenticated(frame(5, 1n, {sframeKid: 13n}));
  assert.deepEqual(cancelled, []);
  repair.authenticated(frame(5));
  assert.deepEqual(cancelled, [0n]);
  assert.equal(repair.stats.cancelled, 1);
  repair.receive({...frame(5), streamId: 0n});
  assert.equal(deliveries.length, 0);
  assert.equal(repair.pending.size, 1);
  tick(500);
  assert.deepEqual(cancelled, [0n, 4n]);
  assert.equal(repair.stats.timedOut, 1);
});

test("a new IDR cancels the old selective request, but a stale IDR cannot abort one", t => {
  const {frame, tick, block, repair, order, cancelled} = fixture(t, 1, {selective: true});
  block();
  tick(100);
  order.push(frame(0, 0n));
  assert.deepEqual(cancelled, []);
  order.push(frame(0, 2n));
  assert.deepEqual(cancelled, [0n]);
  assert.equal(repair.stats.cancelled, 1);
  assert.equal(repair.pending.size, 0);
  tick(600);
  assert.equal(repair.stats.timedOut, 0);
});

test("an original winning while FETCH waits for WebCrypto cannot be counted as useful", t => {
  const {frame, tick, block, repair, deliveries} = fixture(t, 1, {selective: true});
  block();
  tick(100);
  repair.receive({...frame(5), streamId: 0n});
  repair.authenticated(frame(5));
  assert.equal(repair.duplicate(deliveries[0]), true);
  assert.equal(repair.stats.useful, 0);
  assert.equal(repair.stats.late, 1);
});

test("selective FETCH yields to a queued newer group but keeps the ordinary IDR refresh", t => {
  const {frame, tick, block, order, requests, repair, refreshes} = fixture(t, 1, {selective: true});
  block();
  order.push(frame(1, 2n));
  tick(100);
  assert.equal(requests.length, 0);
  assert.equal(repair.stats.pressureSkipped, 1);
  tick(100);
  assert.deepEqual(refreshes, [2n]);
});

test("selective admission blocks an infeasible late FETCH even if two successors arrive", t => {
  const {frame, tick, order, requests, repair} = fixture(t, 1, {selective: true});
  order.push(frame(0));
  order.push(frame(2));
  tick(575);
  order.push(frame(3, 1n, {schedule: {kind: "RenderAt", presentAtUs: 800000n}}));
  assert.equal(requests.length, 0);
  assert.equal(repair.stats.deadlineSkipped, 1);
  tick(30);
  assert.equal(order.pending.size, 0);
});

test("response measurements prevent a request when the earliest successor would expire", t => {
  const {frame, tick, repair, order, requests} = fixture(t, 1, {selective: true});
  repair.request(frame(7, 0n), 5n);
  tick(180);
  repair.receive({...frame(5, 0n), streamId: 0n});
  repair.retire(0n);
  tick(220);
  const future = n => frame(n, 1n, {schedule: {kind: "RenderAt", presentAtUs: 1000000n}});
  order.push(future(0));
  order.push(future(2));
  tick(450);
  order.push(future(3));
  assert.equal(requests.length, 1);
  assert.equal(repair.stats.deadlineSkipped, 1);
});

test("selective receiver pressure yields to media without affecting the historical baseline", t => {
  const {frame, repair, session} = fixture(t, 1, {selective: true});
  session.mediaSendOccupancy = 17 / 32;
  repair.request(frame(7), 5n);
  assert.equal(repair.stats.requests, 0);
  assert.equal(repair.stats.pressureSkipped, 1);
  const baseline = new CameraRepair({session, room: "room1", uid: "bob",
    deliver: () => {}, delayMs: 100, keyframeBusy: () => true});
  t.after(() => baseline.close());
  baseline.request(frame(7), 5n);
  assert.equal(baseline.stats.requests, 1);
  baseline.authenticated(frame(5));
  assert.equal(baseline.pending.size, 1);
  baseline.source(frame(0).track.name, frame(0, 1n, {payload: new Uint8Array(1000)}));
  baseline.source(frame(5).track.name, frame(5));
  assert.ok(baseline.lookup(frame(5)));
  assert.equal(baseline.stats.pressureSkipped, 0);
});

test("a decoder interrupt cannot turn an authenticated FETCH into a successful submission", t => {
  const {frame, tick, block, repair, order, deliveries} = fixture(t, 1, {selective: true});
  block();
  tick(100);
  repair.receive({...frame(5), streamId: 0n});
  const copy = deliveries[0];
  assert.equal(repair.duplicate(copy), false);
  repair.authenticated(copy);
  order.submit = () => order.interrupt();
  order.push(copy);
  assert.equal(repair.stats.recovered, 1);
  assert.equal(repair.stats.useful, 0);
});

test("selective FETCH does not spend publisher credit during a keyframe or critical backlog", t => {
  let busy = true;
  const {frame, repair, session} = fixture(t, 1, {selective: true, keyframeBusy: () => busy});
  const p = frame(5, 1n, {payload: new Uint8Array(96)});
  repair.source(p.track.name, frame(0, 1n, {payload: new Uint8Array(1000)}));
  repair.source(p.track.name, p);
  assert.equal(repair.lookup(p), null);
  busy = false;
  session.mediaSendOccupancy = 17 / 32;
  assert.equal(repair.lookup(p), null);
  assert.equal(repair.stats.pressureSkipped, 2);
  session.mediaSendOccupancy = 0;
  assert.deepEqual(repair.lookup(p).payload, p.payload);
  assert.equal(repair.stats.served, 1);
});

test("three losing races defer the next request briefly, a successful submit restores full speed", t => {
  const {frame, repair, tick, requests, order, deliveries} = fixture(t, 1, {selective: true});
  for (let n = 1; n <= 3; n++) {
    repair.request(frame(7, BigInt(n)), 5n);
    repair.authenticated(frame(5, BigInt(n)));
    tick(400);
  }
  const blocked = (group, now) => {
    for (const n of [0,1,2,3,4,6,7]) order.push(frame(n, group, {
      timestampUs: BigInt(now * 1000 + n * 41000),
      schedule: {kind: "RenderAt", presentAtUs: BigInt(now * 1000 + 250000)},
    }));
  };
  blocked(4n, 1200);
  tick(100);
  assert.equal(requests.length, 3);
  assert.equal(repair.stats.lowYieldSkipped, 1);
  tick(46);
  assert.equal(requests.length, 4);
  tick(80);
  repair.receive({...frame(5, 4n), timestampUs: 1405000n, streamId: 12n});
  const copy = deliveries[0];
  assert.equal(repair.duplicate(copy), false);
  repair.authenticated(copy);
  order.push(copy);
  assert.equal(repair.stats.useful, 1);
  tick(400);
  blocked(5n, 1826);
  tick(100);
  assert.equal(requests.length, 5);
});

const adaptive = {selective: true, adaptive: true};

test("an isolated missing reference gets a FETCH before the second successor arrives", t => {
  const {frame, tick, order, requests, output, repair, deliveries} =
    fixture(t, 1, {...adaptive, refreshMs: 0});
  order.push(frame(0));
  tick(39);
  order.push(frame(2));
  tick(60);
  assert.deepEqual(requests, []);
  tick(40);
  assert.deepEqual(requests, [[frame(0).track.namespace, frame(0).track.name, 1n, 1n]]);
  assert.equal(repair.stats.singleSuccessor, 1);
  tick(80);
  repair.receive({...frame(1), streamId: 0n});
  const copy = deliveries[0];
  assert.equal(repair.duplicate(copy), false);
  repair.authenticated(copy);
  order.push(copy);
  assert.deepEqual(output, [0n, 1n, 2n]);
  tick(54);
  order.push(frame(3));
  assert.equal(requests.length, 1);
});

for (const condition of ["busy", "advanced", "newer", "reset", "fixed", "nonadjacent"]) {
  test(`a lone successor cannot trigger a speculative repair when ${condition}`, t => {
    const {frame, tick, order, requests, session} = fixture(t, 1,
      {selective: true, adaptive: condition !== "fixed", refreshMs: 0});
    order.push(frame(0));
    order.push(frame(condition === "nonadjacent" ? 3 : 2));
    tick(80);
    if (condition === "busy") session.mediaSendOccupancy = 11 / 32;
    if (condition === "advanced") order.push(frame(1));
    if (condition === "newer") order.push(frame(1, 2n));
    if (condition === "reset") order.reset();
    tick(110);
    assert.deepEqual(requests, []);
  });
}

test("a throttled early request leaves ordinary refresh armed even with no more arrivals", t => {
  const {frame, tick, order, repair} = fixture(t, 1, {...adaptive, refreshMs: 0});
  const attempts = [];
  order.requestKeyframe = (_, group) => {
    attempts.push(group);
    return attempts.length > 1;
  };
  for (const n of [0, 4, 5]) order.push(frame(n));
  tick(100);
  assert.deepEqual(attempts, [2n]);
  assert.equal(repair.stats.multiRefresh, 0);
  tick(220);
  assert.deepEqual(attempts, [2n, 2n]);
});

test("an IDR in transit suppresses automatic escalation for an older group", t => {
  const {frame, tick, order, refreshes} = fixture(t, 1, {...adaptive, refreshMs: 0});
  for (const n of [0, 4, 5]) order.push(frame(n));
  tick(50);
  order.push(frame(1, 2n));
  tick(220);
  order.push(frame(0, 2n));
  tick(400);
  assert.deepEqual(refreshes, []);
});

test("P4 and P5 behind a missing P1-P3 request the next group early without discarding P4", t => {
  const {frame, tick, order, refreshes, output} = fixture(t, 1, {...adaptive, refreshMs: 0});
  order.push(frame(0));
  tick(92);
  order.push(frame(4));
  tick(42);
  order.push(frame(5));
  tick(50);
  assert.deepEqual(refreshes, []);
  tick(16);
  assert.deepEqual(refreshes, [2n]);
  tick(130);
  assert.deepEqual(refreshes, [2n]);
  for (const n of [1, 2, 3]) order.push(frame(n));
  assert.deepEqual(output, [0n, 1n, 2n, 3n, 4n, 5n]);
});

test("a short display budget advances feedback without losing the reference chain", t => {
  const {frame, tick, order, refreshes, output, repair} = fixture(t, 1, {...adaptive, refreshMs: 0});
  for (const n of [0, 2, 3]) order.push(frame(n, 1n, {schedule: {kind: "RenderAt", presentAtUs: 70000n}}));
  tick(179);
  assert.deepEqual(refreshes, []);
  tick(1);
  assert.deepEqual(refreshes, [2n]);
  assert.equal(repair.stats.referenceRefresh, 1);
  tick(60);
  order.push(frame(1));
  assert.deepEqual(output, [0n, 1n, 2n, 3n]);
});

for (const [rtt, wait] of [[60, 180], [180, 260]]) {
  test(`a ${rtt} ms FETCH path waits ${wait} ms for a reference before racing the IDR`, t => {
    const {frame, tick, order, refreshes, output, repair, deliveries} =
      fixture(t, 1, {...adaptive, refreshMs: 0});
    repair.request(frame(7, 0n), 5n);
    tick(rtt);
    repair.receive({...frame(5, 0n), streamId: 0n});
    const copy = deliveries[0];
    assert.equal(repair.duplicate(copy), false);
    repair.authenticated(copy);
    repair.submitted(copy);
    tick(400 - rtt);
    const scheduled = n => frame(n, 1n, {schedule: {kind: "RenderAt", presentAtUs: 850000n}});
    for (const n of [0, 2, 3]) order.push(scheduled(n));
    tick(100);
    tick(wait - 101);
    assert.deepEqual(refreshes, []);
    tick(1);
    assert.deepEqual(refreshes, [2n]);
    tick(330 - wait);
    order.push(scheduled(1));
    assert.deepEqual(output, [0n, 1n, 2n, 3n]);
    assert.deepEqual(refreshes, [2n]);
  });
}

for (const [later, quiet] of [[[3, 4], 280], [[4, 5], 240]]) {
  test(`a mid-group hole waits for ${quiet} ms without visible progress`, t => {
    const {frame, tick, order, refreshes} = fixture(t, 1, {...adaptive, refreshMs: 0});
    for (const n of [0, 1, ...later]) order.push(frame(n));
    tick(quiet - 1);
    assert.deepEqual(refreshes, []);
    tick(1);
    assert.deepEqual(refreshes, [2n]);
  });
}

test("adaptive timing requires selective admission and keeps the two-successor baseline", t => {
  const {session, repair, tick, block, requests} = fixture(t, 1, adaptive);
  for (const opts of [{adaptive: true}, {selective: true, adaptive: "true"}]) {
    assert.throws(() => new CameraRepair({session, delayMs: 100, ...opts}), RangeError);
  }
  block();
  tick(99);
  assert.equal(requests.length, 0);
  tick(3); // Scheduling jitter alone is not an intentional deferral.
  assert.equal(requests.length, 1);
  assert.equal(repair.stats.adaptiveEarly, 0);
  assert.equal(repair.stats.adaptiveDeferred, 0);
});

test("an expanding contiguous backlog pulls the original gap timer forward only once", t => {
  const {frame, tick, block, repair, order, requests, refreshes} = fixture(t, 1, adaptive);
  block();
  tick(50);
  order.push(frame(9)); // Still a second hole after P7.
  order.push(frame(7)); // Duplicate.
  tick(19);
  order.push(frame(8));
  assert.equal(requests.length, 0);
  tick(1);
  assert.deepEqual(requests, [[frame(0).track.namespace, frame(0).track.name, 1n, 5n]]);
  assert.equal(repair.stats.adaptiveEarly, 1);
  order.push(frame(10));
  tick(129);
  assert.deepEqual(refreshes, []);
  tick(1);
  assert.deepEqual(refreshes, [2n]);
  assert.equal(repair.stats.requests, 1);
  assert.equal(repair.stats.adaptiveDeferred, 0);
});

test("multiple holes wait longer and only the earliest missing P frame is requested", t => {
  const {frame, tick, repair, order, requests} = fixture(t, 1, adaptive);
  for (const n of [0, 1, 4, 5, 6, 7]) order.push(frame(n));
  tick(124);
  assert.equal(requests.length, 0);
  tick(1);
  assert.deepEqual(requests, [[frame(0).track.namespace, frame(0).track.name, 1n, 2n]]);
  assert.equal(repair.stats.adaptiveDeferred, 1);
  assert.equal(repair.stats.adaptiveEarly, 0);
});

test("moderate local pressure defers an early wakeup and critical pressure blocks admission", t => {
  const {frame, tick, block, repair, session, order, requests} = fixture(t, 1, adaptive);
  block();
  order.push(frame(8));
  session.mediaSendOccupancy = 11 / 32;
  tick(75);
  tick(49);
  assert.equal(requests.length, 0);
  session.mediaSendOccupancy = 17 / 32;
  tick(1);
  assert.equal(requests.length, 0);
  assert.equal(repair.stats.pressureSkipped, 1);
  assert.equal(repair.stats.adaptiveEarly + repair.stats.adaptiveDeferred, 0);
});

test("a recent useful repair advances a pair by the measured lane RTT", t => {
  const {frame, tick, repair, order, requests, deliveries} = fixture(t, 1, adaptive);
  repair.request(frame(7, 0n), 5n);
  tick(120);
  repair.receive({...frame(5, 0n), streamId: 0n});
  const copy = deliveries[0];
  assert.equal(repair.duplicate(copy), false);
  repair.authenticated(copy);
  repair.submitted(copy);
  tick(280);
  for (const n of [0, 2, 3]) {
    order.push(frame(n, 1n, {schedule: {kind: "RenderAt", presentAtUs: 800000n}}));
  }
  tick(74);
  assert.equal(requests.length, 1);
  tick(1);
  assert.equal(requests.length, 2);
  assert.equal(repair.stats.adaptiveEarly, 1);
  assert.equal(repair.stats.useful, 1);
});

test("two scheduled successors near the display cutoff leave time for a FETCH response", t => {
  const {frame, tick, repair, order, requests} = fixture(t, 1, adaptive);
  order.push(frame(0));
  for (const n of [2, 3]) {
    order.push(frame(n, 1n, {schedule: {kind: "RenderAt", presentAtUs: 70000n}}));
  }
  tick(79); // 70 ms presentation + 120 ms lateness - 100 ms RTT - 10 ms reserve.
  assert.equal(requests.length, 0);
  tick(1);
  assert.equal(requests.length, 1);
  assert.equal(repair.stats.adaptiveEarly, 1);
});

test("adaptive repair never cuts through a dry lane's backoff or extends feedback", t => {
  const {frame, tick, repair, order, requests, refreshes} = fixture(t, 1, adaptive);
  for (let n = 1; n <= 3; n++) {
    repair.request(frame(7, BigInt(n)), 5n);
    repair.authenticated(frame(5, BigInt(n)));
    tick(400);
  }
  for (const n of [0, 2, 3, 4, 5, 6, 7]) {
    order.push(frame(n, 4n, {schedule: {kind: "RenderAt", presentAtUs: 1450000n}}));
  }
  tick(100);
  assert.equal(repair.stats.lowYieldSkipped, 1);
  tick(29);
  assert.equal(requests.length, 3);
  tick(1);
  assert.equal(repair.stats.adaptiveDeferred, 1);
  assert.equal(requests.length, 4);
  tick(70);
  assert.deepEqual(refreshes, [5n]);
});

test("a verified sliding FEC repair cancels pending and queued FETCH work", t => {
  const {frame, tick, block, repair, order, requests, cancelled, deliveries, output} = fixture(t, 1, adaptive);
  block();
  order.push(frame(8));
  tick(75);
  assert.equal(requests.length, 1);
  repair.receive({...frame(5), streamId: 0n});
  const recovered = frame(5, 1n, {slidingRecovered: true});
  assert.equal(repair.duplicate(recovered), false);
  repair.authenticated(recovered);
  order.push(recovered);
  assert.deepEqual(cancelled, [0n]);
  assert.equal(repair.duplicate(deliveries[0]), true);
  assert.deepEqual(output, [0n,1n,2n,3n,4n,5n,6n,7n,8n]);
  assert.equal(repair.stats.useful, 0);
  assert.equal(repair.stats.recovered, 0);
  tick(600);
  assert.equal(repair.stats.timedOut, 0);
});

test("an early sliding repair clears the adaptive timer without reporting a request", t => {
  const {frame, tick, block, repair, order, requests} = fixture(t, 1, adaptive);
  block();
  order.push(frame(8));
  tick(74);
  const recovered = frame(5, 1n, {slidingRecovered: true});
  repair.authenticated(recovered);
  order.push(recovered);
  tick(700);
  assert.equal(requests.length, 0);
  assert.equal(repair.stats.adaptiveEarly + repair.stats.adaptiveDeferred, 0);
});

test("adaptive decisions respect per-lane pacing and the earliest successor deadline", t => {
  const {frame, tick, repair, order, requests} = fixture(t, 1, adaptive);
  repair.request(frame(7, 0n), 5n);
  tick(185);
  repair.receive({...frame(5, 0n), streamId: 0n});
  repair.retire(0n);
  tick(215);
  const late = n => frame(n, 1n, {schedule: {kind: "RenderAt", presentAtUs: 800000n}});
  order.push(late(0));
  order.push(late(2));
  tick(415);
  order.push(late(3));
  order.push(late(4));
  assert.equal(repair.stats.deadlineSkipped, 1);
  assert.equal(requests.length, 1);
  assert.equal(repair.stats.adaptiveEarly + repair.stats.adaptiveDeferred, 0);
});

test("an adaptive timer cannot evade lane pacing and counts only an admitted stream", t => {
  const {frame, tick, block, repair, order, requests} = fixture(t, 1, adaptive);
  repair.request(frame(7, 0n), 5n);
  repair.authenticated(frame(5, 0n));
  tick(250);
  block();
  order.push(frame(8));
  tick(75);
  assert.equal(repair.stats.adaptiveEarly, 0);
  tick(74);
  assert.equal(requests.length, 1);
  tick(1);
  assert.equal(requests.length, 2);
  assert.equal(repair.stats.adaptiveDeferred, 1);
});

test("a long adaptive backlog keeps the 40 ms lower bound for a short base delay", t => {
  const {frame, tick, block, repair, order, requests} = fixture(t, 1, {...adaptive, delayMs: 50});
  block();
  for (const n of [8,9,10,11,12]) order.push(frame(n));
  tick(39);
  assert.equal(requests.length, 0);
  tick(1);
  assert.equal(repair.stats.adaptiveEarly, 1);
});

test("an ordinary selective profile never advances the fixed trigger on a long backlog", t => {
  const {frame, tick, block, repair, order, requests} = fixture(t, 1, {selective: true});
  block();
  for (const n of [8,9,10,11,12]) order.push(frame(n));
  tick(99);
  assert.equal(requests.length, 0);
  tick(1);
  assert.equal(requests.length, 1);
  assert.equal(repair.stats.adaptiveEarly + repair.stats.adaptiveDeferred, 0);
});
