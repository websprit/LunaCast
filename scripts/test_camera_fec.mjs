import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { CameraFec, REPAIR_KIND } from "../web/camera_fec.js";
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

async function setup(t, pct = 15, start = true) {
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
  const encryptor = {fn: a.createStreamEncryptor(sender, REPAIR_KIND)};
  let sendCamera = a.createStreamEncryptor(sender, "video");
  const tx = new CameraFec({
    uid: sender, room, videoMode, pct, session, context: a, encryptor,
    advertise: async () => { announcements.push(sender); },
  });
  const rx = new CameraFec({
    uid: receiver, room, videoMode, pct, session, context: b,
    encryptor: {fn: b.createStreamEncryptor(receiver, REPAIR_KIND)},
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
  async function rotate() {
    await a.rotateRatchet();
    await b.rotateRatchet();
    encryptor.fn = a.createStreamEncryptor(sender, REPAIR_KIND);
    sendCamera = a.createStreamEncryptor(sender, "video");
  }
  return {tx, rx, frame, events, delivered, wins, send, receive, rotate, session, announcements, tracks};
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
  const {tx, send} = await setup(t);
  const {parity} = await send();
  const module = await loadLunaCastWasm(readFileSync(new URL("../web/lunacast_wasm.wasm", import.meta.url)));
  const client = module.createClient();
  t.after(() => client.close());
  client.publishTrack(ns(sender), tx.name, tx.alias);
  client.publishEventTimeline({trackAlias: tx.alias, groupId: parity.groupId, records: parity.records});
  const action = client.pollActions().find(act => act.type === "OpenUniDataStream");
  const payload = new TextDecoder().decode(action.data.slice(-tx.stats.parityBytes));
  assert.equal(payload, JSON.stringify(parity.records));
});
