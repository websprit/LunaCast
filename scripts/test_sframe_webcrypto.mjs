#!/usr/bin/env node
// Standalone WebCrypto RFC 9605 (SFrame 1.0) & RFC 10079 verification suite for `web/e2ee_crypto.js`.
// Verifies all 289 Appendix C.1 header vectors, all 3 Appendix C.2 AES-CTR-HMAC AEAD vectors,
// all 5 Appendix C.3 SFrame end-to-end vectors, RFC 10079 256-bit suites, 128-frame anti-replay,
// and bit-for-bit cross-language isomorphism with MoonBit `sframe` (`sframe/sframe_test.mbt`).

import assert from "node:assert/strict";
import {
  encodeSFrameHeader,
  decodeSFrameHeader,
  formSFrameNonce,
  deriveSFrameKeySalt,
  ratchetSFrameBaseKey,
  sframeAeadSeal,
  sframeAeadOpen,
  SFrameContext,
  SFrameReplayError,
  createRoomE2eeContext,
  createRoomE2eeContextFromRawSecret,
  createSecureObjectsContext,
  encodePrivateLocPayload,
  decodePrivateLocPayload,
  isSFrameTrack,
  E2eeEpochCoordinator,
  validateE2eeEpochControlRecord,
} from "../web/e2ee_crypto.js";

const unhex = (h) => Uint8Array.from(Buffer.from(h.replace(/\s+/g, ""), "hex"));
const hex = (b) => Buffer.from(b).toString("hex");

const BOUNDARY_U64 = [
  0x0000000000000000n, 0x0000000000000001n, 0x00000000000000ffn,
  0x0000000000000100n, 0x000000000000ffffn, 0x0000000000010000n,
  0x0000000000ffffffn, 0x0000000001000000n, 0x00000000ffffffffn,
  0x0000000100000000n, 0x000000ffffffffffn, 0x0000010000000000n,
  0x0000ffffffffffffn, 0x0001000000000000n, 0x00ffffffffffffffn,
  0x0100000000000000n, 0xffffffffffffffffn,
];

