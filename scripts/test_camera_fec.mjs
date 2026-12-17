import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { CameraFec, repairKind, REPAIR_KIND } from "../web/camera_fec.js";
import { createRoomE2eeContextFromRawSecret } from "../web/e2ee_crypto.js";
import { loadLunaCastWasm } from "../web/lunacast_wasm.js";

const room = "netem";
const videoMode = "single720";
const sender = "sender1";
const receiver = "sender2";
const camera = "video-720p-sframe";
const ns = uid => ["room", room, uid];
const track = (uid, name) => ({namespace: ns(uid), name});
const catalog = (uid, name) => [
  {namespace: ns(uid).join("/"), name, packaging: "eventtimeline"},
  {namespace: ns(uid).join("/"), name: camera},
  {namespace: ns(uid).join("/"), name: "audio-sframe"},
];

async function setup(t, pct = 15, start = true, windowSize = 0) {
  const secret = crypto.getRandomValues(new Uint8Array(32));
  const a = await createRoomE2eeContextFromRawSecret(room, secret);
  const b = await createRoomE2eeContextFromRawSecret(room, secret);
  const events = [], delivered = [], wins = [], announcements = [];
  const session = {
    transportKind: "webtransport", targetBufferMs: 240,
    mediaSendOccupancy: 0, clockOffsetUs: () => 0n,
    async publishEventTimeline({trackAlias, groupId, records}) {
      assert.equal(trackAlias, tx.alias);
      events.push({track: track(sender, tx.name), groupId, objectId: 0n, records: JSON.parse(records)});
      return true;
    },
  };
  const kind = repairKind(windowSize);
  const encryptor = {fn: a.createStreamEncryptor(sender, kind)};
  let sendCamera = a.createStreamEncryptor(sender, "video");
  const tx = new CameraFec({
    uid: sender, room, videoMode, pct, session, context: a, encryptor, windowSize,
    advertise: async () => { announcements.push(sender); },
  });
  const rx = new CameraFec({
    uid: receiver, room, videoMode, pct, session, context: b, windowSize,
    encryptor: {fn: b.createStreamEncryptor(receiver, kind)},
    deliver: ev => delivered.push(ev), onRecovered: detail => wins.push(detail),
    advertise: async () => { announcements.push(receiver); },
  });
  t.after(() => { tx.reset(); rx.reset(); });
  const tracks = [...catalog(receiver, rx.name), ...catalog(sender, tx.name)];
  if (start) {
    for (const fec of [tx, rx]) {
      fec.accepted("audio");
      fec.accepted("video");
      fec.authenticated({track: track(fec.peer, "audio-sframe")});
      fec.authenticated({track: track(fec.peer, camera)});
      fec.catalog(tracks);
      assert.equal(fec.stats.ready, true);
    }
  }
  async function frame(groupId, objectId, size) {
    const isKeyframe = !objectId;
    const timestampUs = 40000n * groupId + 1000n * objectId;
    const plain = new Uint8Array(size).fill(Number(groupId + objectId));
    const payload = await sendCamera(plain, groupId, objectId, isKeyframe);
    return {track: track(sender, camera), groupId, objectId, isKeyframe, timestampUs, payload};
  }
  async function send(groupId = 2n) {
    // Real encrypted camera frames earn the limited budget before the IDR.
    for (let i = 2n; i < 14n; i++) await tx.source(await frame(groupId - 1n, i, 2000));
    const key = await frame(groupId, 0n, 2100);
    const delta = await frame(groupId, 1n, 600);
    await tx.source(key);
    await tx.source(delta);
    return {key, delta, parity: events.at(-1)};
  }
  async function receive(ev) {
    if (rx.holdOriginal(ev) || rx.duplicate(ev)) return;
    const {kid, plaintext} = await b.decryptFrameWithMeta(
      ev.payload, sender, "video", ev.groupId, ev.objectId, ev.isKeyframe,
    );
    rx.authenticated(ev, kid);
    return plaintext;
  }
  async function sendWindow(groupId, sizes = [6000, 300, 700, 650, 550, 850], first = 0n) {
    const frames = [];
    for (const size of sizes) {
      const obj = await frame(groupId, first + BigInt(frames.length), size);
      frames.push(obj);
      await tx.source(obj);
      assert.ok(tx.stats.parityBytes * 100 <= tx.stats.videoBytes * pct);
    }
    return frames;
  }
  async function rotate() {
    await a.rotateRatchet();
    await b.rotateRatchet();
    encryptor.fn = a.createStreamEncryptor(sender, kind);
    sendCamera = a.createStreamEncryptor(sender, "video");
  }
  return {tx, rx, frame, events, delivered, wins, send, sendWindow, receive, rotate, session, announcements, tracks};
}

