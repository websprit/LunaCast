import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
import test from "node:test";
import {keyShardLayout} from "../web/camera_send.js";
import {createRoomE2eeContextFromRawSecret} from "../web/e2ee_crypto.js";
import {CameraKeyFec, KEY_KIND, KEY_TRACK} from "../web/key_fec.js";
import {loadLunaCastWasm, LunaCastSession} from "../web/lunacast_client.js";
import {VideoFrameOrder} from "../web/video_reorder.js";

const room = "netem", sender = "sender1", viewer = "sender2";
const video = "video-720p-sframe", alias = 7n;
const track = (name, uid = sender) => ({namespace: ["room", room, uid], name});
const props = new Uint8Array([10, 11]);

async function setup(t, name = video, adaptiveIdr = false) {
  const kind = adaptiveIdr ? "lc-idr-v2" : KEY_KIND;
  t.mock.timers.enable({apis: ["setTimeout"]});
  let now = 100;
  t.mock.method(performance, "now", () => now);
  const tick = ms => { now += ms; t.mock.timers.tick(ms); };
  const secret = crypto.getRandomValues(new Uint8Array(32));
  const a = await createRoomE2eeContextFromRawSecret(room, secret);
  const b = await createRoomE2eeContextFromRawSecret(room, secret);
  const encrypt = a.createStreamEncryptor(sender, "video");
  const encryptor = {fn: a.createStreamEncryptor(sender, kind)};
  const events = [], candidates = [], wins = [], submitted = [], schedules = [];
  const camera = track(name);
  const schedule = {kind: "RenderAt", presentAtUs: 240_000n, delayUs: 140_000n};
  const session = {
    transportKind: "webtransport", mediaSendOccupancy: 0, aliasToTrack: new Map([[alias, camera]]),
    async publishEventTimeline({trackAlias, groupId, records}, priority) {
      events.push({track: track("events-" + kind + "-sframe"), groupId, objectId: 0n, records: JSON.parse(records),
        length: records.length, trackAlias, priority});
      return true;
    },
    client: {scheduleLocMeta(args) {
      schedules.push(args);
      return {track: camera, isKeyframe: true, timestampUs: args.groupId * 40_000n, schedule};
    }},
  };
  const tx = new CameraKeyFec({adaptiveIdr, session, room, uid: sender, context: a, encryptor, alias: 3n});
  tx.accepted = true;
  const rx = new CameraKeyFec({adaptiveIdr, session, room, uid: viewer, context: b, alias: 3n,
    encryptor: {fn: b.createStreamEncryptor(viewer, kind)},
    deliver: ev => candidates.push(ev), onRecovered: info => wins.push(info)});
  const order = new VideoFrameOrder((ev, hidden) => submitted.push({ev, hidden}), () => {});
  t.after(() => { order.reset(); rx.close(); tx.close(); });

  async function frame(groupId = 2n, objectId = 0n, length = 3800) {
    const isKeyframe = !objectId;
    const plain = crypto.getRandomValues(new Uint8Array(length));
    const payload = await encrypt(plain, groupId, objectId, isKeyframe);
    return {plain, name, track: camera, groupId, subgroupId: objectId, objectId, isKeyframe,
      payload, timestampUs: groupId * 40_000n + objectId * 1000n, schedule};
  }
  async function warm(groupId = 1n) {
    for (let i = 1n; i <= 16n; i++) tx.source(await frame(groupId, i, 2000), 0);
  }
  async function protect() {
    await warm();
    const key = await frame();
    await tx.source(key, 2);
    assert.equal(events.length, 2);
    return key;
  }
  function prefix(key, missing, extra = 0, profile = 0) {
    const {count, size} = keyShardLayout(key.payload.length, profile);
    const bytes = key.payload.subarray(0, (count - missing) * size + extra);
    rx.prefix(alias, key.groupId, 0n, props, key.payload.length, bytes);
  }
  // Recovered bytes must take the same authenticated path as ordinary LOC frames.
  async function receive(ev) {
    if (rx.duplicate(ev)) return;
    const {kid, plaintext} = await b.decryptFrameWithMeta(
      ev.payload, sender, "video", ev.groupId, ev.objectId, ev.isKeyframe,
    );
    rx.authenticated(ev);
    order.push({...ev, payload: plaintext, sframeKid: kid});
    return plaintext;
  }
  return {tx, rx, tick, frame, warm, protect, prefix, receive, session, events, candidates,
    submitted, wins, schedules, schedule, encryptor};
}