const EXPECTED_C1_HEADERS = ["00", "01", "08ff", "090100", "09ffff", "0a010000", "0affffff", "0b01000000", "0bffffffff", "0c0100000000", "0cffffffffff", "0d010000000000", "0dffffffffffff", "0e01000000000000", "0effffffffffffff", "0f0100000000000000", "0fffffffffffffffff", "10", "11", "18ff", "190100", "19ffff", "1a010000", "1affffff", "1b01000000", "1bffffffff", "1c0100000000", "1cffffffffff", "1d010000000000", "1dffffffffffff", "1e01000000000000", "1effffffffffffff", "1f0100000000000000", "1fffffffffffffffff", "80ff", "81ff", "88ffff", "89ff0100", "89ffffff", "8aff010000", "8affffffff", "8bff01000000", "8bffffffffff", "8cff0100000000", "8cffffffffffff", "8dff010000000000", "8dffffffffffffff", "8eff01000000000000", "8effffffffffffffff", "8fff0100000000000000", "8fffffffffffffffffff", "900100", "910100", "980100ff", "9901000100", "990100ffff", "9a0100010000", "9a0100ffffff", "9b010001000000", "9b0100ffffffff", "9c01000100000000", "9c0100ffffffffff", "9d0100010000000000", "9d0100ffffffffffff", "9e010001000000000000", "9e0100ffffffffffffff", "9f01000100000000000000", "9f0100ffffffffffffffff", "90ffff", "91ffff", "98ffffff", "99ffff0100", "99ffffffff", "9affff010000", "9affffffffff", "9bffff01000000", "9bffffffffffff", "9cffff0100000000", "9cffffffffffffff", "9dffff010000000000", "9dffffffffffffffff", "9effff01000000000000", "9effffffffffffffffff", "9fffff0100000000000000", "9fffffffffffffffffffff", "a0010000", "a1010000", "a8010000ff", "a90100000100", "a9010000ffff", "aa010000010000", "aa010000ffffff", "ab01000001000000", "ab010000ffffffff", "ac0100000100000000", "ac010000ffffffffff", "ad010000010000000000", "ad010000ffffffffffff", "ae01000001000000000000", "ae010000ffffffffffffff", "af0100000100000000000000", "af010000ffffffffffffffff", "a0ffffff", "a1ffffff", "a8ffffffff", "a9ffffff0100", "a9ffffffffff", "aaffffff010000", "aaffffffffffff", "abffffff01000000", "abffffffffffffff", "acffffff0100000000", "acffffffffffffffff", "adffffff010000000000", "adffffffffffffffffff", "aeffffff01000000000000", "aeffffffffffffffffffff", "afffffff0100000000000000", "afffffffffffffffffffffff", "b001000000", "b101000000", "b801000000ff", "b9010000000100", "b901000000ffff", "ba01000000010000", "ba01000000ffffff", "bb0100000001000000", "bb01000000ffffffff", "bc010000000100000000", "bc01000000ffffffffff", "bd01000000010000000000", "bd01000000ffffffffffff", "be0100000001000000000000", "be01000000ffffffffffffff", "bf010000000100000000000000", "bf01000000ffffffffffffffff", "b0ffffffff", "b1ffffffff", "b8ffffffffff", "b9ffffffff0100", "b9ffffffffffff", "baffffffff010000", "baffffffffffffff", "bbffffffff01000000", "bbffffffffffffffff", "bcffffffff0100000000", "bcffffffffffffffffff", "bdffffffff010000000000", "bdffffffffffffffffffff", "beffffffff01000000000000", "beffffffffffffffffffffff", "bfffffffff0100000000000000", "bfffffffffffffffffffffffff", "c00100000000", "c10100000000", "c80100000000ff", "c901000000000100", "c90100000000ffff", "ca0100000000010000", "ca0100000000ffffff", "cb010000000001000000", "cb0100000000ffffffff", "cc01000000000100000000", "cc0100000000ffffffffff", "cd0100000000010000000000", "cd0100000000ffffffffffff", "ce010000000001000000000000", "ce0100000000ffffffffffffff", "cf01000000000100000000000000", "cf0100000000ffffffffffffffff", "c0ffffffffff", "c1ffffffffff", "c8ffffffffffff", "c9ffffffffff0100", "c9ffffffffffffff", "caffffffffff010000", "caffffffffffffffff", "cbffffffffff01000000", "cbffffffffffffffffff", "ccffffffffff0100000000", "ccffffffffffffffffffff", "cdffffffffff010000000000", "cdffffffffffffffffffffff", "ceffffffffff01000000000000", "ceffffffffffffffffffffffff", "cfffffffffff0100000000000000", "cfffffffffffffffffffffffffff", "d0010000000000", "d1010000000000", "d8010000000000ff", "d90100000000000100", "d9010000000000ffff", "da010000000000010000", "da010000000000ffffff", "db01000000000001000000", "db010000000000ffffffff", "dc0100000000000100000000", "dc010000000000ffffffffff", "dd010000000000010000000000", "dd010000000000ffffffffffff", "de01000000000001000000000000", "de010000000000ffffffffffffff", "df0100000000000100000000000000", "df010000000000ffffffffffffffff", "d0ffffffffffff", "d1ffffffffffff", "d8ffffffffffffff", "d9ffffffffffff0100", "d9ffffffffffffffff", "daffffffffffff010000", "daffffffffffffffffff", "dbffffffffffff01000000", "dbffffffffffffffffffff", "dcffffffffffff0100000000", "dcffffffffffffffffffffff", "ddffffffffffff010000000000", "ddffffffffffffffffffffffff", "deffffffffffff01000000000000", "deffffffffffffffffffffffffff", "dfffffffffffff0100000000000000", "dfffffffffffffffffffffffffffff", "e001000000000000", "e101000000000000", "e801000000000000ff", "e9010000000000000100", "e901000000000000ffff", "ea01000000000000010000", "ea01000000000000ffffff", "eb0100000000000001000000", "eb01000000000000ffffffff", "ec010000000000000100000000", "ec01000000000000ffffffffff", "ed01000000000000010000000000", "ed01000000000000ffffffffffff", "ee0100000000000001000000000000", "ee01000000000000ffffffffffffff", "ef010000000000000100000000000000", "ef01000000000000ffffffffffffffff", "e0ffffffffffffff", "e1ffffffffffffff", "e8ffffffffffffffff", "e9ffffffffffffff0100", "e9ffffffffffffffffff", "eaffffffffffffff010000", "eaffffffffffffffffffff", "ebffffffffffffff01000000", "ebffffffffffffffffffffff", "ecffffffffffffff0100000000", "ecffffffffffffffffffffffff", "edffffffffffffff010000000000", "edffffffffffffffffffffffffff", "eeffffffffffffff01000000000000", "eeffffffffffffffffffffffffffff", "efffffffffffffff0100000000000000", "efffffffffffffffffffffffffffffff", "f00100000000000000", "f10100000000000000", "f80100000000000000ff", "f901000000000000000100", "f90100000000000000ffff", "fa0100000000000000010000", "fa0100000000000000ffffff", "fb010000000000000001000000", "fb0100000000000000ffffffff", "fc01000000000000000100000000", "fc0100000000000000ffffffffff", "fd0100000000000000010000000000", "fd0100000000000000ffffffffffff", "fe010000000000000001000000000000", "fe0100000000000000ffffffffffffff", "ff01000000000000000100000000000000", "ff0100000000000000ffffffffffffffff", "f0ffffffffffffffff", "f1ffffffffffffffff", "f8ffffffffffffffffff", "f9ffffffffffffffff0100", "f9ffffffffffffffffffff", "faffffffffffffffff010000", "faffffffffffffffffffffff", "fbffffffffffffffff01000000", "fbffffffffffffffffffffffff", "fcffffffffffffffff0100000000", "fcffffffffffffffffffffffffff", "fdffffffffffffffff010000000000", "fdffffffffffffffffffffffffffff", "feffffffffffffffff01000000000000", "feffffffffffffffffffffffffffffff", "ffffffffffffffffff0100000000000000", "ffffffffffffffffffffffffffffffffff"];