test("repair signaling waits for both server ACKs and both authenticated peer media tracks", async t => {
  const {tx, rx, tracks, announcements} = await setup(t, 25, false);
  tx.catalog(tracks);
  tx.accepted("video");
  tx.accepted("eventtimeline");
  tx.authenticated({track: track(receiver, "audio-stereo-sframe")});
  tx.authenticated({track: track(receiver, camera)});
  assert.deepEqual(announcements, []);
  assert.equal(tx.stats.ready, false);
  tx.accepted("audio");
  tx.accepted("video");
  assert.deepEqual(announcements, [sender]);
  tx.catalog(catalog(receiver, rx.name));
  assert.equal(tx.stats.ready, false);
  rx.accepted("audio");
  rx.accepted("video");
  rx.authenticated({track: track(sender, camera)});
  rx.authenticated({track: track("other", "audio-sframe")});
  rx.authenticated({track: track(sender, "audio")});
  assert.deepEqual(announcements, [sender]);
  rx.authenticated({track: track(sender, "audio-sframe")});
  rx.authenticated({track: track(sender, "audio-sframe")});
  assert.deepEqual(announcements, [sender, receiver]);
  for (const fec of [tx, rx]) {
    assert.equal(fec.stats.ready, false);
    fec.catalog(tracks);
    assert.equal(fec.stats.ready, true);
  }
});

test("FEC is restricted to paired encrypted single-camera WebTransport tests", async t => {
  const {tx, session, send, events} = await setup(t);
  const opts = {room, videoMode, uid: sender, pct: 15, context: {}, encryptor: {}, session, advertise: async () => {}};
  for (const changes of [
    {room: "other"}, {videoMode: "720p"}, {uid: "viewer"}, {context: null},
    {pct: 26}, {pct: 0}, {pct: 8.5}, {session: {transportKind: "ws"}}, {advertise: null},
  ]) assert.throws(() => new CameraFec({...opts, ...changes}));
  for (const tracks of [
    [], catalog(receiver, tx.name + "-v2"), catalog("viewer", tx.name), [catalog(receiver, tx.name)[0]],
  ]) {
    tx.catalog([...catalog(sender, tx.name), ...tracks]);
    assert.equal(tx.stats.ready, false);
    await send();
  }
  assert.equal(events.length, 0);
  assert.equal(tx.stats.videoBytes, 0);
});

test("one equation repairs either ciphertext, in either arrival order, with normal SFrame verification", async t => {
  const {rx, send, receive, delivered, wins} = await setup(t);
  for (const [group, missing] of [[2n, "key"], [4n, "delta"]]) {
    const {key, delta, parity} = await send(group);
    const expected = missing === "key" ? key : delta;
    const known = missing === "key" ? delta : key;
    if (missing === "key") await rx.repair(parity);
    await receive(known);
    if (missing === "delta") await rx.repair(parity);
    const recovered = delivered.shift();
    assert.equal(recovered.recovered, true);
    assert.equal(recovered.groupId, expected.groupId);
    assert.equal(recovered.objectId, expected.objectId);
    assert.equal(recovered.timestampUs, expected.timestampUs);
    assert.deepEqual(recovered.payload, expected.payload);
    assert.equal(wins.length, 0);
    assert.ok(await receive(recovered));
    assert.equal(wins.shift().pts, Number(expected.timestampUs));
    assert.equal(await receive(expected), undefined);
    const corrupt = expected.payload.slice();
    corrupt[corrupt.length - 1] ^= 1;
    await assert.rejects(() => receive({...expected, payload: corrupt}));
    await assert.rejects(() => receive(known));
  }
  assert.equal(rx.stats.duplicates, 2);
  assert.equal(rx.stats.recoveredDelta, 1);
  assert.equal(rx.stats.recoveredKey, 1);
});