test("two missing tail shards release a buffered delta before the original IDR arrives", async t => {
  const f = await setup(t);
  const key = await f.protect();
  const p1 = await f.frame(key.groupId, 1n, 800);
  await f.receive(p1);
  f.prefix(key, 2, 23);
  await f.rx.repair(f.events[1]);
  assert.deepEqual(f.candidates, []);
  assert.deepEqual(f.submitted, []);
  f.tick(50);
  await f.rx.repair(f.events[0]);
  assert.equal(f.candidates.length, 1);
  assert.equal(f.rx.stats.recovered, 0);
  assert.deepEqual(f.schedules, [{trackAlias: alias, groupId: 2n, subgroupId: 0n,
    objectId: 0n, props, nowLocalUs: 150_000n}]);
  const [candidate] = f.candidates;
  assert.equal(candidate.schedule, f.schedule);
  assert.deepEqual(candidate.payload, key.payload);
  assert.deepEqual(await f.receive(candidate), key.plain);
  assert.deepEqual(f.submitted.map(x => [x.ev.objectId, x.hidden]), [[0n, false], [1n, false]]);
  assert.equal(f.rx.stats.recovered, 1);
  assert.equal(f.wins[0].pts, Number(key.timestampUs));
  assert.equal(f.rx.slots.size, 0);
  f.tick(843);
  assert.equal(await f.receive(key), undefined);
  assert.equal(f.rx.stats.duplicates, 1);
  assert.equal(f.submitted.length, 2);
  const altered = key.payload.slice();
  altered[100] ^= 1;
  assert.equal(f.rx.duplicate({...key, payload: altered}), false);
});

test("Q alone can arrive first, but needs every preceding complete shard", async t => {
  const f = await setup(t, "video-720p-h265-sframe");
  const key = await f.protect();
  await f.rx.repair(f.events[1]);
  f.prefix(key, 2, -1);
  assert.equal(f.rx.stats.partial, 0);
  f.prefix(key, 1, -1);
  assert.equal(f.candidates.length, 0);
  f.prefix(key, 1);
  assert.equal(f.candidates.length, 1);
  assert.equal(f.candidates[0].track.name, key.name);
  assert.deepEqual(await f.receive(f.candidates[0]), key.plain);
  await f.rx.repair(f.events[0]);
  assert.equal(f.rx.stats.parityReceived, 2);
  assert.equal(f.rx.stats.partial, 1);
  assert.equal(f.rx.slots.size, 0);
});

test("the media stream parser exposes a partial Wasm LOC object and still reassembles the original", async t => {
  const module = await loadLunaCastWasm(readFileSync(new URL("../web/lunacast_wasm.wasm", import.meta.url)));
  const senderClient = module.createClient();
  t.after(() => senderClient.close());
  const f = await setup(t);
  const key = await f.protect();
  const {count, size} = keyShardLayout(key.payload.length);
  const cut = (count - 2) * size;
  const header = senderClient.encodeLocFrameHeader({
    trackAlias: alias, groupId: key.groupId, objectId: key.objectId, timestampUs: key.timestampUs,
    isKeyframe: true, priority: 0x20, payloadLen: key.payload.length, includeSubgroupHeader: true,
  });
  const viewerSession = new LunaCastSession();
  const originals = [];
  viewerSession.onEvent = ev => originals.push(ev);
  viewerSession.client = f.session.client;
  viewerSession.mediaTrackAliases.add(alias);
  viewerSession.keyFec = f.rx;
  for (const event of f.events) await f.rx.repair(event);
  viewerSession._handleUniChunk(3n, header, false);
  viewerSession._handleUniChunk(3n, key.payload.subarray(0, cut - 1), false);
  assert.equal(f.candidates.length, 0);
  viewerSession._handleUniChunk(3n, key.payload.subarray(cut - 1, cut), false);
  assert.equal(f.candidates.length, 1);
  assert.deepEqual(await f.receive(f.candidates[0]), key.plain);
  assert.equal(originals.length, 0);
  viewerSession._handleUniChunk(3n, key.payload.subarray(cut), true);
  assert.equal(originals.length, 1);
  assert.deepEqual(originals[0].payload, key.payload);
  assert.deepEqual(f.schedules[0].props, f.schedules[1].props);
  assert.ok(f.schedules[0].props.length > 0);
  assert.equal(await f.receive(originals[0]), undefined);
  assert.equal(f.rx.stats.duplicates, 1);
  assert.equal(viewerSession.rxUniFast.size, 0);
});

