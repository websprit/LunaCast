import assert from "node:assert/strict";
import test from "node:test";
import {createRoomE2eeContextFromRawSecret} from "../web/e2ee_crypto.js";
import {ACK_KIND, ACK_TRACK, CameraKeyDelivery} from "../web/key_delivery.js";

const room = "netem", sender = "alice", video = "video-720p-sframe";
const track = (uid, name) => ({namespace: ["room", room, uid], name});

async function setup(t, onSample) {
  let now = 100;
  t.mock.method(performance, "now", () => now);
  const tick = ms => { now += ms; };
  const secret = crypto.getRandomValues(new Uint8Array(32));
  const events = [], samples = [];
  async function peer(uid) {
    const context = await createRoomE2eeContextFromRawSecret(room, secret);
    const session = {
      transportKind: "webtransport", mediaSendOccupancy: 0,
      async publishEventTimeline({trackAlias, groupId, records}, priority) {
        events.push({track: track(uid, ACK_TRACK), groupId, objectId: 0n, records: JSON.parse(records),
          length: records.length, trackAlias, priority});
        return true;
      },
    };
    const feedback = new CameraKeyDelivery({session, room, uid, context, alias: 4n,
      encryptor: {fn: context.createStreamEncryptor(uid, ACK_KIND)},
      onSample: (ms, bytes) => { samples.push([ms, bytes]); onSample?.(ms, bytes); }});
    t.after(() => feedback.close());
    return {feedback, context, session};
  }
  const tx = await peer(sender);
  const rx = await peer("bob");
  rx.feedback.accepted = true;
  const encrypt = tx.context.createStreamEncryptor(sender, "video");
  async function frame(groupId = 2n, name = video) {
    const payload = await encrypt(new Uint8Array(3500), groupId, 0n, true);
    return {name, track: track(sender, name), groupId, objectId: 0n, isKeyframe: true,
      payload, timestampUs: 999_999_999n};
  }
  return {tx: tx.feedback, rx: rx.feedback, context: rx.context, session: rx.session,
    peer, tick, frame, events, samples};
}

test("an authenticated IDR reports elapsed time including the ACK path, using only the publisher clock", async t => {
  const f = await setup(t);
  const key = await f.frame();
  const start = performance.now();
  f.tick(20);
  f.tx.source(key, start);
  f.tick(80);
  await f.context.decryptFrameWithMeta(key.payload, sender, "video", key.groupId, 0n, true);
  await f.rx.authenticated(key);
  assert.equal(f.events.length, 1);
  const [ack] = f.events;
  assert.equal(ack.trackAlias, 4n);
  assert.equal(ack.priority.isVital, false);
  assert.equal(typeof ack.records[0].data, "string");
  assert.equal(f.rx.stats.ackSent, 1);
  assert.equal(f.rx.stats.ackBytes, ack.length);
  f.tick(31);
  await f.tx.receive(ack);
  assert.deepEqual(f.samples, [[131, key.payload.length]]);
  assert.equal(f.tx.stats.ackReceived, 1);
  assert.equal(f.tx.stats.ackDelayMs, 131);
});

test("only the accepted ACK track can acknowledge an encrypted remote camera key, including an FEC win", async t => {
  const f = await setup(t);
  const key = await f.frame(3n, "video-720p-h265-sframe");
  f.rx.accepted = false;
  await f.rx.authenticated(key);
  f.rx.accepted = true;
  for (const wrong of [
    {...key, isKeyframe: false}, {...key, objectId: 1n},
    {...key, track: track("bob", video)}, {...key, track: track(sender, "screen-720p-sframe")},
    {...key, track: track(sender, "video-720p")},
    {...key, track: {namespace: ["room", "other", sender], name: video}},
  ]) await f.rx.authenticated(wrong);
  assert.deepEqual(f.events, []);
  f.tx.source(key);
  await f.rx.authenticated({...key, keyRecovered: true});
  await f.rx.authenticated(key);
  assert.equal(f.events.length, 1);
  f.tick(132);
  await f.tx.receive(f.events[0]);
  assert.deepEqual(f.samples, [[132, key.payload.length]]);
});

test("reject spoofed, malformed or replayed ACKs without consuming the valid sample", async t => {
  const f = await setup(t);
  const key = await f.frame();
  f.tx.source(key);
  await f.rx.authenticated(key);
  const [ack] = f.events;
  for (const wrong of [track(sender, ACK_TRACK), track("bob", "events-lc-idr-v1"),
    {namespace: ["room", "other", "bob"], name: ACK_TRACK}]) {
    await f.tx.receive({...ack, track: wrong});
  }
  const corrupt = Buffer.from(ack.records[0].data, "base64");
  corrupt[corrupt.length - 1] ^= 1;
  for (const bad of [
    {track: track("eve", ACK_TRACK)}, {groupId: 99n}, {objectId: 1n},
    {records: []}, {records: [{T: 0, data: "A".repeat(4096)}]},
    {records: [{T: 0, data: corrupt.toString("base64")}]},
  ]) await f.tx.receive({...ack, ...bad});
  assert.equal(f.tx.stats.ackInvalid, 6);
  assert.deepEqual(f.samples, []);
  f.tick(59);
  await f.tx.receive(ack);
  f.tick(200);
  await f.tx.receive(ack);
  assert.deepEqual(f.samples, [[59, key.payload.length]]);
  assert.equal(f.tx.stats.ackReceived, 1);
});