test("repair authentication rejects altered metadata, replay, foreign ciphertext and invalid records", async t => {
  const {rx, send, receive, delivered} = await setup(t);
  const {key, delta, parity} = await send();
  await receive(delta);
  const data = parity.records[0].data;
  const wire = Uint8Array.from(atob(data), c => c.charCodeAt(0));
  wire[wire.length - 1] ^= 1;
  for (const bad of [
    {...parity, groupId: parity.groupId + 1n},
    {...parity, records: [{T: 0, data: btoa(String.fromCharCode(...wire))}]},
    {...parity, objectId: 7n},
    {...parity, records: [{T: 0, data: "A".repeat(25000)}]},
    {...parity, records: [{T: 0, data: btoa(String.fromCharCode(...key.payload))}]},
  ]) await rx.repair(bad);
  assert.equal(rx.stats.invalid, 5);
  assert.equal(delivered.length, 0);
  await rx.repair(parity);
  assert.equal(delivered.length, 1);
  await rx.repair(parity);
  assert.equal(rx.stats.invalid, 6);
  assert.equal(delivered.length, 1);
});

test("a late repair cannot replace originals or bypass replay protection, including across key rotation", async t => {
  const {rx, send, receive, rotate, delivered} = await setup(t);
  const first = await send();
  await receive(first.key);
  await receive(first.delta);
  await rx.repair(first.parity);
  assert.equal(rx.stats.late, 1);
  assert.equal(delivered.length, 0);
  await rotate();
  const second = await send(4n);
  await receive(second.delta);
  await rx.repair(second.parity);
  assert.ok(await receive(delivered.shift()));
  assert.equal(rx.stats.recoveredKey, 1);
  assert.equal(rx.stats.invalid, 0);
  await assert.rejects(() => receive(first.key));
});

test("explicit erasure hook releases the delayed original and skips it only after successful repair", async t => {
  const {rx, send, receive, delivered} = await setup(t);
  const {key, delta, parity} = await send();
  rx.holdForTest("key");
  await receive(key);
  assert.equal(rx.stats.held, 1);
  await receive(delta);
  await rx.repair(parity);
  await receive(delivered.shift());
  assert.equal(rx.stats.heldRecovered, 1);
  const original = delivered.shift();
  assert.equal(original.released, true);
  assert.equal(await receive(original), undefined);
  assert.equal(rx.stats.duplicates, 1);
  assert.equal(rx.stats.originals, 2);
});

test("insufficient credit, critical pressure, oversize sources and KID changes skip parity", async t => {
  const {tx, send, events, frame, rotate, session} = await setup(t, 5);
  await send();
  assert.equal(tx.stats.budgetSkipped, 1);
  session.mediaSendOccupancy = 1;
  await send(4n);
  session.mediaSendOccupancy = 0;
  assert.equal(tx.stats.busySkipped, 1);
  await tx.source(await frame(6n, 0n, 20000));
  await tx.source(await frame(6n, 1n, 100));
  await tx.source(await frame(8n, 0n, 2100));
  await rotate();
  await tx.source(await frame(8n, 1n, 600));
  assert.equal(events.length, 0);
  for (let i = 10n; i <= 22n; i += 2n) {
    await send(i);
    assert.ok(tx.stats.parityBytes * 100 <= tx.stats.videoBytes * 5);
  }
  assert.ok(events.length > 1);
  assert.equal(tx.stats.parityBytes, events.reduce((acc, e) => acc + JSON.stringify(e.records).length, 0));
  assert.ok(tx.stats.parityBytes > tx.stats.payloadBytes);
});

test("authenticated repair state expires and cannot grow beyond eight groups", async t => {
  const {rx, frame, receive} = await setup(t);
  for (let i = 1n; i <= 10n; i++) await receive(await frame(i, 0n, 100));
  assert.equal(rx.groups.size, 8);
  assert.equal(rx.stats.expired, 2);
  const later = performance.now() + 2100;
  t.mock.method(performance, "now", () => later);
  assert.equal(rx.group(10n, false), undefined);
  assert.equal(rx.groups.size, 0);
});

test("repair budget counts exactly the MSF event payload encoded by the Wasm SDK", async t => {
  const module = await loadLunaCastWasm(readFileSync(new URL("../web/lunacast_wasm.wasm", import.meta.url)));
  for (const width of [0, 4]) {
    const {tx, send, sendWindow, events} = await setup(t, 25, true, width);
    if (width) await sendWindow(100n);
    else await send();
    assert.equal(events.length, 1);
    const parity = events[0];
    const client = module.createClient();
    t.after(() => client.close());
    client.publishTrack(ns(sender), tx.name, tx.alias);
    client.publishEventTimeline({trackAlias: tx.alias, groupId: parity.groupId, records: parity.records});
    const action = client.pollActions().find(act => act.type === "OpenUniDataStream");
    const payload = new TextDecoder().decode(action.data.slice(-tx.stats.parityBytes));
    assert.equal(payload, JSON.stringify(parity.records));
  }
});