test("a verified original wins both before parity and while a candidate is queued", async t => {
  const f = await setup(t);
  const key = await f.protect();
  f.prefix(key, 1);
  assert.deepEqual(await f.receive(key), key.plain);
  await f.rx.repair(f.events[0]);
  await f.rx.repair(f.events[1]);
  assert.deepEqual(f.candidates, []);
  await f.warm(key.groupId);
  const next = await f.frame(3n);
  await f.tx.source(next, 1);
  f.prefix(next, 1);
  await f.rx.repair(f.events[2]);
  assert.equal(f.candidates.length, 1);
  assert.deepEqual(await f.receive(next), next.plain);
  assert.equal(await f.receive(f.candidates[0]), undefined);
  assert.equal(f.rx.stats.recovered, 0);
  assert.equal(f.rx.stats.duplicates, 0);
  assert.equal(f.submitted.length, 2);
});

test("corrupt repair ciphertext and forged video prefixes never bypass SFrame", async t => {
  const f = await setup(t);
  const key = await f.protect();
  const ev = f.events[0];
  const wire = Buffer.from(ev.records[0].data, "base64");
  wire[100] ^= 1;
  await f.rx.repair({...ev, records: [{T: 0, data: wire.toString("base64")}]});
  assert.equal(f.rx.stats.invalid, 1);
  assert.equal(f.rx.stats.parityReceived, 0);
  const altered = key.payload.slice();
  altered[100] ^= 1;
  f.prefix({...key, payload: altered}, 1);
  await f.rx.repair(ev);
  assert.equal(f.candidates.length, 1);
  await assert.rejects(f.receive(f.candidates[0]));
  assert.deepEqual(f.wins, []);
  assert.deepEqual(f.submitted, []);
  assert.deepEqual(await f.receive(key), key.plain);
  assert.equal(f.rx.stats.recovered, 0);
  assert.equal(f.rx.slots.size, 0);
});

test("partial final bytes must agree with the reconstructed tail", async t => {
  const f = await setup(t);
  const key = await f.protect();
  const {size, count} = keyShardLayout(key.payload.length);
  const altered = key.payload.slice();
  altered[(count - 1) * size + 4] ^= 1;
  f.prefix({...key, payload: altered}, 1, 10);
  await f.rx.repair(f.events[0]);
  assert.equal(f.rx.stats.invalid, 1);
  assert.equal(f.rx.slots.size, 0);
  assert.deepEqual(f.candidates, []);
  assert.deepEqual(await f.receive(key), key.plain);
});

test("only a matching room, camera alias and still-active subscription can deliver", async t => {
  const f = await setup(t);
  const key = await f.protect();
  for (const wrong of [track(KEY_TRACK, viewer), track("events-another"),
    {namespace: ["room", "other", sender], name: KEY_TRACK}]) {
    await f.rx.repair({...f.events[0], track: wrong});
  }
  assert.equal(f.rx.stats.parityReceived, 0);
  for (const wrong of [track("video-720p"), track(video, viewer),
    {namespace: ["room", "other", sender], name: video}]) {
    f.session.aliasToTrack.set(alias, wrong);
    f.prefix(key, 1);
  }
  assert.equal(f.rx.stats.partial, 0);
  f.session.aliasToTrack.set(alias, key.track);
  f.prefix(key, 1);
  f.session.aliasToTrack.delete(alias);
  await f.rx.repair(f.events[0]);
  f.session.aliasToTrack.set(alias, track(video)); // same name, new subscription
  await f.rx.repair(f.events[1]);
  assert.deepEqual(f.schedules, []);
  assert.deepEqual(f.candidates, []);
});