let idx = 0;
for (const kid of BOUNDARY_U64) {
  for (const ctr of BOUNDARY_U64) {
    const wantHex = EXPECTED_C1_HEADERS[idx++];
    const enc = encodeSFrameHeader(kid, ctr);
    assert.equal(hex(enc), wantHex);
    const dec = decodeSFrameHeader(unhex(wantHex + "fe"), { strictCanonical: true });
    assert.equal(dec.kid, kid);
    assert.equal(dec.ctr, ctr);
    assert.equal(dec.byteLength, enc.byteLength);
    assert.equal(dec.isCanonical, true);
  }
}
assert.equal(idx, 289);
console.log("[PASS] RFC 9605 Appendix C.1: 289/289 official header vectors");

const c2Key = unhex("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f");
const c2Nonce = unhex("101112131415161718191a1b");
const c2Aad = unhex("4945544620534672616d65205747");
const c2Pt = unhex("64726166742d696574662d736672616d652d656e63");
for (const [sid, wantCt] of [
  [0x0001, "6339af04ada1d064688a442b8dc69d5b6bfa40f4bef0583e8081069cc60705"],
  [0x0002, "6339af04ada1d064688a442b8dc69d5b6bfa40f4be6e93b7da076927bb"],
  [0x0003, "6339af04ada1d064688a442b8dc69d5b6bfa40f4be09480509"],
]) {
  const ct = await sframeAeadSeal(sid, c2Key, c2Nonce, c2Aad, c2Pt);
  assert.equal(hex(ct), wantCt);
  assert.equal(hex(await sframeAeadOpen(sid, c2Key, c2Nonce, c2Aad, ct)), hex(c2Pt));
  const bad = new Uint8Array(ct);
  bad[bad.length - 1] ^= 1;
  await assert.rejects(() => sframeAeadOpen(sid, c2Key, c2Nonce, c2Aad, bad));
}
console.log("[PASS] RFC 9605 Appendix C.2: 3/3 official AES-CTR-HMAC AEAD vectors");

