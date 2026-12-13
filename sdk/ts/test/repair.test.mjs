import test from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { loadLunaCastWasm } from "../src/index.js";

test("Wasm repair ABI preserves the original ciphertext, location and targeted group number", async () => {
  const mod = await loadLunaCastWasm(await readFile(new URL("../../../web/lunacast_wasm.wasm", import.meta.url)));
  const pub = mod.createClient(), sub = mod.createClient();
  const track = {namespace: ["room", "netem", "alice"], name: "video-720p-sframe"};
  const gid = (1n << 62n) + 1n;
  try {
    for (const client of [pub, sub]) {
      client.onUniData(3n, client.startHandshake());
      client.pollActions();
      assert.deepEqual(client.pollEvents(), [{ type: "Connected" }]);
    }
    const pubSid = pub.publishTrack(track.namespace, track.name, 7n);
    const subSid = sub.subscribeTrack(track.namespace, track.name);
    pub.pollActions();
    sub.pollActions();
    pub.onBidiData(pubSid, Uint8Array.of(7, 1, 0)); // REQUEST_OK
    sub.onBidiData(subSid, Uint8Array.of(4, 2, 7, 0)); // SUBSCRIBE_OK
    assert.equal(pub.pollEvents()[0].type, "PublishAccepted");
    assert.equal(sub.pollEvents()[0].type, "SubscribeAccepted");
    const sid = sub.requestRepair(track.namespace, track.name, gid, 5n);
    const [fetch] = sub.pollActions();
    assert.equal(fetch.streamId, sid);
    assert.equal(fetch.fin, true);
    assert.equal(fetch.repair, true);
    // Remap the one-byte Request IDs as a relay would, since each
    // endpoint is a client and expects its peer to use odd IDs.
    assert.equal(fetch.data[2], 2);
    fetch.data[2] = 1;
    pub.onBidiData(1n, fetch.data, true);
    assert.deepEqual(pub.pollEvents(), [
      { type: "RepairRequested", streamId: 1n, track, groupId: gid, objectId: 5n },
    ]);
    const payload = new Uint8Array(1015).fill(0x75);
    assert.equal(pub.respondRepair(1n, 407877472n, payload), true);
    const [ok, wire] = pub.pollActions();
    assert.equal(ok.repair, true);
    assert.equal(wire.type, "OpenUniDataStream");
    assert.equal(wire.sendOrder, 75);
    assert.equal(wire.isVital, true);
    assert.equal(wire.data[1], 1);
    wire.data[1] = 2;
    sub.onUniData(7n, wire.data, true);
    assert.deepEqual(sub.pollEvents(), []);
    // Another publisher advances its own clock while Alice's FETCH is
    // in flight. The repaired frame must retain Alice's offset.
    const other = sub.subscribeTrack(["room", "netem", "bob"], track.name);
    sub.pollActions();
    sub.onBidiData(other, Uint8Array.of(4, 2, 8, 0));
    sub.pollEvents();
    for (const [trackAlias, nowLocalUs] of [[7n, 12n], [8n, 93000n]]) {
      sub.scheduleLocMeta({ trackAlias, groupId: 1n, subgroupId: 1n, objectId: 1n,
        props: Uint8Array.of(0x10, 35), nowLocalUs });
    }
    assert.equal(sub.clockOffsetUs(), 92965n);
    sub.onBidiData(sid, ok.data, false);
    assert.deepEqual(sub.pollEvents(), []);
    sub.onBidiData(sid, new Uint8Array(), ok.fin);
    assert.deepEqual(sub.pollEvents(), [{
      type: "RepairFrame", streamId: sid, track, groupId: gid, objectId: 5n,
      timestampUs: 407877472n, clockOffsetUs: -23n, payload,
    }]);
    assert.equal(sub.cancelRepair(sid), false);
    assert.equal(sub.updatePause(subSid, false, true, gid + 1n), true);
    const [update] = sub.pollActions();
    assert.equal(update.repair, undefined);
    assert.equal(update.data[2], 6);
    update.data[2] = 3;
    pub.onBidiData(pubSid, update.data);
    assert.deepEqual(pub.pollEvents(), [{
      type: "PublisherUpdateRequested", streamId: pubSid, paused: false, requestKeyframe: true, requestedGroup: gid + 1n,
    }]);
    assert.throws(() => sub.requestRepair(track.namespace, track.name, -1n, 5n), RangeError);
    assert.throws(() => sub.requestRepair(track.namespace, track.name, 1n << 64n, 5n), RangeError);
    assert.throws(() => sub.requestRepair(track.namespace, track.name, 2 ** 63, 5n), TypeError);
    assert.equal(sub.requestRepair(track.namespace, track.name, gid, 0n), null);
    assert.equal(sub.cancelRepair(sub.requestRepair(track.namespace, track.name, gid, 5n)), true);
  } finally {
    pub.close();
    sub.close();
  }
});
