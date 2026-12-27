#!/usr/bin/env node
// Verifies the zero-server Wasm-GC Interactive Playground loopback stack
// (`web/playground_loopback.js` + real `web/lunacast_wasm.wasm` + `web/e2ee_crypto.js`).

import test from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";
import {
  PlaygroundSandbox,
  encodeVi64,
  decodeVi64,
} from "../web/playground_loopback.js";
import {
  DICT,
  SUPPORTED_LANGS,
  createTranslator,
  detectInitialLang,
  normalizeLang,
} from "../web/playground_i18n.js";

const here = dirname(fileURLToPath(import.meta.url));
const wasmPath = join(here, "..", "web", "lunacast_wasm.wasm");
const playgroundHtmlPath = join(here, "..", "web", "playground.html");

test("MOQT draft-23 vi64 varint round-trip across boundary sizes", () => {
  for (const v of [0n, 1n, 0x7fn, 0x80n, 0x2f00n, 0x3fffn, 0x4000n, 0x1fffffn, 0x0fffffffn]) {
    const enc = encodeVi64(v);
    const dec = decodeVi64(enc, 0);
    assert.ok(dec, `failed to decode ${v}`);
    assert.equal(dec.value, v);
    assert.equal(dec.nextOff, enc.length);
  }
});

test("PlaygroundSandbox exercises real Wasm-GC MOQT, LOC-05, MSF, SFrame E2EE, EventTimeline and Barge-In", async () => {
  const wasmBytes = await readFile(wasmPath);
  const sandbox = new PlaygroundSandbox({ roomId: "ci-playground", publisherUid: "alice" });
  try {
    // 1. Handshake + MSF Room Catalog decoded by real Wasm-GC `msf` package
    const boot = await sandbox.init(wasmBytes);
    assert.equal(boot.handshakeComplete, true);
    assert.equal(boot.catalogCount, 3);
    assert.equal(sandbox.catalogTracks.length, 3);
    assert.equal(sandbox.catalogTracks[0].name, "video-720p");

    // 2. Cleartext LOC-05 video keyframe + delta frame + congestion shedding
    const kf = await sandbox.sendVideoFrame({ isKeyframe: true, label: "IDR-frame-1" });
    assert.equal(kf.events.length, 1);
    assert.equal(kf.events[0].type, "MediaFrame");
    assert.equal(kf.events[0].isKeyframe, true);
    assert.equal(kf.events[0].decryptedText, "IDR-frame-1");

    const shed = await sandbox.sendVideoFrame({ isKeyframe: false, dropIfDelta: true });
    assert.equal(shed.dropped, true);
    assert.equal(shed.events.length, 0);
    assert.equal(sandbox.stats.droppedDeltaFrames, 1);

    // 3. Cleartext LOC-05 audio frame with RFC 6464 dBov audio level
    const aud = await sandbox.sendAudioFrame({ dbov: 14, label: "OPUS-active" });
    assert.equal(aud.wireDbov, 14);
    assert.equal(aud.events.length, 1);
    assert.equal(aud.events[0].audioLevelDbov, 14);
    assert.equal(aud.events[0].decryptedText, "OPUS-active");

    // 4. Enable RFC 9605 SFrame E2EE -> re-publishes MSF catalog with encryptionScheme="sframe"
    const e2eeState = await sandbox.setE2eeEnabled(true, "playground-secret-key");
    assert.equal(e2eeState.enabled, true);
    assert.equal(e2eeState.epoch, 0);
    assert.match(e2eeState.fingerprintHex, /^[0-9a-f]{8}$/);
    assert.equal(sandbox.catalogTracks[0].encryptionScheme, "sframe");

    // E2EE video decrypts cleanly and omits cleartext audio dBov in E2EE privacy mode
    const encVid = await sandbox.sendVideoFrame({ isKeyframe: true, label: "E2EE-IDR-1" });
    assert.equal(encVid.events.length, 1);
    assert.equal(encVid.events[0].e2eeError, null);
    assert.equal(encVid.events[0].decryptedText, "E2EE-IDR-1");
    assert.ok(encVid.events[0].sframeHeader);

    const encAud = await sandbox.sendAudioFrame({ dbov: 12, label: "E2EE-OPUS" });
    assert.equal(encAud.wireDbov, null);
    assert.equal(encAud.events[0].audioLevelDbov, null);
    assert.equal(encAud.events[0].decryptedText, "E2EE-OPUS");

    // 5. Simulate Replay Attack -> rejected by 128-frame anti-replay bitmap
    const replayEvs = await sandbox.simulateReplayAttack();
    assert.equal(replayEvs.length, 1);
    assert.match(replayEvs[0].e2eeError, /replay/i);
    assert.equal(sandbox.stats.replayRejected, 1);

    // 6. Simulate Tampered Ciphertext -> rejected by AES-GCM tag verification
    const tamperRes = await sandbox.sendVideoFrame({ isKeyframe: false, tamperBit: true });
    assert.equal(tamperRes.events.length, 1);
    assert.ok(tamperRes.events[0].e2eeError);
    assert.equal(sandbox.stats.tamperRejected, 1);

    // 7. Forward-secrecy HKDF Epoch Ratchet + zero-knowledge EventTimeline notice
    const fpBefore = sandbox.getE2eeState().fingerprintHex;
    const rotated = await sandbox.rotateEpoch();
    assert.equal(rotated.epoch, 1);
    assert.notEqual(rotated.fingerprintHex, fpBefore);
    assert.equal(sandbox.stats.eventsRx, 1);

    // Frames after epoch rotation still encrypt & decrypt cleanly
    const postRot = await sandbox.sendVideoFrame({ isKeyframe: true, label: "E2EE-EPOCH-1" });
    assert.equal(postRot.events[0].e2eeError, null);
    assert.equal(postRot.events[0].decryptedText, "E2EE-EPOCH-1");

    // 7b. Post-compromise passphrase rotation (epoch 1 -> 2)
    const pcs = await sandbox.rotatePassphrase("rotated-pcs-passphrase");
    assert.equal(pcs.epoch, 2);
    assert.notEqual(pcs.fingerprintHex, rotated.fingerprintHex);
    const postPcs = await sandbox.sendVideoFrame({ isKeyframe: true, label: "E2EE-EPOCH-2" });
    assert.equal(postPcs.events[0].e2eeError, null);
    assert.equal(postPcs.events[0].decryptedText, "E2EE-EPOCH-2");

    // 8. Custom AI Agent EventTimeline message
    const evRes = await sandbox.sendEventTimeline({
      role: "assistant",
      text: "Hello from LunaCast Wasm-GC",
      latency_ms: 18,
    });
    assert.equal(evRes.events.length, 1);
    assert.equal(evRes.events[0].type, "EventTimelineUpdated");
    assert.equal(evRes.events[0].records[0].data.role, "assistant");

    // 9. AI Barge-In RESET_STREAM -> real Wasm `SubgroupAborted` event
    const barge = await sandbox.triggerBargeInReset();
    assert.equal(barge.events.length, 1);
    assert.equal(barge.events[0].type, "SubgroupAborted");
    assert.equal(barge.events[0].code, 0x10n);
    assert.equal(sandbox.stats.subgroupsAborted, 1);

    // 10. MSF draft-02 interactive Catalog ops: delta add, GZIP 0x78=1 snapshot, strict validator reject, delta remove
    const added = await sandbox.pushCatalogDeltaAddSimulcast();
    assert.equal(added.added, true);
    assert.equal(sandbox.catalogTracks.length, 4);
    assert.ok(sandbox.catalogTracks.some((t) => t.name === "video-1080p"));

    const gz = await sandbox.pushGzipCatalogSnapshot();
    assert.equal(gz.ok, true);
    assert.ok(gz.gzipBytes < gz.rawBytes, `Expected GZIP shrinkage: ${gz.rawBytes} -> ${gz.gzipBytes}`);
    assert.equal(sandbox.catalogTracks.length, 4);

    const bad = await sandbox.pushMalformedCatalogTest();
    assert.equal(bad.rejected, true);
    assert.equal(bad.activeTrackCount, 4);
    assert.equal(sandbox.stats.catalogInvalidRejected, 1);

    const removed = await sandbox.pushCatalogDeltaRemoveSimulcast();
    assert.equal(removed.removed, true);
    assert.equal(sandbox.catalogTracks.length, 3);
    assert.equal(sandbox.stats.catalogDeltasApplied, 2);

    // 11. Binary WebCodecs H.264/VP8 bitstream round-trip (cleartext + E2EE + congestion shedding)
    const fakeAnnexB = new Uint8Array([0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84, 0x21, 0xaa, 0xbb]);
    const binEnc = await sandbox.sendEncodedVideoChunk({
      bytes: fakeAnnexB,
      isKeyframe: true,
      codec: "avc1.42001e",
    });
    assert.equal(binEnc.dropped, false);
    assert.equal(binEnc.e2eeError, null);
    assert.deepEqual(Array.from(binEnc.decryptedBytes), Array.from(fakeAnnexB));

    const binShed = await sandbox.sendEncodedVideoChunk({
      bytes: new Uint8Array([0x00, 0x00, 0x00, 0x01, 0x41, 0x9a]),
      isKeyframe: false,
      dropIfDelta: true,
    });
    assert.equal(binShed.dropped, true);
    assert.equal(binShed.decryptedBytes, null);

    assert.ok(sandbox.wireLog.length > 10);
  } finally {
    sandbox.close();
  }
});