const c3Kid = 0x0123n;
const c3Ctr = 0x4567n;
const c3Base = unhex("000102030405060708090a0b0c0d0e0f");
const c3Meta = unhex("4945544620534672616d65205747");
const c3Pt = unhex("64726166742d696574662d736672616d652d656e63");
for (const [sid, wKeyLbl, wSaltLbl, wSec, wKey, wSalt, wNonce, wCt] of [
  [
    0x0001,
    "534672616d6520312e3020536563726574206b65792000000000000001230001",
    "534672616d6520312e30205365637265742073616c742000000000000001230001",
    "d926952ca8b7ec4a95941d1ada3a5203ceff8cceee34f574d23909eb314c40c0",
    "3f7d9a7c83ae8e1c8a11ae695ab59314b367e359fadac7b9c46b2bc6f81f46e16b96f0811868d59402b7e870102720b3",
    "50b29329a04dc0f184ac3168",
    "50b29329a04dc0f184ac740f",
    "9901234567449408b6f490086165b9d6f62b24ae1a59a56486b4ae8ed036b88912e24f11",
  ],
  [
    0x0002,
    "534672616d6520312e3020536563726574206b65792000000000000001230002",
    "534672616d6520312e30205365637265742073616c742000000000000001230002",
    "d926952ca8b7ec4a95941d1ada3a5203ceff8cceee34f574d23909eb314c40c0",
    "e2ec5c797540310483b16bf6e7a570d2a27d192fe869c7ccd8584a8d9dab91549fbe553f5113461ec6aa83bf3865553e",
    "e68ac8dd3d02fbcd368c5577",
    "e68ac8dd3d02fbcd368c1010",
    "99012345673f31438db4d09434e43afa0f8a2f00867a2be085046a9f5cb4f101d607",
  ],
  [
    0x0003,
    "534672616d6520312e3020536563726574206b65792000000000000001230003",
    "534672616d6520312e30205365637265742073616c742000000000000001230003",
    "d926952ca8b7ec4a95941d1ada3a5203ceff8cceee34f574d23909eb314c40c0",
    "2c5703089cbb8c583475e4fc461d97d18809df79b6d550f78eb6d50ffa80d89211d57909934f46f5405e38cd583c69fe",
    "38c16e4f5159700c00c7f350",
    "38c16e4f5159700c00c7b637",
    "990123456717fc8af28a5a695afcfc6c8df6358a17e26b2fcb3bae32e443",
  ],
  [
    0x0004,
    "534672616d6520312e3020536563726574206b65792000000000000001230004",
    "534672616d6520312e30205365637265742073616c742000000000000001230004",
    "d926952ca8b7ec4a95941d1ada3a5203ceff8cceee34f574d23909eb314c40c0",
    "d34f547f4ca4f9a7447006fe7fcbf768",
    "75234edefe07819026751816",
    "75234edefe07819026755d71",
    "9901234567b7412c2513a1b66dbb48841bbaf17f598751176ad847681a69c6d0b091c07018ce4adb34eb",
  ],
  [
    0x0005,
    "534672616d6520312e3020536563726574206b65792000000000000001230005",
    "534672616d6520312e30205365637265742073616c742000000000000001230005",
    "0fc3ea6de6aac97a35f194cf9bed94d4b5230f1cb45a785c9fe5dce9c188938ab6ba005bc4c0a19181599e9d1bcf7b74aca48b60bf5e254e546d809313e083a3",
    "d3e27b0d4a5ae9e55df01a70e6d4d28d969b246e2936f4b7a5d9b494da6b9633",
    "84991c167b8cd23c93708ec7",
    "84991c167b8cd23c9370cba0",
    "990123456794f509d36e9beacb0e261d99c7d1e972f1fed787d4049f17ca21353c1cc24d56ceabced279",
  ],
]) {
  const d = await deriveSFrameKeySalt(sid, c3Kid, c3Base);
  assert.equal(hex(d.sframeKeyLabel), wKeyLbl);
  assert.equal(hex(d.sframeSaltLabel), wSaltLbl);
  assert.equal(hex(d.sframeSecret), wSec);
  assert.equal(hex(d.sframeKey), wKey);
  assert.equal(hex(d.sframeSalt), wSalt);
  assert.equal(hex(formSFrameNonce(d.sframeSalt, c3Ctr)), wNonce);
  const tx = new SFrameContext(sid);
  await tx.addSendKey(c3Kid, c3Base);
  const ct = await tx.protect(c3Kid, c3Pt, c3Meta, c3Ctr);
  assert.equal(hex(ct), wCt);
  const rx = new SFrameContext(sid);
  await rx.addRecvKey(c3Kid, c3Base);
  const res = await rx.unprotect(ct, c3Meta);
  assert.equal(res.kid, c3Kid);
  assert.equal(res.ctr, c3Ctr);
  assert.equal(hex(res.plaintext), hex(c3Pt));
}
console.log("[PASS] RFC 9605 Appendix C.3: 5/5 official cipher suite vectors (0x0001..0x0005)");

assert.equal(isSFrameTrack({ encryptionScheme: "sframe", name: "video-720p" }), true);
assert.equal(isSFrameTrack("audio-sframe"), true);
assert.equal(isSFrameTrack("video-720p"), false);
for (const sid of [0x0006, 0x0007, 0x0008]) {
  const r = await ratchetSFrameBaseKey(sid, c3Base);
  const tx = new SFrameContext(sid);
  await tx.addSendKey(5n, r);
  await assert.rejects(() => tx.addSendKey(5n, r));
  const rx = new SFrameContext(sid);
  await rx.addRecvKey(5n, r);
  const pkts = [];
  for (let i = 0; i < 136; i++) pkts.push(await tx.protect(5n, c3Pt, c3Meta));
  await rx.unprotect(pkts[130], c3Meta);
  assert.equal(hex((await rx.unprotect(pkts[3], c3Meta)).plaintext), hex(c3Pt));
  // Concurrent duplicate `unprotect` MUST reject at least one side via post-await TOCTOU guard!
  await assert.rejects(() => Promise.all([rx.unprotect(pkts[4], c3Meta), rx.unprotect(pkts[4], c3Meta)]), /replay/);
  await assert.rejects(() => rx.unprotect(pkts[3], c3Meta), /replay/);
  await assert.rejects(() => rx.unprotect(pkts[2], c3Meta), /replay/);
}
const base32 = unhex("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f");
for (const [sid, wantCt] of [
  [0x0006, "9901234567703032b7b4e8c1f8131442dc5769468dfe3035b7fc7ee4117876a05f2952c5"],
  [0x0007, "990123456770d0b2283f2a69fdffb33e789ce3c194301263ed0474af41a81a228f61"],
  [0x0008, "9901234567db93e53bc9872676bfc90ef3804463d2700fb8078e149677f0"],
]) {
  const tx = new SFrameContext(sid);
  await tx.addSendKey(0x0123n, base32);
  assert.equal(hex(await tx.protect(0x0123n, c3Pt, c3Meta, 0x4567n)), wantCt);
}
assert.throws(() => formSFrameNonce(new Uint8Array(8), 0n), /12 bytes/);
assert.throws(() => decodeSFrameHeader(unhex("8001")), /Non-canonical/);
console.log("[PASS] RFC 10079 suites (0x0006..0x0008) + 128-frame TOCTOU-safe anti-replay + strict headers");

