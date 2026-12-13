import assert from "node:assert/strict";
import test from "node:test";
import {SlidingFec, SLIDE_KIND, SLIDE_TRACK} from "../web/sliding_fec.js";
import {createRoomE2eeContextFromRawSecret, decodeSFrameHeader} from "../web/e2ee_crypto.js";
import {equation} from "../web/camera_fec.js";
import {CameraRepair} from "../web/camera_repair.js";
import {VideoFrameOrder} from "../web/video_reorder.js";

const room = "team", video = "video-720p-sframe", sender = "alice", viewer = "carol";
const track = (uid, name) => ({namespace: ["room", room, uid], name});
async function setup(t, name = video) {
  let now = 240;
  t.mock.method(performance, "now", () => now);
  const tick = ms => { now += ms; };
  const secret = crypto.getRandomValues(new Uint8Array(32));
  const out = await createRoomE2eeContextFromRawSecret(room, secret);
  const context = await createRoomE2eeContextFromRawSecret(room, secret);
  const camera = track(sender, name), timeline = track(sender, SLIDE_TRACK);
  const frames = [], events = [], candidates = [], wins = [];
  const encrypt = out.createStreamEncryptor(sender, "video");
  const encryptor = {fn: out.createStreamEncryptor(sender, SLIDE_KIND)};
  const session = {
    transportKind: "webtransport", mediaSendOccupancy: 0, targetBufferMs: 240,
    aliasToTrack: new Map([[11n, camera], [12n, timeline]]),
    clockOffsetUs() { throw Error("A shared clock can belong to somebody else"); },
    async publishEventTimeline({trackAlias, groupId, records}, priority) {
      events.push({track: timeline, groupId, objectId: 0n, records: JSON.parse(records),
        length: records.length, trackAlias, priority});
      return true;
    },
  };
  const tx = new SlidingFec({session, room, uid: sender, context: out, alias: 77n, encryptor,
    keyframeBusy: () => session.keyframeBusy});
  const rx = new SlidingFec({session, room, uid: viewer, context, alias: 8n,
    encryptor: {fn: context.createStreamEncryptor(viewer, SLIDE_KIND)},
    deliver: ev => candidates.push(ev), onRecovered: win => wins.push(win)});
  t.after(() => { rx.close(); tx.close(); });

  async function frame(oid, {groupId = 9n, length = 710 + oid * 9, encode = encrypt} = {}) {
    const objectId = BigInt(oid);
    const plain = crypto.getRandomValues(new Uint8Array(length));
    const payload = await encode(plain, groupId, objectId, oid === 0);
    return {payload, plain, track: camera, name, groupId, objectId, subgroupId: objectId,
      timestampUs: 40000n * objectId, isKeyframe: oid === 0, clockOffsetUs: 2300n,
      schedule: {kind: "RenderAt", presentAtUs: 240000n + 40000n * objectId}};
  }

  async function warm() {
    // Earn real credit before parity publication is acknowledged.
    for (let i = 1n; i <= 3n; i++) await tx.source(await frame(0, {groupId: i, length: 16000}));
    tx.accepted = true;
  }

  async function send(first = 1, last = 6, options) {
    for (let n = first; n <= last; n++) {
      frames[n] = await frame(n, options);
      await tx.source(frames[n]);
    }
  }

  async function receive(ev, repair, order) {
    if (repair?.duplicate(ev) || rx.duplicate(ev)) return;
    const {kid, plaintext} = await context.decryptFrameWithMeta(
      ev.payload, ev.track.namespace[2], "video", ev.groupId, ev.objectId, ev.isKeyframe);
    if (rx.authenticated(ev, kid) === false) return;
    repair?.authenticated(ev, kid);
    order?.push({...ev, payload: plaintext, sframeKid: kid});
    return plaintext;
  }
  return {session, rx, tx, camera, timeline, candidates, events, frames, wins,
    warm, send, receive, frame, tick, encryptor, context, out};
}