test("the four-delta profile requires matching track names, budgets and SFrame domains", async t => {
  const {rx, tx, tracks} = await setup(t, 25, true, 4);
  assert.equal(repairKind(), REPAIR_KIND);
  assert.notEqual(tx.kind, REPAIR_KIND);
  assert.equal(tx.name, "events-lc-fec-v2-w4-25-sframe");
  for (const size of [-1, 2, 2.5, 5, "4", null]) assert.throws(() => repairKind(size), RangeError);
  for (const target of ["key", "delta", "p6"]) assert.throws(() => rx.holdForTest(target));
  const legacy = await setup(t, 25);
  assert.throws(() => legacy.rx.holdForTest("p5"));
  for (const name of [legacy.tx.name, "events-lc-fec-v2-w4-15"]) {
    rx.catalog([...catalog(sender, name), ...catalog(receiver, rx.name)]);
    assert.equal(rx.stats.ready, false);
  }
  rx.catalog(tracks);
  assert.equal(rx.stats.ready, true);
  await rx.repair((await legacy.send()).parity);
  assert.equal(rx.stats.parityReceived, 0);
});

test("a held P5 recovers the exact authenticated ciphertext and ignores its late original", async t => {
  const {rx, receive, sendWindow, events, delivered, wins} = await setup(t, 25, true, 4);
  const group = 1234n;
  const frames = await sendWindow(group, [4400, 650, 476, 706, 971, 1015]);
  assert.equal(events.length, 1);
  rx.holdForTest("p5");
  for (const item of frames) await receive(item);
  assert.equal(rx.stats.held, 1);
  assert.equal(delivered.length, 0);
  await rx.repair(events[0]);
  assert.equal(delivered.length, 1);
  const recovered = delivered.shift();
  assert.equal(recovered.recovered, true);
  assert.equal(recovered.groupId, group);
  assert.equal(recovered.objectId, 5n);
  assert.equal(recovered.subgroupId, 5n);
  assert.equal(recovered.timestampUs, frames[5].timestampUs);
  assert.equal(recovered.isKeyframe, false);
  assert.deepEqual(recovered.payload, frames[5].payload);
  assert.equal(rx.stats.recoveredP5, 0);
  assert.ok(await receive(recovered));
  assert.equal(rx.stats.recoveredP5, 1);
  assert.equal(rx.stats.heldRecovered, 1);
  assert.equal(rx.stats.recoveredDelta, 1);
  assert.equal(wins[0].group, Number(group));
  assert.equal(wins[0].object, 5);
  assert.equal(await receive(delivered.shift()), undefined);
  assert.equal(rx.stats.duplicates, 1);
  assert.equal(rx.stats.invalid, 0);
  const corrupt = frames[5].payload.slice();
  corrupt[corrupt.length - 1] ^= 1;
  await assert.rejects(() => receive({...frames[5], payload: corrupt}));
});

test("successive event groups restore reordered windows in one GOP, never two erasures at once", async t => {
  const {tx, rx, sendWindow, events, receive, delivered, tracks} = await setup(t, 25, true, 4);
  const frames = await sendWindow(100n, [10000, 300, 400, 700, 600, 900, 550, 890, 650, 600]);
  assert.deepEqual(events.map(e => e.groupId), [1n, 2n]);
  await rx.repair(events[1]);
  await rx.repair(events[0]);
  for (const index of [3, 4, 6, 9]) await receive(frames[index]);
  assert.equal(delivered.length, 0);
  for (const [known, missing] of [[8, 7], [5, 2]]) {
    await receive(frames[known]);
    const ev = delivered.shift();
    assert.equal(ev.groupId, 100n);
    assert.equal(ev.objectId, BigInt(missing));
    assert.deepEqual(ev.payload, frames[missing].payload);
    assert.ok(await receive(ev));
  }
  assert.equal(rx.stats.recoveredDelta, 2);
  assert.equal(rx.stats.invalid, 0);
  assert.equal(rx.groups.get(100n).equations.size, 0);
  tx.catalog([]);
  tx.catalog(tracks);
  await sendWindow(101n);
  assert.ok(events[2].groupId > events[1].groupId);
  await rx.repair(events[0]);
  assert.equal(rx.stats.invalid, 1);
  await rx.repair({...events[2], groupId: events[2].groupId + 1n});
  assert.equal(rx.stats.invalid, 2);
  assert.equal(delivered.length, 0);
});