const aliceCtx = await createRoomE2eeContext("standup", "correct-horse-battery-staple");
const bobCtx = await createRoomE2eeContext("standup", "correct-horse-battery-staple");
const malloryCtx = await createRoomE2eeContext("standup", "correct-horse-battery-staple");
assert.equal(aliceCtx.fingerprintHex, "57e629d0");
const enc = aliceCtx.createStreamEncryptor("alice", "video", 0x01020304n);
assert.throws(() => aliceCtx.createStreamEncryptor("alice", "video", 0x01020304n), /Duplicate/);
const wire0 = await enc(Buffer.from("annexb-idr-nalu"), 10n, 0n, true);
const wire1 = await enc(Buffer.from("annexb-p-nalu"), 10n, 1n, false);
assert.equal(hex(wire0), "b001020304a46eb67379b53eb8a24bc3da5f1353d4993d703bb06c779f4f1c61cb0dad8d");
assert.equal(hex(wire1), "b1010203045ea58a265cd409debed3326d93722a5e5b35ee7a3bf067d5c1e9dcb4f6");
assert.equal(Buffer.from(await bobCtx.decryptFrame(wire0, "alice", "video", 10n, 0n, true)).toString("utf8"), "annexb-idr-nalu");
// Concurrent duplicate `decryptFrame` MUST reject via post-await TOCTOU guard!
await assert.rejects(
  () => Promise.all([
    bobCtx.decryptFrame(wire1, "alice", "video", 10n, 1n, false),
    bobCtx.decryptFrame(wire1, "alice", "video", 10n, 1n, false),
  ]),
  SFrameReplayError,
);
// Mallory rotating 32 distinct valid KIDs MUST NOT evict Alice's per-publisher replay window!
for (let mkid = 500n; mkid < 532n; mkid++) {
  const menc = malloryCtx.createStreamEncryptor("mallory", "audio", mkid);
  const mw = await menc(Buffer.from("m"), mkid, 0n, true);
  await bobCtx.decryptFrame(mw, "mallory", "audio", mkid, 0n, true);
}
await assert.rejects(() => bobCtx.decryptFrame(wire0, "alice", "video", 10n, 0n, true), SFrameReplayError);
console.log("[PASS] Cross-language MoonBit <-> WebCrypto RoomSFrameKeyring bit-for-bit vectors & bucket isolation");

// Cross-language MoonBit <-> WebCrypto Epoch Rotation (Path A ratchet, Path B passphrase/rawSecret,
// flat dual-slot grace window, graceMs=0 immediate drop, expiry lazy erasure, unified cold-path throttling).
const rotTx = await createRoomE2eeContext("standup", "correct-horse-battery-staple");
const rotRx = await createRoomE2eeContext("standup", "correct-horse-battery-staple");
assert.equal(rotTx.epoch, 0);
assert.equal(rotTx.fingerprintHex, "57e629d0");

const encE0 = rotTx.createStreamEncryptor("alice", "video", 0x1000n);
const e0Frame0 = await encE0(Buffer.from("e0-f0"), 1n, 0n, true);
const e0Frame1 = await encE0(Buffer.from("e0-f1"), 1n, 1n, false);
const e0Frame2 = await encE0(Buffer.from("e0-f2"), 1n, 2n, false);
assert.equal(
  Buffer.from(await rotRx.decryptFrame(e0Frame0, "alice", "video", 1n, 0n, true, 500)).toString("utf8"),
  "e0-f0",
);

// Path A: 1-step forward-secrecy ratchet (0 -> 1) with 5s grace window.
assert.equal(await rotTx.rotateRatchet({ steps: 1, nowMs: 1000, graceMs: 5000 }), 1);
assert.equal(await rotRx.rotateRatchet({ steps: 1, nowMs: 1000, graceMs: 5000 }), 1);
assert.equal(rotTx.fingerprintHex, "d4a5c411");
assert.equal(rotRx.fingerprintHex, "d4a5c411");
assert.equal(rotRx.hasPreviousEpoch, true);
const encE1 = rotTx.createStreamEncryptor("alice", "video", 0x11223344n);
const e1Wire = await encE1(Buffer.from("ratchet-e1-frame"), 20n, 0n, true);
assert.equal(
  hex(e1Wire),
  "b01122334461590c399bb883205fca73f01e8bfc7592fbad15d23d5dc4464a423127e802b0",
);
// In-flight epoch-0 frame decrypts inside grace window (nowMs=5500 <= 6000).
assert.equal(
  Buffer.from(await rotRx.decryptFrame(e0Frame1, "alice", "video", 1n, 1n, false, 5500)).toString("utf8"),
  "e0-f1",
);
// Epoch-1 frame decrypts under active slot.
assert.equal(
  Buffer.from(await rotRx.decryptFrame(e1Wire, "alice", "video", 20n, 0n, true, 5500)).toString("utf8"),
  "ratchet-e1-frame",
);
// After grace expiry (nowMs=6001 > 6000), epoch-0 frame fails and prev slot is lazily erased!
await assert.rejects(() => rotRx.decryptFrame(e0Frame2, "alice", "video", 1n, 2n, false, 6001));
assert.equal(rotRx.hasPreviousEpoch, false);