test("overlapping P1–P4 and P3–P6 repair two holes in authentication order", async t => {
  const f = await setup(t);
  const submitted = [];
  const order = new VideoFrameOrder(ev => submitted.push(ev.objectId), () => {});
  t.after(() => order.reset());
  await f.warm();
  await f.send(0);
  assert.equal(f.events.length, 2);
  assert.equal(f.tx.stats.overlappingSent, 1);
  assert.deepEqual(f.events.map(e => e.groupId), [1n, 2n]);
  for (const e of f.events) {
    assert.equal(e.trackAlias, 77n);
    assert.deepEqual(e.priority, {sendOrder: 15, isVital: false});
  }
  await f.rx.repair(f.events[0]);
  for (const n of [0, 1, 3, 5, 6]) await f.receive(f.frames[n], null, order);
  assert.equal(f.candidates.length, 0);
  await f.rx.repair(f.events[1]);
  assert.equal(f.candidates.length, 1);
  assert.equal(f.rx.stats.recovered, 0);
  assert.deepEqual(submitted, [0n, 1n]);
  const fourth = f.candidates[0];
  assert.equal(fourth.objectId, 4n);
  assert.equal(fourth.slidingRecovered, true);
  assert.equal(fourth.schedule.presentAtUs, 402300n);
  assert.deepEqual(await f.receive(fourth, null, order), f.frames[4].plain);
  assert.deepEqual(f.candidates.map(ev => ev.objectId), [4n, 2n]);
  assert.deepEqual(await f.receive(f.candidates[1], null, order), f.frames[2].plain);
  assert.deepEqual(submitted, [0n, 1n, 2n, 3n, 4n, 5n, 6n]);
  assert.deepEqual(f.wins.map(r => r.pts), [160000, 80000]);
  f.tick(843);
  for (const n of [2, 4]) assert.equal(f.rx.duplicate(f.frames[n]), true);
  assert.equal(f.rx.stats.duplicates, 2);
  const altered = f.frames[2].payload.slice();
  altered[80] ^= 1;
  assert.equal(f.rx.duplicate({...f.frames[2], payload: altered}), false);
});

test("overlapping equations for one missing delta race the original on one queue", async t => {
  const f = await setup(t, "video-720p-h265-sframe");
  await f.warm();
  await f.send();
  for (const n of [1, 2, 4, 5, 6]) await f.receive(f.frames[n]);
  await f.rx.repair(f.events[1]);
  await f.rx.repair(f.events[0]);
  assert.deepEqual(f.candidates.map(e => e.objectId), [3n]);
  assert.deepEqual(await f.receive(f.frames[3]), f.frames[3].plain);
  assert.equal(await f.receive(f.candidates[0]), undefined);
  assert.equal(f.rx.stats.recovered, 0);
  assert.equal(f.rx.stats.invalid, 0);
});

test("successful sliding repair cancels FETCH and suppresses both exact late copies", async t => {
  const f = await setup(t);
  const cancelled = [];
  f.session.client = {requestRepair: () => 51n, cancelRepair: sid => cancelled.push(sid)};
  f.session.flushActions = async () => {};
  const repair = new CameraRepair({session: f.session, room, uid: viewer, delayMs: 100, selective: true});
  t.after(() => repair.close());
  await f.warm();
  await f.send();
  for (const n of [1, 3, 4]) await f.receive(f.frames[n], repair);
  const kid = decodeSFrameHeader(f.frames[3].payload).kid;
  repair.request({...f.frames[3], sframeKid: kid}, 2n);
  await f.rx.repair(f.events[0]);
  assert.deepEqual(await f.receive(f.candidates[0], repair), f.frames[2].plain);
  assert.deepEqual(cancelled, [51n]);
  assert.equal(await f.receive(f.frames[2], repair), undefined);
  assert.equal(await f.receive({...f.frames[2], fetched: true, streamId: 51n, receivedAtMs: 240}, repair), undefined);
  assert.equal(f.rx.stats.recovered, 1);
  assert.equal(repair.stats.recovered, 0);
});

test("unsubscribing either track invalidates queued video despite alias reuse", async t => {
  for (const alias of [11n, 12n]) {
    const f = await setup(t);
    await f.warm();
    await f.send();
    await f.rx.repair(f.events[0]);
    for (const n of [2, 3, 4]) await f.receive(f.frames[n]);
    assert.equal(f.candidates[0].objectId, 1n);
    const old = f.session.aliasToTrack.get(alias);
    f.session.aliasToTrack.set(alias, {...old});
    assert.equal(f.rx.duplicate(f.candidates[0]), true);
    f.rx.releaseTrack(old);
    assert.equal(f.rx.groups.size, 0);
  }
});