test("feedback binds the target publisher and exact key even when participants share group counters", async t => {
  const f = await setup(t);
  const key = await f.frame();
  f.tx.source(key);
  for (const other of [
    {...key, track: track("eve", video)},
    {...key, track: track(sender, "video-720p-h265-sframe")},
    await f.frame(), await f.frame(3n),
  ]) {
    f.tick(200);
    await f.rx.authenticated(other);
    await f.tx.receive(f.events.at(-1));
  }
  assert.deepEqual(f.samples, []);
  f.tick(200);
  await f.rx.authenticated(key);
  f.tx.source(key); // A repeated admission must not reset the publisher clock.
  await f.tx.receive(f.events.at(-1));
  assert.deepEqual(f.samples, [[1000, key.payload.length]]);
  assert.equal(f.tx.stats.ackInvalid, 0);
});

test("one receipt per viewer, only materially slower viewers update a recent IDR", async t => {
  const f = await setup(t);
  const key = await f.frame();
  f.tx.source(key);
  for (const [viewer, elapsed] of [["bob", 125], ["bob", 100], ["carol", 40], ["dan", 10], ["eve", 1726]]) {
    const {feedback} = await f.peer(viewer);
    feedback.accepted = true;
    await feedback.authenticated(key);
    f.tick(elapsed);
    await f.tx.receive(f.events.at(-1));
  }
  assert.deepEqual(f.samples, [[125, key.payload.length], [265, key.payload.length]]);
  assert.equal(f.tx.stats.ackReceived, 3);
  assert.equal(f.tx.stats.maxAckViewers, 3);
  assert.equal(f.tx.stats.ackDelayMs, 665);
});

test("feedback yields to send pressure, never queues a burst and survives an unavailable ACK track", async t => {
  const f = await setup(t);
  f.session.mediaSendOccupancy = 17 / 32;
  await f.rx.authenticated(await f.frame());
  f.session.mediaSendOccupancy = 0;
  const late = f.rx.authenticated(await f.frame(3n));
  f.tick(100);
  await late;
  assert.equal(f.events.length, 0);
  const publish = f.session.publishEventTimeline;
  f.session.publishEventTimeline = async () => { throw Error("track closed"); };
  await f.rx.authenticated(await f.frame(4n));
  f.session.publishEventTimeline = publish;
  f.tick(250);
  for (let id = 5n; id < 20n; id++) await f.rx.authenticated(await f.frame(id));
  assert.equal(f.events.length, 4);
  f.tick(250);
  await f.rx.authenticated(await f.frame(20n));
  assert.equal(f.rx.stats.ackSent, 5);
  assert.ok(f.rx.stats.ackSkipped > 0);
});

test("bound decrypt work for ACK bursts and discard work in flight on close", async t => {
  const f = await setup(t);
  assert.equal(f.rx.name, ACK_TRACK);
  const key = await f.frame();
  f.tx.source(key);
  await f.rx.authenticated(key);
  const [ack] = f.events;
  await Promise.all(Array.from({length: 32}, () => f.tx.receive(ack)));
  assert.ok(f.tx.stats.ackSkipped > 0);
  assert.equal(f.tx.stats.ackReceived, 1);
  f.tick(250);
  const next = await f.frame(3n);
  f.tx.source(next);
  await f.rx.authenticated(next);
  const last = await f.frame(4n);
  const incoming = f.tx.receive(f.events.at(-1));
  const outgoing = f.rx.authenticated(last);
  f.tx.close();
  f.rx.close();
  await Promise.all([incoming, outgoing]);
  assert.equal(f.events.length, 2);
  assert.equal(f.samples.length, 1);
});

test("require encrypted WebTransport and isolate malformed local media from feedback", async t => {
  const f = await setup(t);
  assert.throws(() => new CameraKeyDelivery({session: f.session, room, uid: sender}), /encrypted WebTransport/);
  assert.throws(() => new CameraKeyDelivery({session: {transportKind: "websocket"}, room,
    uid: sender, context: f.context, encryptor: {}}), /encrypted WebTransport/);
  const key = await f.frame();
  f.tx.source({...key, payload: new Uint8Array()});
  f.tx.source({...key, isKeyframe: false});
  f.tx.source({...key, objectId: 2n});
  f.tx.source(key, NaN);
  await f.rx.authenticated(key);
  await f.tx.receive(f.events[0]);
  assert.deepEqual(f.samples, []);
  for (const stat of Object.values(f.tx.stats)) assert.ok(Number.isSafeInteger(stat));
});

test("an ACK under the clock resolution counts as 1 ms, and the codec callback cannot break dispatch", async t => {
  const f = await setup(t, () => { throw Error("encoder retired"); });
  const key = await f.frame();
  f.tx.source(key);
  await f.rx.authenticated(key);
  await f.tx.receive(f.events[0]);
  assert.deepEqual(f.samples, [[1, key.payload.length]]);
  const next = await f.frame(3n);
  f.tx.source(next);
  await f.rx.authenticated(next);
  f.tick(80);
  await f.tx.receive(f.events[1]);
  assert.equal(f.tx.stats.ackReceived, 2);
  assert.equal(f.tx.stats.ackDelayMs, 81);
});

test("idle publishers stop authenticating unrelated feedback once all local IDs are stale", async t => {
  const f = await setup(t);
  const key = await f.frame();
  f.tx.source(key);
  await f.rx.authenticated(key);
  f.tick(2001);
  await f.tx.receive({...f.events[0], records: [{T: 0, data: "bad"}]});
  await f.tx.receive(f.events[0]);
  assert.equal(f.tx.stats.ackInvalid, 0);
  assert.deepEqual(f.samples, []);
  const active = await f.frame(3n);
  f.tx.source(active);
  await f.rx.authenticated(active);
  f.tick(20);
  await f.tx.receive(f.events[1]);
  assert.deepEqual(f.samples, [[20, active.payload.length]]);
});