test("windows slide past an object gap, a key rotation, stale timestamps and a critical backlog", async t => {
  const {rx, tx, session, sendWindow, events, frame, rotate, receive, delivered} = await setup(t, 25, true, 4);
  await sendWindow(123n, [15000, 450, 500, 550, 600]); // missing P5
  await sendWindow(123n, [400, 500, 700], 6n);
  await rotate();
  await sendWindow(123n, [550, 600, 650], 9n);
  const late = await frame(123n, 12n, 600);
  await tx.source({...late, timestampUs: late.timestampUs + 320000n});
  assert.equal(events.length, 0);
  session.mediaSendOccupancy = 17 / 32;
  const frames = await sendWindow(123n, [550, 550, 650, 700], 13n);
  assert.equal(tx.stats.busySkipped, 1);
  assert.equal(events.length, 0);
  session.mediaSendOccupancy = 0;
  const [p17] = await sendWindow(123n, [600], 17n);
  assert.equal(events.length, 1);
  await rx.repair(events[0]);
  for (const ev of [frames[1], frames[2], p17]) await receive(ev);
  assert.equal(delivered[0].objectId, 16n);
  assert.deepEqual(delivered[0].payload, frames[3].payload);
  assert.ok(await receive(delivered.shift()));
});

test("busy pressure halves the maximum parity cadence and only full serialized events spend credit", async t => {
  const {tx, session, sendWindow, events} = await setup(t, 25, true, 4);
  session.mediaSendOccupancy = 11 / 32;
  await sendWindow(3n, [12000, 500, ...Array(12).fill(450)]);
  assert.equal(tx.stats.pressureSkipped, 4);
  assert.equal(events.length, 2);
  session.mediaSendOccupancy = 0;
  await sendWindow(3n, Array(4).fill(400), 14n);
  assert.equal(events.length, 3);
  assert.equal(tx.stats.parityBytes, events.reduce((n, e) => n + JSON.stringify(e.records).length, 0));
  const low = await setup(t, 25, true, 4);
  await low.sendWindow(3n, [50, 50, 500, 500, 500, 500]);
  assert.equal(low.events.length, 0);
  assert.equal(low.tx.stats.budgetSkipped, 1);
  await low.sendWindow(3n, Array(8).fill(500), 6n);
  assert.ok(low.events.length > 0);
  assert.equal(low.events[0].groupId, 1n);
});

test("long groups cap original and equation storage, new tracks clear pending parity", async t => {
  const {tx, rx, sendWindow, receive, events} = await setup(t, 25, true, 4);
  const frames = await sendWindow(4n, [16000, 800, ...Array(60).fill(100)]);
  assert.ok(events.length > 12);
  for (const ev of events) await rx.repair(ev);
  assert.equal(rx.groups.get(4n).equations.size, 12);
  for (const f of frames) await receive(f);
  assert.equal(rx.groups.get(4n).originals.size, 48);
  tx.catalog([]);
  rx.catalog([]);
  assert.equal(tx.window.length, 0);
  assert.equal(rx.groups.size, 0);
});

test("a repaired tail delta still deduplicates its original after the GOP expires", async t => {
  const {rx, sendWindow, events, receive, delivered} = await setup(t, 25, true, 4);
  let now = 0;
  t.mock.method(performance, "now", () => now);
  const frames = await sendWindow(12n);
  await receive(frames[2]);
  now = 1980;
  await receive(frames[3]);
  await receive(frames[4]);
  await rx.repair(events[0]);
  assert.equal(delivered.length, 1);
  await receive(delivered.shift());
  now = 2060;
  assert.equal(rx.group(12n, false), undefined);
  assert.equal(await receive(frames[5]), undefined);
  assert.equal(rx.stats.duplicates, 1);
  const changed = frames[5].payload.slice();
  changed[changed.length - 1] ^= 1;
  await assert.rejects(() => receive({...frames[5], payload: changed}));
  now = 4000;
  assert.equal(rx.duplicate(frames[5]), false);
});