test("recheck the active camera alias when a candidate reaches the decrypt queue", async t => {
  const f = await setup(t);
  const key = await f.protect();
  f.prefix(key, 1);
  await f.rx.repair(f.events[0]);
  assert.equal(f.candidates.length, 1);
  f.session.aliasToTrack.set(alias, track(video));
  assert.equal(f.rx.duplicate(f.candidates[0]), true);
  assert.equal(f.rx.stats.recovered, 0);
});

test("late Q cannot make a queued candidate from an expired slot eligible again", async t => {
  const f = await setup(t);
  const key = await f.protect();
  f.prefix(key, 1);
  await f.rx.repair(f.events[0]);
  assert.equal(f.candidates.length, 1);
  f.tick(601);
  assert.equal(f.rx.stats.expired, 1);
  await f.rx.repair(f.events[1]);
  assert.equal(f.rx.duplicate(f.candidates[0]), true);
  assert.equal(f.rx.stats.recovered, 0);
});

test("expired prefixes, stale callbacks and mismatched playheads cannot submit an IDR", async t => {
  const f = await setup(t);
  const key = await f.protect();
  f.prefix(key, 1);
  f.tick(599);
  f.prefix(key, 1, 20);
  f.tick(1);
  assert.equal(f.rx.stats.expired, 1);
  await f.rx.repair(f.events[0]);
  assert.equal(f.candidates.length, 0);
  await f.warm(key.groupId);
  const next = await f.frame(3n);
  await f.tx.source(next, 1);
  f.prefix(next, 1);
  await f.rx.repair(f.events[2]);
  assert.equal(f.candidates.length, 1);
  f.tick(601);
  assert.equal(await f.receive(f.candidates[0]), undefined);
  assert.deepEqual(f.wins, []);
  f.session.client.scheduleLocMeta = () => ({track: key.track, isKeyframe: true, timestampUs: 1n});
  f.prefix(key, 1);
  await f.rx.repair(f.events[1]);
  assert.equal(f.candidates.length, 1);
  assert.deepEqual(await f.receive(key), key.plain);
});

test("only admitted SFrame camera bytes fund at most 8% serialized parity", async t => {
  const f = await setup(t);
  const start = await f.frame();
  await f.tx.source({...start, name: "video-720p"}, 2);
  assert.equal(f.tx.stats.videoBytes, 0);
  await f.tx.source(start, 2);
  assert.equal(f.tx.stats.budgetSkipped, 1);
  assert.deepEqual(f.events, []);
  for (let i = 3n; i < 33n; i++) {
    const key = await f.frame(i);
    await f.tx.source(key, 2);
    assert.ok(f.tx.stats.parityBytes * 100 <= f.tx.stats.videoBytes * 8);
  }
  assert.ok(f.events.length > 0 && f.events.length < 30);
  assert.equal(f.tx.stats.parityBytes, f.events.reduce((sum, e) => sum + e.length, 0));
  for (const e of f.events) {
    assert.equal(e.trackAlias, 3n);
    assert.ok(e.length <= 1200);
    assert.deepEqual(e.priority, {sendOrder: 40, isVital: false});
  }
});

test("check publication, stream occupancy and encryption delay before spending credit", async t => {
  const f = await setup(t);
  await f.warm();
  const key = await f.frame();
  f.tx.accepted = false;
  await f.tx.source(key, 2);
  assert.equal(f.events.length, 0);
  f.tx.accepted = true;
  f.session.mediaSendOccupancy = 17 / 32;
  await f.tx.source(key, 2);
  assert.equal(f.events.length, 0);
  f.session.mediaSendOccupancy = 13 / 32;
  await f.tx.source(await f.frame(3n), 2);
  assert.equal(f.events.length, 1);
  f.session.mediaSendOccupancy = 0;
  const pending = f.tx.source(await f.frame(4n), 2);
  f.tx.source(key, 2);
  f.tick(81);
  await pending;
  assert.equal(f.tx.stats.pressureSkipped, 4);
  assert.equal(f.tx.stats.paritySent, 1);
  assert.equal(f.tx.stats.protected, 1);
  assert.equal(f.tx.stats.invalid, 0);
});