test("Playground i18n has full EN/zh-CN key parity, valid HTML hooks, and clean language detection", async () => {
  assert.deepEqual(SUPPORTED_LANGS, ["en", "zh-CN"]);
  const enKeys = Object.keys(DICT.en).sort();
  const zhKeys = Object.keys(DICT["zh-CN"]).sort();
  assert.deepEqual(zhKeys, enKeys, "en and zh-CN i18n dictionaries must expose identical keys");

  for (const key of enKeys) {
    assert.equal(
      typeof DICT["zh-CN"][key],
      typeof DICT.en[key],
      `Mismatched entry type for i18n key '${key}'`,
    );
    if (typeof DICT.en[key] === "string") {
      assert.ok(DICT.en[key].length > 0, `Empty EN string for '${key}'`);
      assert.ok(DICT["zh-CN"][key].length > 0, `Empty zh-CN string for '${key}'`);
    } else if (Array.isArray(DICT.en[key])) {
      assert.ok(Array.isArray(DICT["zh-CN"][key]), `Expected segment array for zh-CN '${key}'`);
      assert.ok(DICT["zh-CN"][key].length > 0, `Empty segment array for zh-CN '${key}'`);
    }
  }

  // Every data-i18n* attribute in web/playground.html must map to an existing key in both locales
  const html = await readFile(playgroundHtmlPath, "utf8");
  const matches = [...html.matchAll(/data-i18n(?:-(?:rich|aria|href))?="([^"]+)"/g)];
  assert.ok(matches.length >= 40, `Expected >= 40 data-i18n attributes, found ${matches.length}`);
  for (const m of matches) {
    const key = m[1];
    assert.ok(key in DICT.en, `HTML references unknown EN i18n key '${key}'`);
    assert.ok(key in DICT["zh-CN"], `HTML references unknown zh-CN i18n key '${key}'`);
  }

  // Verify doc links point to zh-CN translations in Chinese mode
  assert.match(DICT["zh-CN"].navArchitectureHref, /architecture\.zh-CN\.md$/);
  assert.match(DICT["zh-CN"].navMeetingGuideHref, /meeting-guide\.zh-CN\.md$/);

  // Verify language detection priority: query param > stored preference > browser language > en
  assert.equal(normalizeLang("zh"), "zh-CN");
  assert.equal(normalizeLang("zh-Hans-CN"), "zh-CN");
  assert.equal(normalizeLang("en-US"), "en");
  assert.equal(normalizeLang("fr"), null);

  assert.equal(
    detectInitialLang({ search: "?lang=zh", stored: "en", browserLang: "en-US" }),
    "zh-CN",
  );
  assert.equal(
    detectInitialLang({ search: "?lang=en", stored: "zh-CN", browserLang: "zh-CN" }),
    "en",
  );
  assert.equal(
    detectInitialLang({ search: "", stored: "zh-CN", browserLang: "en-US" }),
    "zh-CN",
  );
  assert.equal(
    detectInitialLang({ search: "", stored: null, browserLang: "zh-CN" }),
    "zh-CN",
  );
  assert.equal(
    detectInitialLang({ search: "", stored: null, browserLang: "en-US" }),
    "en",
  );
  assert.equal(
    detectInitialLang({ search: "", stored: null, browserLang: "ja-JP" }),
    "en",
  );

  // Verify translator dynamic formatters produce non-empty strings
  const tZh = createTranslator("zh-CN");
  assert.match(tZh("wasmReady", { ms: 42 }), /42 ms/);
  assert.match(tZh("e2eeOn", { epoch: 2, fp: "deadbeef" }), /Epoch 2/);
  assert.match(tZh("videoTelemetryActive", { frames: 12, codec: "H.264", e2eeEnabled: true }), /12/);
});
