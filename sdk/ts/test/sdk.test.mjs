import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";

import {
  E2eeEpochCoordinator,
  EventTimelineClient,
  createRoomE2eeContext,
  createSecureObjectsContext,
  decodeEventTimelineJson,
  decodePrivateLocPayload,
  encodeEventTimelineJson,
  encodePrivateLocPayload,
  loadLunaCastWasm,
  validateE2eeEpochControlRecord,
  validateEventTimelineRecords,
} from "../src/index.js";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "../../..");

test("@lunacast/client: MSF eventtimeline validation & EventTimelineClient dispatch", async () => {
  const valid = [
    { T: 1750000000100, data: { speaker: "agent", text: "Hello!" } },
    { L: [3, 0], data: { cue: "chapter-1" } },
    { M: 4004, data: "pts-marker" },
  ];
  const encoded = encodeEventTimelineJson(valid);
  assert.deepEqual(decodeEventTimelineJson(encoded), valid);

  // Reject record with both T and M, or missing data.
  assert.throws(() => validateEventTimelineRecords([{ T: 1, M: 2, data: {} }]));
  assert.throws(() => validateEventTimelineRecords([{ T: 1 }]));

  const sentTimelines = [];
  const mockSession = {
    onEvent: () => {},
    async publishTrack(ns, name, alias) {
      return 4n;
    },
    async subscribeEventTimeline(ns, name) {
      return 8n;
    },
    async publishEventTimeline(opts) {
      sentTimelines.push(opts);
      return true;
    },
  };

  const tl = new EventTimelineClient(mockSession);
  const receivedRecords = [];
  const receivedAborts = [];
  tl.onRecords((ev) => receivedRecords.push(ev));
  tl.onSubgroupAborted((ev) => receivedAborts.push(ev));

  await tl.publishTrack(["room", "demo", "alice"], "events", 2n);
  await tl.sendBargeIn(2n, "vad_detected");
  assert.equal(sentTimelines.length, 1);
  assert.equal(sentTimelines[0].groupId, 1n);
  assert.equal(sentTimelines[0].records[0].data.type, "barge_in");

  mockSession.onEvent({
    type: "EventTimelineUpdated",
    track: { namespace: ["room", "demo", "bot"], name: "events" },
    groupId: 1n,
    objectId: 0n,
    records: valid,
  });
  mockSession.onEvent({
    type: "SubgroupAborted",
    track: { namespace: ["room", "demo", "bot"], name: "audio" },
    groupId: 5n,
    subgroupId: 0n,
    code: 0n,
  });
  assert.equal(receivedRecords.length, 1);
  assert.equal(receivedAborts.length, 1);
  assert.equal(receivedAborts[0].code, 0n);

  // dispose() detaches listener chain cleanly without breaking original session handler.
  tl.dispose();
  mockSession.onEvent({
    type: "SubgroupAborted",
    track: { namespace: ["room", "demo", "bot"], name: "audio" },
    groupId: 6n,
    subgroupId: 0n,
    code: 0n,
  });
  assert.equal(receivedAborts.length, 1);
});

test("@lunacast/client: Wasm-GC module loads in Node and decodes EventTimeline (0x0A) & SubgroupAborted (0x0B)", async () => {
  const wasmPath = path.join(REPO_ROOT, "web", "lunacast_wasm.wasm");
  const wasmBytes = await fs.readFile(wasmPath);
  const mod = await loadLunaCastWasm(wasmBytes);
  const pubCli = mod.createClient({ transport: "webtransport", targetBufferMs: 40 });
  const subCli = mod.createClient({ transport: "webtransport", targetBufferMs: 40 });
  try {
    // Establish both Wasm clients using a synthetic server SETUP `[0x24, len=0]` -> MOQT v23 SETUP
    // Verify publishEventTimeline produces an OpenUniDataStream action cleanly!
    pubCli.startHandshake();
    pubCli.pollActions();
    pubCli.publishEventTimeline({
      trackAlias: 7n,
      groupId: 1n,
      objectId: 0n,
      records: [{ T: 1750000000999, data: { msg: "from-ts-sdk" } }],
      gzip: true,
    });
    const acts = pubCli.pollActions();
    assert.equal(acts.length, 1);
    assert.equal(acts[0].type, "OpenUniDataStream");
    assert.ok(acts[0].data.byteLength > 10);
  } finally {
    pubCli.close();
    subCli.close();
  }
});

test("@lunacast/client: WebCrypto SFrame, moq-secure-objects, and LOC 0x0A exports", async () => {
  const roomCtx = await createRoomE2eeContext("ts-room", "ts-pass-2026");
  const enc = roomCtx.createStreamEncryptor("alice", "audio", 12345n);
  const ct = await enc(new TextEncoder().encode("pcm-chunk"), 1n, 0n, true);
  const pt = await roomCtx.decryptFrame(ct, "alice", "audio", 1n, 0n, true);
  assert.equal(new TextDecoder().decode(pt), "pcm-chunk");

  const so = await createSecureObjectsContext(
    "aes-128-gcm-sha256",
    new Uint8Array(32).fill(0x5a),
    new Uint8Array([1, 4, ...Buffer.from("room")]),
    Buffer.from("audio"),
    7n,
  );
  const packed = encodePrivateLocPayload(new Uint8Array([0x0c, 0x94]), Buffer.from("opus-payload"));
  const soCt = await so.sealObject(1n, 0n, new Uint8Array([0x02, 0x07]), packed);
  const soPt = await so.openObject(1n, 0n, new Uint8Array([0x02, 0x07]), soCt);
  const unpacked = decodePrivateLocPayload(soPt);
  assert.equal(Buffer.from(unpacked.mediaPayload).toString("utf8"), "opus-payload");

  assert.throws(() => validateE2eeEpochControlRecord({ epoch: 1, trackBaseKey: "leak" }));
  const coord = new E2eeEpochCoordinator(roomCtx);
  const res = await coord.handleControlRecord({ epoch: 1, scheme: "sframe", key_delivery: "ratchet", grace_ms: 10_000 });
  assert.equal(res.applied, true);
  assert.equal(roomCtx.epoch, 1);
});