// Multi-step ratchet validation + graceMs=0 immediate drop.
await assert.rejects(() => rotTx.rotateRatchet({ steps: 0, nowMs: 2000 }));
await assert.rejects(() => rotTx.rotateRatchet({ steps: 65, nowMs: 2000 }));
assert.equal(await rotTx.rotateRatchet({ steps: 2, nowMs: 2000, graceMs: 0 }), 3);
assert.equal(rotTx.hasPreviousEpoch, false);
assert.equal(rotTx.fingerprintHex, "b4008e4a");
const encE3 = rotTx.createStreamEncryptor("alice", "audio", 0x22334455n);
const e3Wire = await encE3(Buffer.from("ratchet-e3-audio"), 30n, 0n, true);
assert.equal(
  hex(e3Wire),
  "b022334455f8b13692db5d1612324b180bd8089caaf0d8046df98322ed66ae6571fbe7de7b",
);

// Path B (Passphrase): Post-compromise rotation to epoch 4.
assert.equal(await rotTx.rotatePassphrase("post-kick-pass-2026", { nowMs: 3000, graceMs: 5000 }), 4);
assert.equal(rotTx.fingerprintHex, "30e30ece");
const encE4 = rotTx.createStreamEncryptor("alice", "video", 0x33445566n);
const e4Wire = await encE4(Buffer.from("pcs-e4-frame"), 40n, 0n, true);
assert.equal(
  hex(e4Wire),
  "b033445566f6d49f3517f7e33086cfb9181e6fa30fda64f46c1d2e7ad554af1c9c",
);
const freshE4 = await createRoomE2eeContext("standup", "post-kick-pass-2026", { epoch: 4 });
assert.equal(freshE4.fingerprintHex, "30e30ece");
assert.equal(
  Buffer.from(await freshE4.decryptFrame(e4Wire, "alice", "video", 40n, 0n, true, 3100)).toString("utf8"),
  "pcs-e4-frame",
);
// Kicked peer on old epoch cannot decrypt post-compromise epoch 4.
await assert.rejects(() => rotRx.decryptFrame(e4Wire, "alice", "video", 40n, 0n, true, 3100));

// Path B (Raw 32B secret): External KMS/MLS secret rotation to epoch 5.
const rawSecret = new Uint8Array(32).fill(0xa7);
await assert.rejects(() => rotTx.rotateRawSecret(new Uint8Array(16), { nowMs: 4000 }));
assert.equal(await rotTx.rotateRawSecret(rawSecret, { nowMs: 4000, graceMs: 5000 }), 5);
assert.equal(rotTx.fingerprintHex, "8051afd2");
const encE5 = rotTx.createStreamEncryptor("alice", "video", 0x44556677n);
const e5Wire = await encE5(Buffer.from("raw-e5-frame"), 50n, 0n, true);
assert.equal(
  hex(e5Wire),
  "b0445566776f02bd8854af213d0a65a67be99498d49642736f01e7bf4549514b4c",
);
const mlsPeer = await createRoomE2eeContextFromRawSecret("standup", rawSecret, { epoch: 5 });
assert.equal(mlsPeer.fingerprintHex, "8051afd2");
assert.equal(
  Buffer.from(await mlsPeer.decryptFrame(e5Wire, "alice", "video", 50n, 0n, true, 4100)).toString("utf8"),
  "raw-e5-frame",
);
rotTx.dropPreviousEpoch();
assert.equal(rotTx.hasPreviousEpoch, false);

// Unified cold-path failure throttling MUST still trigger while previous epoch grace is active.
const floodCtx = await createRoomE2eeContext("flood-room", "flood-pass");
await floodCtx.rotateRatchet({ steps: 1, nowMs: 1000, graceMs: 10_000 });
let sawThrottle = false;
for (let i = 0; i < 12; i += 1) {
  const bogus = unhex("b0010001" + i.toString(16).padStart(2, "0") + "00".repeat(24));
  try {
    await floodCtx.decryptFrame(bogus, "attacker", "video", 1n, 0n, true, 1500);
  } catch (err) {
    if (String(err.message || err).includes("Throttled")) {
      sawThrottle = true;
      break;
    }
  }
}
assert.equal(sawThrottle, true);
console.log("[PASS] Cross-language MoonBit <-> WebCrypto RoomSFrameKeyring epoch ratchet, PCS & flat grace window");