test("an alias change during video decryption cannot settle FETCH or prime a new decoder", async t => {
  for (const alias of [11n, 12n]) {
    const f = await setup(t);
    await f.warm();
    await f.send();
    await f.rx.repair(f.events[0]);
    for (const n of [2, 3, 4]) await f.receive(f.frames[n]);
    const pending = f.receive(f.candidates[0], {duplicate: () => false, authenticated: assert.fail}, {push: assert.fail});
    const old = f.session.aliasToTrack.get(alias);
    f.session.aliasToTrack.set(alias, {...old});
    f.rx.releaseTrack(old);
    assert.equal(await pending, undefined);
    assert.equal(f.rx.stats.recovered, 0);
    assert.equal(f.rx.groups.size, 0);
    assert.equal(f.rx.duplicate(f.frames[1]), true);
  }
});

test("late parity cannot revive a candidate that expired on the decrypt queue", async t => {
  const f = await setup(t);
  await f.warm();
  await f.send();
  for (const n of [1, 2, 4, 5, 6]) await f.receive(f.frames[n]);
  await f.rx.repair(f.events[0]);
  f.tick(601);
  await f.rx.repair(f.events[1]);
  assert.equal(f.rx.duplicate(f.candidates[0]), true);
  assert.equal(f.rx.stats.expired, 1);
  assert.equal(f.wins.length, 0);
});

test("the wrong room, sender, camera or missing timeline cannot seed a recovery", async t => {
  const f = await setup(t);
  await f.warm();
  await f.send();
  for (const name of [track(viewer, SLIDE_TRACK), track("dave", SLIDE_TRACK), track(sender, "chat"),
    {...f.timeline, namespace: ["room", "other", sender]}]) {
    await f.rx.repair({...f.events[0], track: name});
  }
  f.session.aliasToTrack.delete(12n);
  await f.rx.repair(f.events[0]);
  f.session.aliasToTrack.set(12n, f.timeline);
  f.session.aliasToTrack.set(11n, track(sender, "video-720p-h265-sframe"));
  await f.rx.repair(f.events[0]);
  assert.equal(f.rx.stats.parityReceived, 0);
  assert.equal(f.rx.groups.size, 0);
});

test("tampering with the equation fails independently from video authentication", async t => {
  const f = await setup(t);
  await f.warm();
  await f.send();
  for (const n of [1, 2, 4]) await f.receive(f.frames[n]);
  const envelope = f.events[0];
  const corrupt = Uint8Array.from(atob(envelope.records[0].data), ch => ch.charCodeAt(0));
  corrupt[97] ^= 1;
  await f.rx.repair({...envelope, records: [{T: 0, data: btoa(String.fromCharCode(...corrupt))}]});
  assert.equal(f.rx.stats.invalid, 1);
  assert.equal(f.candidates.length, 0);
  // Even a sender with the parity key cannot forge a valid video ciphertext.
  const body = equation(f.frames.slice(1, 5).map(frame => ({...frame,
    kid: decodeSFrameHeader(frame.payload).kid})), 4);
  body[140] ^= 1;
  const encrypted = await f.encryptor.fn(Uint8Array.of(0, ...body), 9n, 0n, false);
  await f.rx.repair({...envelope, groupId: 9n, records: [{T: 0, data: btoa(String.fromCharCode(...encrypted))}]});
  assert.equal(f.candidates.length, 1);
  await assert.rejects(f.receive(f.candidates[0]));
  assert.equal(f.wins.length, 0);
  assert.deepEqual(await f.receive(f.frames[3]), f.frames[3].plain);
});

test("the 8% credit includes Base64 and JSON, protecting the IDR under pressure", async t => {
  const f = await setup(t);
  f.tx.accepted = true;
  await f.send(1, 4);
  assert.equal(f.events.length, 0);
  assert.equal(f.tx.stats.budgetSkipped, 1);
  await f.warm();
  f.session.keyframeBusy = true;
  await f.send(1, 4);
  f.session.keyframeBusy = false;
  f.session.mediaSendOccupancy = 11 / 32;
  await f.send(5, 6);
  f.session.mediaSendOccupancy = 0;
  await f.send(7, 8);
  f.session.mediaSendOccupancy = 17 / 32;
  await f.send(9, 10);
  f.session.mediaSendOccupancy = 0;
  await f.send(11, 140, {length: 851});
  assert.equal(f.tx.stats.pressureSkipped, 3);
  assert.ok(f.tx.stats.overlappingSent > 1);
  assert.equal(f.tx.stats.parityBytes, f.events.reduce((n, event) => n + event.length, 0));
  assert.ok(f.tx.stats.parityBytes * 100 <= f.tx.stats.videoBytes * 8);
});