test("bound unfinished groups and release timers and in-flight crypto on close", async t => {
  const f = await setup(t);
  const key = await f.protect();
  for (let groupId = 2n; groupId < 42n; groupId++) f.prefix({...key, groupId}, 1);
  assert.equal(f.rx.slots.size, 32);
  await f.warm(key.groupId);
  const send = f.tx.source(await f.frame(42n), 2);
  const read = f.rx.repair(f.events[0]);
  assert.equal(f.tx.sending, true);
  assert.equal(f.rx.reading, 1);
  f.rx.close();
  f.tx.close();
  await Promise.all([read, send]);
  f.tick(601);
  assert.equal(f.events.length, 2);
  assert.equal(f.rx.stats.expired, 0);
  assert.equal(f.rx.reading, 0);
  assert.equal(f.rx.slots.size, 0);
  assert.equal(f.rx.recent.size, 0);
  assert.deepEqual(f.candidates, []);
});

for (const profile of [1, 2, 3]) {
  test(`v2 profile ${profile} authenticates three lost tail shards before the original`, async t => {
    const f = await setup(t, "video-720p-h265-sframe", true);
    await f.warm();
    await f.warm();
    const key = await f.frame();
    await f.tx.source(key, 3, profile);
    assert.equal(f.events.length, 3);
    assert.ok(f.events.every(e => e.length <= 1200));
    assert.ok(f.tx.stats.parityBytes * 100 <= f.tx.stats.videoBytes * 8);
    f.prefix(key, 3, -1, profile);
    for (const ev of f.events.reverse()) await f.rx.repair(ev);
    assert.deepEqual(f.candidates, []);
    f.prefix(key, 3, 0, profile);
    assert.equal(f.candidates.length, 1);
    assert.deepEqual(await f.receive(f.candidates[0]), key.plain);
    assert.equal(f.rx.stats.recoveredThree, 1);
    assert.equal(await f.receive(key), undefined);
    assert.equal(f.rx.stats.duplicates, 1);
  });
}

test("v2 never mixes valid equations from distinct layouts or legacy tracks", async t => {
  const f = await setup(t, video, true);
  await f.warm();
  const key = await f.frame();
  await f.tx.source(key, 1, 1);
  await f.warm();
  await f.tx.source(key, 2, 2);
  f.prefix(key, 2, 0, 1);
  await f.rx.repair({...f.events[0], track: track(KEY_TRACK)});
  assert.equal(f.rx.stats.parityReceived, 0);
  await f.rx.repair(f.events[0]);
  await f.rx.repair(f.events[2]);
  assert.equal(f.rx.stats.invalid, 1);
  assert.deepEqual(f.candidates, []);
  assert.deepEqual(await f.receive(key), key.plain);
});

test("v2 validates the authenticated profile and equation before allocating a slot", async t => {
  const f = await setup(t, video, true);
  const key = await f.frame();
  const {size} = keyShardLayout(key.payload.length, 1);
  let groupId = 0n;
  for (const [profile, index] of [[0, 0], [4, 1], [1, 3], [2, 0]]) {
    const data = new Uint8Array(36 + size);
    new DataView(data.buffer).setUint16(32, key.payload.length);
    data[34] = profile * 2;
    data[35] = index;
    const wire = await f.encryptor.fn(data, ++groupId, 0n, false);
    await f.rx.repair({track: track("events-lc-idr-v2-sframe"), groupId, objectId: 0n,
      records: [{T: 0, data: Buffer.from(wire).toString("base64")}]});
  }
  assert.equal(f.rx.stats.invalid, 4);
  assert.equal(f.rx.stats.parityReceived, 0);
  assert.equal(f.rx.slots.size, 0);
});

test("v2 checks occupancy between equation writes and never spends projected credit twice", async t => {
  const f = await setup(t, video, true);
  const key = await f.frame();
  const first = f.tx.available(key.payload.length);
  assert.equal(first, f.tx.available(key.payload.length));
  assert.equal(f.tx.credit, 0);
  await f.warm();
  await f.warm();
  const publish = f.session.publishEventTimeline;
  f.session.publishEventTimeline = async (...args) => {
    const ok = await publish(...args);
    f.session.mediaSendOccupancy = 16 / 32;
    return ok;
  };
  await f.tx.source(key, 3, 1);
  assert.equal(f.events.length, 2);
  assert.equal(f.tx.stats.pressureSkipped, 1);
  assert.equal(f.tx.stats.thirdSent, 0);
  assert.equal(f.tx.credit, (3600 - f.tx.stats.parityBytes) * 100);
});