// Cross-language MoonBit <-> WebCrypto `moq-secure-objects` golden vectors (all 3 MSF cipher suites).
const soBaseKey = new Uint8Array(32).fill(0x5a);
const soNs = new Uint8Array([1, 4, ...Buffer.from("room")]);
const soTr = Buffer.from("video-hd");
const soImm = new Uint8Array([0x02, 0x2a]);
const soPt = Buffer.from("hello-secure-objects");
const soGolden = [
  ["aes-128-gcm-sha256", "f55fda8d95b48d2ff6514cd8b1f61ef9f32abf3ccb9c93f3a0dfcbcacfe44b895d3f50e8"],
  ["aes-256-gcm-sha512", "f43651f66fcf2ee4728a4726fad17d203b4ec8ed7dce86a69cf6feb753ed7e5320967594"],
  ["aes-128-ctr-hmac-sha256-80", "600f171dc0e2288630ca1ca27515d9ebe918c58a6bf85c74d9b06af8100f"],
];
for (const [suiteName, wantHex] of soGolden) {
  const ctx = await createSecureObjectsContext(suiteName, soBaseKey, soNs, soTr, 42n);
  const ct = await ctx.sealObject(10n, 2n, soImm, soPt);
  assert.equal(hex(ct), wantHex);
  const dec = await ctx.openObject(10n, 2n, soImm, ct);
  assert.equal(Buffer.from(dec).toString("utf8"), "hello-secure-objects");
  await assert.rejects(() => ctx.openObject(10n, 2n, new Uint8Array([0x02, 0x2b]), ct));
  // Monotonic (groupId, objectId) nonce-reuse guard on sealObject.
  await assert.rejects(() => ctx.sealObject(10n, 2n, soImm, soPt));
  await assert.rejects(() => ctx.sealObject(9n, 99n, soImm, soPt));
}
// Cross-language LOC Private Properties (0x0A) + moq-secure-objects payload framing round-trip.
const privKvp = new Uint8Array([0x08, 0x40 | (48000 >> 8), 48000 & 0xff]);
const mediaRaw = Buffer.from("opus-frame");
const packed0a = encodePrivateLocPayload(privKvp, mediaRaw);
assert.equal(packed0a[0], 0x0a);
assert.equal(packed0a[1], privKvp.byteLength);
const unpacked0a = decodePrivateLocPayload(packed0a);
assert.equal(hex(unpacked0a.privatePropsRaw), hex(privKvp));
assert.equal(Buffer.from(unpacked0a.mediaPayload).toString("utf8"), "opus-frame");
console.log("[PASS] Cross-language MoonBit <-> WebCrypto moq-secure-objects & LOC 0x0A golden vectors");

// Stage 8.2 (Decision 3A): E2eeEpochCoordinator automatic ratchet, jump cap, zero-key-leak, and KMS raw_secret injection.
assert.throws(() => validateE2eeEpochControlRecord({ epoch: 2, rawSecret: "deadbeef" }));
assert.throws(() => validateE2eeEpochControlRecord({ epoch: 2, trackBaseKey: "AAAA" }));
assert.throws(() => validateE2eeEpochControlRecord({ epoch: 2, meta: { nested: [{ trackBaseKey: "leak" }] } }));
const coordAlice = await createRoomE2eeContext("e2ee-auto", "init-pass-8");
const coordBob = await createRoomE2eeContext("e2ee-auto", "init-pass-8");
const aliceCoord = new E2eeEpochCoordinator(coordAlice);
const bobCoord = new E2eeEpochCoordinator(coordBob, {
  onExternalKeyRequest: async () => new Uint8Array(32).fill(0x7c),
});
const badJump = await aliceCoord.handleControlRecord({ epoch: 100, scheme: "sframe", key_delivery: "ratchet" });
assert.equal(badJump.applied, false);
assert.equal(badJump.reason, "epoch_jump_exceeds_guard");
const encBefore = coordAlice.createStreamEncryptor("alice", "audio", 9001n);
const ctE0 = await encBefore(Buffer.from("in-flight-e0"), 1n, 0n, true);
const rA = await aliceCoord.handleControlRecord({ epoch: 2, scheme: "sframe", key_delivery: "ratchet", grace_ms: 10_000 }, { nowMs: 1_000 });
const rB = await bobCoord.handleControlRecord({ epoch: 2, scheme: "sframe", key_delivery: "ratchet", grace_ms: 10_000, fingerprint: rA.fingerprintHex.slice(0, 8) }, { nowMs: 1_000 });
assert.equal(rA.applied, true);
assert.equal(rB.applied, true);
assert.equal(rB.warning, undefined);
assert.equal(coordAlice.epoch, 2);
assert.equal(coordBob.epoch, 2);
const decGrace = await coordBob.decryptFrame(ctE0, "alice", "audio", 1n, 0n, true, 5_000);
assert.equal(Buffer.from(decGrace).toString("utf8"), "in-flight-e0");
const rKms = await bobCoord.handleControlRecord({ epoch: 6, scheme: "sframe", key_delivery: "external-kms", grace_ms: 10_000 }, { nowMs: 2_000 });
assert.equal(rKms.applied, true);
assert.equal(coordBob.epoch, 6);
console.log("[PASS] Stage 8.2: E2eeEpochCoordinator (ratchet, +64 jump guard, zero plaintext key, KMS PCS raw_secret)");

