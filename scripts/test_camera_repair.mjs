import test from "node:test";
import assert from "node:assert/strict";
import {CameraRepair} from "../web/camera_repair.js";
import {CameraTemporal} from "../web/camera_temporal.js";
import {VideoFrameOrder} from "../web/video_reorder.js";
import {LunaCastSession} from "../web/lunacast_client.js";
import {encodeSFrameHeader} from "../web/e2ee_crypto.js";

function fixture(t, layers = 1) {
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
    deliver: ev => deliveries.push(ev), delayMs: 100, refreshMs: 200});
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