test("never span an IDR, source gap, key rotation or a new group", async t => {
  const f = await setup(t);
  await f.warm();
  await f.send(1, 3);
  await f.send(5, 6);
  await f.send(0, 2);
  await f.send(3, 4, {groupId: 10n});
  await f.send(5, 6, {groupId: 10n, encode: f.out.createStreamEncryptor(sender, "video")});
  assert.equal(f.events.length, 0);
});

test("close during encryption cannot queue a late parity stream", async t => {
  const f = await setup(t);
  await f.warm();
  await f.send(1, 3);
  const next = await f.frame(4);
  const pending = f.tx.source(next);
  f.tx.close();
  await pending;
  assert.equal(f.events.length, 0);
  assert.equal(f.tx.stats.invalid, 0);
  assert.equal(f.tx.stats.paritySent, 0);
});

test("two publishers with identical group and object numbers use independent camera playheads", async t => {
  const f = await setup(t);
  await f.warm();
  await f.send();
  const bob = "bob", camera = track(bob, video), timeline = track(bob, SLIDE_TRACK);
  f.session.aliasToTrack.set(22n, timeline);
  f.session.aliasToTrack.set(21n, camera);
  const tx = new SlidingFec({session: f.session, room, uid: bob, context: f.out, alias: 99n,
    encryptor: {fn: f.out.createStreamEncryptor(bob, SLIDE_KIND)}});
  t.after(() => tx.close());
  const encode = f.out.createStreamEncryptor(bob, "video");
  for (let i = 1n; i <= 3n; i++) await tx.source(await f.frame(0, {groupId: i, length: 16000, encode}));
  tx.accepted = true;
  const others = [];
  for (let i = 1; i <= 4; i++) {
    others[i] = {...await f.frame(i, {encode}), track: camera, clockOffsetUs: 180000n};
    await tx.source(others[i]);
  }
  const event = {...f.events[2], track: timeline};
  assert.equal(event.groupId, f.events[0].groupId);
  await f.rx.repair(event);
  await f.rx.repair(f.events[0]);
  for (const i of [1, 2, 4]) {
    await f.receive(others[i]);
    await f.receive(f.frames[i]);
  }
  assert.equal(f.candidates.length, 2);
  assert.deepEqual(f.candidates.map(ev => ev.schedule.presentAtUs), [540000n, 362300n]);
  assert.deepEqual(await f.receive(f.candidates[0]), others[3].plain);
  assert.deepEqual(await f.receive(f.candidates[1]), f.frames[3].plain);
  assert.equal(f.rx.stats.recovered, 2);
});

test("a frame authenticated before parity subscription cannot be submitted twice", async t => {
  const f = await setup(t);
  await f.warm();
  await f.send();
  f.session.aliasToTrack.delete(12n);
  await f.receive(f.frames[3]);
  f.session.aliasToTrack.set(12n, f.timeline);
  for (const n of [1, 2, 4]) await f.receive(f.frames[n]);
  await f.rx.repair(f.events[0]);
  assert.equal(f.candidates.length, 0);
  assert.equal(f.rx.stats.invalid, 0);
});

test("an unsubscribed publisher cannot return from an in-flight decrypt", async t => {
  const f = await setup(t);
  await f.warm();
  await f.send();
  const pending = f.rx.repair(f.events[0]);
  f.session.aliasToTrack.set(11n, {...f.camera});
  await pending;
  assert.equal(f.rx.groups.size, 0);
  assert.equal(f.rx.stats.parityReceived, 0);
});

test("expired or absent playhead offsets never fall back to a shared session clock", async t => {
  const f = await setup(t);
  await f.warm();
  await f.send();
  for (const n of [1, 2, 4]) await f.receive({...f.frames[n], clockOffsetUs: undefined});
  await f.rx.repair(f.events[0]);
  assert.equal(f.candidates.length, 0);
  f.tick(750);
  await f.rx.repair(f.events[1]);
  for (const n of [5, 6]) await f.receive(f.frames[n]);
  assert.equal(f.candidates.length, 0);
  assert.equal(f.rx.stats.invalid, 0);
});