// Never publish or install a candidate with an incorrect fingerprint. A
// corrected notice for the very same epoch must still be usable.
for (const delivery of ["ratchet", "external-kms"]) {
  const sender = await createRoomE2eeContext("atomic", "before");
  const receiver = await createRoomE2eeContext("atomic", "before");
  const old = receiver.fingerprintHex;
  const key = new Uint8Array(32).fill(37);
  if (delivery === "ratchet") await sender.rotateRatchet();
  else await sender.rotateRawSecret(key);
  const updated = [];
  const coordinator = new E2eeEpochCoordinator(receiver, {
    onExternalKeyRequest: async () => key,
    onRotated: state => updated.push(state.epoch),
  });
  const notice = {epoch: 1, key_delivery: delivery, grace_ms: 0};
  const mismatch = await coordinator.handleControlRecord({...notice, fingerprint: old});
  assert.equal(mismatch.applied, false);
  assert.equal(mismatch.reason, "fingerprint_mismatch");
  assert.equal(receiver.epoch, 0);
  assert.equal(receiver.fingerprintHex, old);
  assert.equal(receiver.hasPreviousEpoch, false);
  assert.deepEqual(updated, []);
  const full = sender.fullFingerprintHex;
  assert.equal(full.length, 64);
  const badTail = full.slice(0, -1) + (full.endsWith("a") ? "b" : "a");
  const bad = await coordinator.handleControlRecord({...notice, fingerprint: badTail});
  assert.equal(bad.reason, "fingerprint_mismatch");
  assert.equal(receiver.epoch, 0);
  const ok = await coordinator.handleControlRecord({...notice, fingerprint: full});
  assert.equal(ok.applied, true);
  assert.deepEqual(updated, [1]);
  const ciphertext = await sender.createStreamEncryptor("alice", "audio")(Buffer.from("after"), 1n, 0n, true);
  assert.equal(Buffer.from(await receiver.decryptFrame(ciphertext, "alice", "audio", 1n, 0n, true)).toString(), "after");
}
console.log("[PASS] SFrame rotation rejects mismatches before installing candidate keys and permits retry");

const protectedCtx = await createRoomE2eeContext("test", "room-key");
const observer = new E2eeEpochCoordinator(protectedCtx, {
  onRotated: async () => { throw new Error("refresh failed"); },
});
await assert.rejects(observer.handleControlRecord({epoch: 1, fingerprint: 1234}), /fingerprint/);
const missing = await observer.handleControlRecord({epoch: 1, key_delivery: "mls"});
assert.equal(missing.reason, "missing_external_kms_provider");
assert.equal(protectedCtx.epoch, 0);
await assert.rejects(observer.handleControlRecord({epoch: 1}), /refresh failed/);
const oldStream = protectedCtx.createStreamEncryptor("alice", "audio");
await protectedCtx.rotateRatchet();
await assert.rejects(oldStream(Buffer.from("stale"), 1n, 0n, true), /retired/);

const manual = await createRoomE2eeContext("manual", "old-key");
const nextManual = await createRoomE2eeContext("manual", "old-key");
await nextManual.rotatePassphrase("fresh-key");
assert.equal(await manual.rotatePassphrase("wrong-key", {
  expectedFingerprint: nextManual.fullFingerprintHex,
}), null);
assert.equal(manual.epoch, 0);
await assert.rejects(manual.rotateRatchet({expectedFingerprint: "f"}), /fingerprint/);
assert.equal(manual.epoch, 0);
const delayed = new E2eeEpochCoordinator(manual, {
  onExternalKeyRequest: async () => {
    await manual.rotatePassphrase("fresh-key", {expectedFingerprint: nextManual.fullFingerprintHex});
    return new Uint8Array(32).fill(19);
  },
});
await assert.rejects(delayed.handleControlRecord({epoch: 2, key_delivery: "mls"}), /Concurrent/);
assert.equal(manual.epoch, 1);
assert.equal(manual.fullFingerprintHex, nextManual.fullFingerprintHex);
console.log("[PASS] SFrame checks all supplied fingerprint bytes and rejects stale KMS completions");
