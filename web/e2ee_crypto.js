// LunaCast Browser Media End-to-End Encryption (`web/e2ee_crypto.js`).
// Pure W3C WebCrypto implementation of IETF RFC 9605 (Secure Frame / SFrame 1.0)
// and RFC 10079 (256-bit SFrame Cipher Suites Registry update), bit-for-bit isomorphic
// with the pure MoonBit `sframe` package (`sframe/header.mbt`, `sframe/crypto.mbt`, `sframe/room_keyring.mbt`).
//
// Standards & security properties:
// - Strict canonical RFC 9605 §4.2 & §4.3 framing (`[ConfigByte | KID... | CTR... | Ciphertext | Tag]`),
//   rejecting non-minimal KID/CTR encodings by default (`strictCanonical = true`).
// - RFC 9605 §4.4.2 HKDF key schedule + §4.5.1 Encrypt-then-MAC with 96-bit nonce + 32-bit AES-CTR block counter
//   (`length: 32`, bounded at <= 64 MiB per frame) and constant-time HMAC verification prior to CTR decryption.
// - Supports all 8 IANA SFrame Cipher Suites across RFC 9605 (`0x0001..0x0005`) and RFC 10079 (`0x0006..0x0008`),
//   defaulting to `AES_128_GCM_SHA256_128` (`0x0004`).
// - Race-free per-KID 128-frame sliding anti-replay bitmap (re-checked after `await` to eliminate async TOCTOU).
// - Room passphrase keyring (`createRoomE2eeContext`):
//   * Passphrase NEVER leaves the browser (never sent to `/api/token`, URL query, or SFU).
//   * `PBKDF2-HMAC-SHA256` (100,000 iterations, `"lunacast-sframe-v1:" + roomId`) -> `roomEpochSecret` -> `roomPrk`.
//   * Public UI fingerprint derived via `"LunaCast SFrame 1.0 Fingerprint"` (cryptographically isolated from media keys).
//   * Every outbound encoder stream picks a unique 64-bit `KID` (`((Date.now() & 0xffffffff) << 32) | csprng32`)
//     and derives an independent per-`(publisherUid, mediaKind, kid)` `base_key` with length-prefixed HKDF info,
//     satisfying NIST SP 800-38D collision bounds across concurrent Simulcast layers and sub-second F5 reloads.
//   * Length-prefixed binary `metadata` AAD (`aad = sframe_header || metadata`, RFC 9605 §4.4.3) unambiguously binds
//     `(roomId, publisherUid, mediaKind, groupId, objectId, isKeyframe)` while preserving SFU `altGroup` layer cutovers.
//   * Per-publisher isolated verified receiver buckets (`<= 8` KIDs per `publisherUid`, `<= 64` publisher buckets)
//     plus per-publisher cold-path failure rate limiting prevent both unauthenticated random-KID WebCrypto DoS and
//     insider cross-participant anti-replay eviction.

const te = new TextEncoder();

export const SFRAME_SUITE_AES_128_CTR_HMAC_SHA256_80 = 0x0001;
export const SFRAME_SUITE_AES_128_CTR_HMAC_SHA256_64 = 0x0002;
export const SFRAME_SUITE_AES_128_CTR_HMAC_SHA256_32 = 0x0003;
export const SFRAME_SUITE_AES_128_GCM_SHA256_128 = 0x0004;
export const SFRAME_SUITE_AES_256_GCM_SHA512_128 = 0x0005;
export const SFRAME_SUITE_AES_256_CTR_HMAC_SHA512_80 = 0x0006;
export const SFRAME_SUITE_AES_256_CTR_HMAC_SHA512_64 = 0x0007;
export const SFRAME_SUITE_AES_256_CTR_HMAC_SHA512_32 = 0x0008;

export const SFRAME_CIPHER_SUITES = Object.freeze({
  [SFRAME_SUITE_AES_128_CTR_HMAC_SHA256_80]: Object.freeze({
    id: 0x0001,
    name: "AES_128_CTR_HMAC_SHA256_80",
    hash: "SHA-256",
    mode: "AES-CTR-HMAC",
    nh: 32,
    nka: 16,
    nk: 48,
    nn: 12,
    nt: 10,
  }),
  [SFRAME_SUITE_AES_128_CTR_HMAC_SHA256_64]: Object.freeze({
    id: 0x0002,
    name: "AES_128_CTR_HMAC_SHA256_64",
    hash: "SHA-256",
    mode: "AES-CTR-HMAC",
    nh: 32,
    nka: 16,
    nk: 48,
    nn: 12,
    nt: 8,
  }),
  [SFRAME_SUITE_AES_128_CTR_HMAC_SHA256_32]: Object.freeze({
    id: 0x0003,
    name: "AES_128_CTR_HMAC_SHA256_32",
    hash: "SHA-256",
    mode: "AES-CTR-HMAC",
    nh: 32,
    nka: 16,
    nk: 48,
    nn: 12,
    nt: 4,
  }),
  [SFRAME_SUITE_AES_128_GCM_SHA256_128]: Object.freeze({
    id: 0x0004,
    name: "AES_128_GCM_SHA256_128",
    hash: "SHA-256",
    mode: "AES-GCM",
    nh: 32,
    nka: 0,
    nk: 16,
    nn: 12,
    nt: 16,
  }),
  [SFRAME_SUITE_AES_256_GCM_SHA512_128]: Object.freeze({
    id: 0x0005,
    name: "AES_256_GCM_SHA512_128",
    hash: "SHA-512",
    mode: "AES-GCM",
    nh: 64,
    nka: 0,
    nk: 32,
    nn: 12,
    nt: 16,
  }),
  [SFRAME_SUITE_AES_256_CTR_HMAC_SHA512_80]: Object.freeze({
    id: 0x0006,
    name: "AES_256_CTR_HMAC_SHA512_80",
    hash: "SHA-512",
    mode: "AES-CTR-HMAC",
    nh: 64,
    nka: 32,
    nk: 96,
    nn: 12,
    nt: 10,
  }),
  [SFRAME_SUITE_AES_256_CTR_HMAC_SHA512_64]: Object.freeze({
    id: 0x0007,
    name: "AES_256_CTR_HMAC_SHA512_64",
    hash: "SHA-512",
    mode: "AES-CTR-HMAC",
    nh: 64,
    nka: 32,
    nk: 96,
    nn: 12,
    nt: 8,
  }),
  [SFRAME_SUITE_AES_256_CTR_HMAC_SHA512_32]: Object.freeze({
    id: 0x0008,
    name: "AES_256_CTR_HMAC_SHA512_32",
    hash: "SHA-512",
    mode: "AES-CTR-HMAC",
    nh: 64,
    nka: 32,
    nk: 96,
    nn: 12,
    nt: 4,
  }),
});

const MAX_U64 = 0xffff_ffff_ffff_ffffn;
const MAX_SFRAME_PLAINTEXT_BYTES = 64 * 1024 * 1024; // 64 MiB hard frame ceiling (< 2^32 AES blocks)
const REPLAY_WINDOW_SIZE = 128n;
const REPLAY_WINDOW_MASK = (1n << REPLAY_WINDOW_SIZE) - 1n;
const PBKDF2_ITERATIONS = 100_000;
const MAX_RATCHET_STEPS = 64;
const MAX_VERIFIED_KIDS_PER_PUBLISHER = 8;
const MAX_VERIFIED_PUBLISHER_BUCKETS = 64;
const COLD_FAIL_WINDOW_MS = 200;
const COLD_FAIL_BURST_CAP = 8;

const LABEL_PREFIX_KEY = te.encode("SFrame 1.0 Secret key ");
const LABEL_PREFIX_SALT = te.encode("SFrame 1.0 Secret salt ");
const LABEL_RATCHET = te.encode("SFrame 1.0 Ratchet");
const LABEL_ROOM_FP = te.encode("LunaCast SFrame 1.0 Fingerprint");
const LABEL_ROOM_BASEKEY = te.encode("LunaCast SFrame 1.0 BaseKey ");
const LABEL_ROOM_EPOCH_BASEKEY = te.encode("LunaCast SFrame 1.0 EpochBaseKey ");
const LABEL_ROOM_EPOCH_RATCHET = te.encode("LunaCast SFrame 1.0 EpochRatchet");
const FRAME_META_MAGIC = te.encode("lc-sframe-v1\0");

function requireSubtle() {
  if (!globalThis.crypto || !globalThis.crypto.subtle) {
    throw new Error("WebCrypto SubtleCrypto unavailable (HTTPS secure context required for SFrame E2EE)");
  }
  return globalThis.crypto.subtle;
}

export function resolveCipherSuite(suiteIdOrName = SFRAME_SUITE_AES_128_GCM_SHA256_128) {
  if (typeof suiteIdOrName === "number") {
    const s = SFRAME_CIPHER_SUITES[suiteIdOrName];
    if (!s) throw new Error(`Unsupported SFrame cipher suite ID: 0x${suiteIdOrName.toString(16)}`);
    return s;
  }
  if (typeof suiteIdOrName === "string") {
    const upper = suiteIdOrName.trim().toUpperCase();
    for (const s of Object.values(SFRAME_CIPHER_SUITES)) {
      if (s.name === upper) return s;
    }
  }
  throw new Error(`Unsupported SFrame cipher suite: ${String(suiteIdOrName)}`);
}

/**
 * Return `true` when an MSF catalog track object or track name declares RFC 9605 SFrame protection.
 */
export function isSFrameTrack(trackOrName) {
  if (!trackOrName) return false;
  if (typeof trackOrName === "object") {
    if (typeof trackOrName.encryptionScheme === "string") {
      return trackOrName.encryptionScheme.toLowerCase() === "sframe";
    }
    return isSFrameTrack(trackOrName.name || "");
  }
  const low = String(trackOrName).toLowerCase();
  return low === "sframe" || low.endsWith("-sframe") || low.endsWith("_sframe");
}

function toU64(value, fieldName) {
  const n = typeof value === "bigint" ? value : BigInt(value);
  if (n < 0n || n > MAX_U64) {
    throw new RangeError(`${fieldName} must be an unsigned 64-bit integer`);
  }
  return n;
}

function minBeBytesLen(v) {
  if (v <= 0xffn) return 1;
  if (v <= 0xffffn) return 2;
  if (v <= 0xff_ffffn) return 3;
  if (v <= 0xffff_ffffn) return 4;
  if (v <= 0xff_ffff_ffffn) return 5;
  if (v <= 0xffff_ffff_ffffn) return 6;
  if (v <= 0xff_ffff_ffff_ffffn) return 7;
  return 8;
}

function writeBeUint(out, offset, v, len) {
  for (let i = len - 1; i >= 0; i--) {
    out[offset + (len - 1 - i)] = Number((v >> BigInt(i * 8)) & 0xffn);
  }
}

function u32be(v) {
  const n = Number(v) >>> 0;
  return new Uint8Array([(n >>> 24) & 0xff, (n >>> 16) & 0xff, (n >>> 8) & 0xff, n & 0xff]);
}

function assertValidEpoch(epoch) {
  if (!Number.isInteger(epoch) || epoch < 0 || epoch > 0xffff_ffff) {
    throw new RangeError("epoch must be an unsigned 32-bit integer");
  }
}

function writeLp32Bytes(out, offset, bytes) {
  const n = bytes.byteLength;
  out[offset] = (n >>> 24) & 0xff;
  out[offset + 1] = (n >>> 16) & 0xff;
  out[offset + 2] = (n >>> 8) & 0xff;
  out[offset + 3] = n & 0xff;
  out.set(bytes, offset + 4);
  return offset + 4 + n;
}

function readBeUint(bytes, offset, len) {
  let acc = 0n;
  for (let i = 0; i < len; i++) {
    acc = (acc << 8n) | BigInt(bytes[offset + i]);
  }
  return acc;
}

function toHex(bytes) {
  let out = "";
  for (let i = 0; i < bytes.length; i++) {
    out += bytes[i].toString(16).padStart(2, "0");
  }
  return out;
}

function asUint8View(buf) {
  if (buf instanceof Uint8Array) return buf;
  if (ArrayBuffer.isView(buf)) return new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength);
  if (buf instanceof ArrayBuffer) return new Uint8Array(buf);
  throw new TypeError("Expected Uint8Array or ArrayBuffer");
}

function constantTimeEqual(a, b) {
  if (a.byteLength !== b.byteLength) return false;
  let diff = 0;
  for (let i = 0; i < a.byteLength; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff === 0;
}

/**
 * Encode `(kid, ctr)` into a canonical minimal-length RFC 9605 §4.3 SFrame header (`1..17` bytes).
 */
export function encodeSFrameHeader(kid, ctr) {
  const kVal = toU64(kid, "KID");
  const cVal = toU64(ctr, "CTR");
  const xBit = kVal < 8n ? 0 : 1;
  const kLen = xBit === 0 ? 0 : minBeBytesLen(kVal);
  const kField = xBit === 0 ? Number(kVal) : kLen - 1;

  const yBit = cVal < 8n ? 0 : 1;
  const cLen = yBit === 0 ? 0 : minBeBytesLen(cVal);
  const cField = yBit === 0 ? Number(cVal) : cLen - 1;

  const out = new Uint8Array(1 + kLen + cLen);
  out[0] = (xBit << 7) | (kField << 4) | (yBit << 3) | cField;
  if (kLen > 0) writeBeUint(out, 1, kVal, kLen);
  if (cLen > 0) writeBeUint(out, 1 + kLen, cVal, cLen);
  return out;
}

/**
 * Decode an RFC 9605 §4.3 SFrame header from `input`, returning `{ kid, ctr, headerBytes, byteLength, isCanonical }`.
 * Defaults to `strictCanonical = true` per RFC 9605 §4.3 (`MUST` minimal encoding).
 */
export function decodeSFrameHeader(input, { strictCanonical = true } = {}) {
  const bytes = asUint8View(input);
  if (bytes.byteLength < 1) {
    throw new Error("Truncated SFrame header: empty packet");
  }
  const cfg = bytes[0];
  const xFlag = (cfg >> 7) & 1;
  const kBits = (cfg >> 4) & 0x07;
  const yFlag = (cfg >> 3) & 1;
  const cBits = cfg & 0x07;
  const kLen = xFlag === 1 ? kBits + 1 : 0;
  const cLen = yFlag === 1 ? cBits + 1 : 0;
  const total = 1 + kLen + cLen;
  if (bytes.byteLength < total) {
    throw new Error(`Truncated SFrame header: need ${total} bytes, got ${bytes.byteLength}`);
  }
  let isCanonical = true;
  let kid;
  if (xFlag === 0) {
    kid = BigInt(kBits);
  } else {
    kid = readBeUint(bytes, 1, kLen);
    if (kid < 8n || (kLen > 1 && bytes[1] === 0)) isCanonical = false;
  }
  let ctr;
  if (yFlag === 0) {
    ctr = BigInt(cBits);
  } else {
    const off = 1 + kLen;
    ctr = readBeUint(bytes, off, cLen);
    if (ctr < 8n || (cLen > 1 && bytes[off] === 0)) isCanonical = false;
  }
  if (strictCanonical && !isCanonical) {
    throw new Error("Non-canonical KID or CTR encoding in SFrame header");
  }
  return {
    kid,
    ctr,
    headerBytes: bytes.subarray(0, total),
    byteLength: total,
    isCanonical,
  };
}

/**
 * RFC 9605 §4.4.3 nonce construction: `sframe_salt XOR encode_big_endian(CTR, 12)`.
 */
export function formSFrameNonce(sframeSalt, ctr) {
  const salt = asUint8View(sframeSalt);
  if (salt.byteLength !== 12) {
    throw new RangeError(`sframeSalt must be exactly 12 bytes, got ${salt.byteLength}`);
  }
  const cVal = toU64(ctr, "CTR");
  const nonce = new Uint8Array(12);
  nonce.set(salt.subarray(0, 4), 0);
  for (let i = 0; i < 8; i++) {
    const cb = Number((cVal >> BigInt((7 - i) * 8)) & 0xffn);
    nonce[4 + i] = salt[4 + i] ^ cb;
  }
  return nonce;
}

function buildHkdfLabel(prefixBytes, kidBig, suiteId) {
  const out = new Uint8Array(prefixBytes.byteLength + 10);
  out.set(prefixBytes, 0);
  writeBeUint(out, prefixBytes.byteLength, kidBig, 8);
  out[prefixBytes.byteLength + 8] = (suiteId >> 8) & 0xff;
  out[prefixBytes.byteLength + 9] = suiteId & 0xff;
  return out;
}

async function hkdfExtractPrk(subtle, hashName, nh, ikmBytes, saltBytes = null) {
  const actualSalt = saltBytes && saltBytes.byteLength > 0 ? saltBytes : new Uint8Array(nh);
  const hmacSaltKey = await subtle.importKey(
    "raw",
    actualSalt,
    { name: "HMAC", hash: hashName },
    false,
    ["sign"],
  );
  const prkBuf = await subtle.sign("HMAC", hmacSaltKey, ikmBytes);
  return new Uint8Array(prkBuf);
}

async function hkdfExpandFromPrkKey(subtle, prkHmacKey, nh, infoBytes, lenBytes) {
  const rounds = Math.ceil(lenBytes / nh);
  if (rounds > 255) {
    throw new RangeError(`HKDF-Expand length ${lenBytes} exceeds 255 * ${nh}`);
  }
  const out = new Uint8Array(rounds * nh);
  let prev = new Uint8Array(0);
  const stepInput = new Uint8Array(nh + infoBytes.byteLength + 1);
  for (let i = 1; i <= rounds; i++) {
    const inLen = prev.byteLength + infoBytes.byteLength + 1;
    const view = stepInput.subarray(0, inLen);
    view.set(prev, 0);
    view.set(infoBytes, prev.byteLength);
    view[prev.byteLength + infoBytes.byteLength] = i;
    prev = new Uint8Array(await subtle.sign("HMAC", prkHmacKey, view));
    out.set(prev, (i - 1) * nh);
  }
  stepInput.fill(0);
  prev.fill(0);
  return out.subarray(0, lenBytes);
}

async function importPrkHmacKey(subtle, hashName, prkBytes) {
  return subtle.importKey("raw", prkBytes, { name: "HMAC", hash: hashName }, false, ["sign"]);
}

/**
 * RFC 9605 §4.4.2 `derive_key_salt(KID, base_key)`.
 */
export async function deriveSFrameKeySalt(cipherSuiteId, kid, baseKey) {
  const subtle = requireSubtle();
  const suite = resolveCipherSuite(cipherSuiteId);
  const kidBig = toU64(kid, "KID");
  const ikm = asUint8View(baseKey);

  const sframeSecret = await hkdfExtractPrk(subtle, suite.hash, suite.nh, ikm);
  const prkKey = await importPrkHmacKey(subtle, suite.hash, sframeSecret);
  const sframeKeyLabel = buildHkdfLabel(LABEL_PREFIX_KEY, kidBig, suite.id);
  const sframeSaltLabel = buildHkdfLabel(LABEL_PREFIX_SALT, kidBig, suite.id);

  const sframeKey = new Uint8Array(await hkdfExpandFromPrkKey(subtle, prkKey, suite.nh, sframeKeyLabel, suite.nk));
  const sframeSalt = new Uint8Array(await hkdfExpandFromPrkKey(subtle, prkKey, suite.nh, sframeSaltLabel, suite.nn));
  return {
    sframeKeyLabel,
    sframeSaltLabel,
    sframeSecret,
    sframeKey,
    sframeSalt,
  };
}

/**
 * RFC 9605 §5.1 forward-secrecy sender key ratchet (`"SFrame 1.0 Ratchet"`).
 */
export async function ratchetSFrameBaseKey(cipherSuiteId, baseKey) {
  const subtle = requireSubtle();
  const suite = resolveCipherSuite(cipherSuiteId);
  const sframeSecret = await hkdfExtractPrk(subtle, suite.hash, suite.nh, asUint8View(baseKey));
  const prkKey = await importPrkHmacKey(subtle, suite.hash, sframeSecret);
  sframeSecret.fill(0);
  return new Uint8Array(await hkdfExpandFromPrkKey(subtle, prkKey, suite.nh, LABEL_RATCHET, suite.nh));
}

function buildCtrHmacAuthData(nt, nonce, aad, innerCt) {
  const buf = new Uint8Array(24 + nonce.byteLength + aad.byteLength + innerCt.byteLength);
  writeBeUint(buf, 0, BigInt(aad.byteLength), 8);
  writeBeUint(buf, 8, BigInt(innerCt.byteLength), 8);
  writeBeUint(buf, 16, BigInt(nt), 8);
  let off = 24;
  buf.set(nonce, off);
  off += nonce.byteLength;
  buf.set(aad, off);
  off += aad.byteLength;
  buf.set(innerCt, off);
  return buf;
}

async function prepareCryptoKeyMaterial(subtle, suite, rawSframeKey, usages) {
  if (suite.mode === "AES-GCM") {
    const aesGcmKey = await subtle.importKey(
      "raw",
      rawSframeKey,
      { name: "AES-GCM", length: suite.nk * 8 },
      false,
      usages,
    );
    return { aesGcmKey, aesCtrKey: null, hmacKey: null };
  }
  const encSubkey = rawSframeKey.subarray(0, suite.nka);
  const authSubkey = rawSframeKey.subarray(suite.nka, suite.nk);
  const aesCtrKey = await subtle.importKey(
    "raw",
    encSubkey,
    { name: "AES-CTR", length: suite.nka * 8 },
    false,
    usages,
  );
  const hmacKey = await subtle.importKey(
    "raw",
    authSubkey,
    { name: "HMAC", hash: suite.hash },
    false,
    ["sign"],
  );
  return { aesGcmKey: null, aesCtrKey, hmacKey };
}

async function aeadSealWithPrepared(subtle, suite, keyMat, nonce, aad, plaintext) {
  if (plaintext.byteLength > MAX_SFRAME_PLAINTEXT_BYTES) {
    throw new RangeError(`Plaintext length ${plaintext.byteLength} exceeds maximum SFrame frame ceiling`);
  }
  if (suite.mode === "AES-GCM") {
    const ctBuf = await subtle.encrypt(
      { name: "AES-GCM", iv: nonce, additionalData: aad, tagLength: suite.nt * 8 },
      keyMat.aesGcmKey,
      plaintext,
    );
    return new Uint8Array(ctBuf);
  }
  const initialCounter = new Uint8Array(16);
  initialCounter.set(nonce, 0);
  const ctBuf = await subtle.encrypt(
    { name: "AES-CTR", counter: initialCounter, length: 32 },
    keyMat.aesCtrKey,
    plaintext,
  );
  const innerCt = new Uint8Array(ctBuf);
  const authData = buildCtrHmacAuthData(suite.nt, nonce, aad, innerCt);
  const fullMac = new Uint8Array(await subtle.sign("HMAC", keyMat.hmacKey, authData));
  const out = new Uint8Array(innerCt.byteLength + suite.nt);
  out.set(innerCt, 0);
  out.set(fullMac.subarray(0, suite.nt), innerCt.byteLength);
  return out;
}

async function aeadOpenWithPrepared(subtle, suite, keyMat, nonce, aad, ciphertext) {
  if (ciphertext.byteLength < suite.nt) {
    throw new Error("SFrame ciphertext shorter than authentication tag");
  }
  if (ciphertext.byteLength - suite.nt > MAX_SFRAME_PLAINTEXT_BYTES) {
    throw new RangeError("SFrame ciphertext exceeds maximum frame ceiling");
  }
  if (suite.mode === "AES-GCM") {
    const ptBuf = await subtle.decrypt(
      { name: "AES-GCM", iv: nonce, additionalData: aad, tagLength: suite.nt * 8 },
      keyMat.aesGcmKey,
      ciphertext,
    );
    return new Uint8Array(ptBuf);
  }
  const split = ciphertext.byteLength - suite.nt;
  const innerCt = ciphertext.subarray(0, split);
  const gotTag = ciphertext.subarray(split);
  const authData = buildCtrHmacAuthData(suite.nt, nonce, aad, innerCt);
  const fullMac = new Uint8Array(await subtle.sign("HMAC", keyMat.hmacKey, authData));
  if (!constantTimeEqual(gotTag, fullMac.subarray(0, suite.nt))) {
    throw new Error("SFrame HMAC authentication failed");
  }
  const initialCounter = new Uint8Array(16);
  initialCounter.set(nonce, 0);
  const ptBuf = await subtle.decrypt(
    { name: "AES-CTR", counter: initialCounter, length: 32 },
    keyMat.aesCtrKey,
    innerCt,
  );
  return new Uint8Array(ptBuf);
}

/**
 * Low-level RFC 9605 §4.5 / §4.5.1 AEAD encrypt (exposed for Appendix C.2 official vector verification).
 */
export async function sframeAeadSeal(cipherSuiteId, rawKey, nonce, aad, plaintext) {
  const subtle = requireSubtle();
  const suite = resolveCipherSuite(cipherSuiteId);
  const keyBytes = asUint8View(rawKey);
  const nonceBytes = asUint8View(nonce);
  if (keyBytes.byteLength !== suite.nk || nonceBytes.byteLength !== suite.nn) {
    throw new RangeError("Invalid AEAD key or nonce length");
  }
  const keyMat = await prepareCryptoKeyMaterial(subtle, suite, keyBytes, ["encrypt"]);
  return aeadSealWithPrepared(subtle, suite, keyMat, nonceBytes, asUint8View(aad), asUint8View(plaintext));
}

/**
 * Low-level RFC 9605 §4.5 / §4.5.1 AEAD decrypt (exposed for Appendix C.2 official vector verification).
 */
export async function sframeAeadOpen(cipherSuiteId, rawKey, nonce, aad, ciphertext) {
  const subtle = requireSubtle();
  const suite = resolveCipherSuite(cipherSuiteId);
  const keyBytes = asUint8View(rawKey);
  const nonceBytes = asUint8View(nonce);
  if (keyBytes.byteLength !== suite.nk || nonceBytes.byteLength !== suite.nn) {
    throw new RangeError("Invalid AEAD key or nonce length");
  }
  const keyMat = await prepareCryptoKeyMaterial(subtle, suite, keyBytes, ["decrypt"]);
  return aeadOpenWithPrepared(subtle, suite, keyMat, nonceBytes, asUint8View(aad), asUint8View(ciphertext));
}

function concatBytes(a, b) {
  if (!b || b.byteLength === 0) return a;
  const out = new Uint8Array(a.byteLength + b.byteLength);
  out.set(a, 0);
  out.set(b, a.byteLength);
  return out;
}

// Resubscribing can deliver cached frames a second time. Keep rejecting
// them, while allowing the meeting to distinguish a replay from a bad key.
export class SFrameReplayError extends Error {}

class ReplayWindow128 {
  constructor() {
    this.initialized = false;
    this.maxCtr = 0n;
    this.bitmap = 0n;
  }

  isDuplicateOrTooOld(ctr) {
    if (!this.initialized) return false;
    if (ctr > this.maxCtr) return false;
    const delta = this.maxCtr - ctr;
    if (delta >= REPLAY_WINDOW_SIZE) return true;
    return ((this.bitmap >> delta) & 1n) !== 0n;
  }

  commitAuthenticated(ctr) {
    if (!this.initialized) {
      this.initialized = true;
      this.maxCtr = ctr;
      this.bitmap = 1n;
      return;
    }
    if (ctr > this.maxCtr) {
      const shift = ctr - this.maxCtr;
      this.bitmap = shift >= REPLAY_WINDOW_SIZE ? 1n : ((this.bitmap << shift) | 1n) & REPLAY_WINDOW_MASK;
      this.maxCtr = ctr;
    } else {
      const delta = this.maxCtr - ctr;
      if (delta < REPLAY_WINDOW_SIZE) {
        this.bitmap |= 1n << delta;
      }
    }
  }
}

/**
 * Standard RFC 9605 `SFrameContext` enforcing send/receive KID separation (§4.4.1),
 * monotonic outbound counters (§9.1), and race-free per-KID 128-frame anti-replay (§9.3).
 */
export class SFrameContext {
  constructor(cipherSuiteId = SFRAME_SUITE_AES_128_GCM_SHA256_128, { antiReplay = true } = {}) {
    this.suite = resolveCipherSuite(cipherSuiteId);
    this.antiReplay = Boolean(antiReplay);
    this._sendKeys = new Map();
    this._recvKeys = new Map();
    this._pendingKids = new Set();
  }

  async addSendKey(kid, baseKey) {
    const subtle = requireSubtle();
    const kidBig = toU64(kid, "KID");
    if (this._sendKeys.has(kidBig) || this._recvKeys.has(kidBig) || this._pendingKids.has(kidBig)) {
      throw new Error(`KID ${kidBig} is already registered or pending (call removeKey before rotating)`);
    }
    this._pendingKids.add(kidBig);
    try {
      const derived = await deriveSFrameKeySalt(this.suite.id, kidBig, baseKey);
      const keyMat = await prepareCryptoKeyMaterial(subtle, this.suite, derived.sframeKey, ["encrypt"]);
      derived.sframeSecret.fill(0);
      derived.sframeKey.fill(0);
      if (this._sendKeys.has(kidBig) || this._recvKeys.has(kidBig)) {
        throw new Error(`Concurrent KID ${kidBig} registration conflict`);
      }
      this._sendKeys.set(kidBig, {
        keyMat,
        salt: derived.sframeSalt,
        nextCtr: 0n,
        exhausted: false,
      });
    } finally {
      this._pendingKids.delete(kidBig);
    }
  }

  async addRecvKey(kid, baseKey) {
    const subtle = requireSubtle();
    const kidBig = toU64(kid, "KID");
    if (this._sendKeys.has(kidBig) || this._recvKeys.has(kidBig) || this._pendingKids.has(kidBig)) {
      throw new Error(`KID ${kidBig} is already registered or pending (RFC 9605 §4.4.1)`);
    }
    this._pendingKids.add(kidBig);
    try {
      const derived = await deriveSFrameKeySalt(this.suite.id, kidBig, baseKey);
      const keyMat = await prepareCryptoKeyMaterial(subtle, this.suite, derived.sframeKey, ["decrypt"]);
      derived.sframeSecret.fill(0);
      derived.sframeKey.fill(0);
      if (this._sendKeys.has(kidBig) || this._recvKeys.has(kidBig)) {
        throw new Error(`Concurrent KID ${kidBig} registration conflict`);
      }
      this._recvKeys.set(kidBig, {
        keyMat,
        salt: derived.sframeSalt,
        replay: new ReplayWindow128(),
      });
    } finally {
      this._pendingKids.delete(kidBig);
    }
  }

  removeKey(kid) {
    const kidBig = toU64(kid, "KID");
    this._sendKeys.delete(kidBig);
    this._recvKeys.delete(kidBig);
  }

  async protect(kid, plaintext, metadata = new Uint8Array(0), explicitCtr = undefined) {
    const subtle = requireSubtle();
    const kidBig = toU64(kid, "KID");
    const entry = this._sendKeys.get(kidBig);
    if (!entry) throw new Error(`Missing SFrame send key for KID ${kidBig}`);
    let ctr;
    if (explicitCtr !== undefined) {
      ctr = toU64(explicitCtr, "CTR");
      if (entry.exhausted || ctr < entry.nextCtr) {
        throw new Error("SFrame counter reuse or exhaustion rejected");
      }
    } else {
      if (entry.exhausted) throw new Error("SFrame counter exhausted");
      ctr = entry.nextCtr;
    }
    if (ctr === MAX_U64) {
      entry.exhausted = true;
    } else {
      entry.nextCtr = ctr + 1n;
    }

    const header = encodeSFrameHeader(kidBig, ctr);
    const nonce = formSFrameNonce(entry.salt, ctr);
    const metaBytes = metadata ? asUint8View(metadata) : new Uint8Array(0);
    const aad = concatBytes(header, metaBytes);
    const ct = await aeadSealWithPrepared(subtle, this.suite, entry.keyMat, nonce, aad, asUint8View(plaintext));
    return concatBytes(header, ct);
  }

  async unprotect(sframeCiphertext, metadata = new Uint8Array(0)) {
    const subtle = requireSubtle();
    const wire = asUint8View(sframeCiphertext);
    const { kid, ctr, headerBytes, byteLength } = decodeSFrameHeader(wire, { strictCanonical: true });
    const entry = this._recvKeys.get(kid);
    if (!entry) throw new Error(`Missing SFrame receive key for KID ${kid}`);
    if (this.antiReplay && entry.replay.isDuplicateOrTooOld(ctr)) {
      throw new SFrameReplayError(`SFrame replay detected (KID=${kid}, CTR=${ctr})`);
    }
    const nonce = formSFrameNonce(entry.salt, ctr);
    const metaBytes = metadata ? asUint8View(metadata) : new Uint8Array(0);
    const aad = concatBytes(headerBytes, metaBytes);
    const body = wire.subarray(byteLength);
    const plaintext = await aeadOpenWithPrepared(subtle, this.suite, entry.keyMat, nonce, aad, body);
    if (this.antiReplay) {
      if (entry.replay.isDuplicateOrTooOld(ctr)) {
        plaintext.fill(0);
        throw new SFrameReplayError(`SFrame replay detected across concurrent unprotect (KID=${kid}, CTR=${ctr})`);
      }
      entry.replay.commitAuthenticated(ctr);
    }
    return { kid, ctr, plaintext };
  }
}

/**
 * Build the canonical length-prefixed binary `metadata` passed to RFC 9605 §4.4 `aad = header || metadata`.
 */
export function buildFrameMetadata(roomId, publisherUid, kind, groupId, objectId, isKeyframe) {
  const r = te.encode(String(roomId));
  const u = te.encode(String(publisherUid));
  const k = te.encode(String(kind));
  const out = new Uint8Array(
    FRAME_META_MAGIC.byteLength + 12 + r.byteLength + u.byteLength + k.byteLength + 17,
  );
  let off = 0;
  out.set(FRAME_META_MAGIC, off);
  off += FRAME_META_MAGIC.byteLength;
  off = writeLp32Bytes(out, off, r);
  off = writeLp32Bytes(out, off, u);
  off = writeLp32Bytes(out, off, k);
  writeBeUint(out, off, toU64(groupId, "groupId"), 8);
  off += 8;
  writeBeUint(out, off, toU64(objectId, "objectId"), 8);
  off += 8;
  out[off] = isKeyframe ? 1 : 0;
  return out;
}

async function deriveEpochPrkKeyFromPassphrase(subtle, suite, roomId, passphrase, epoch) {
  assertValidEpoch(epoch);
  const pbkdfKey = await subtle.importKey("raw", te.encode(passphrase), "PBKDF2", false, ["deriveBits"]);
  const salt = te.encode(
    epoch === 0 ? `lunacast-sframe-v1:${roomId}` : `lunacast-sframe-v1:${roomId}:e${epoch}`,
  );
  const epochSecret = new Uint8Array(
    await subtle.deriveBits(
      { name: "PBKDF2", hash: "SHA-256", salt, iterations: PBKDF2_ITERATIONS },
      pbkdfKey,
      256,
    ),
  );
  const roomPrkBytes = await hkdfExtractPrk(subtle, suite.hash, suite.nh, epochSecret);
  epochSecret.fill(0);
  const prkKey = await importPrkHmacKey(subtle, suite.hash, roomPrkBytes);
  roomPrkBytes.fill(0);
  return prkKey;
}

async function deriveEpochPrkKeyFromRawSecret(subtle, suite, rawSecret) {
  const secretView = asUint8View(rawSecret);
  if (secretView.byteLength !== 32) {
    throw new RangeError(`rawSecret must be exactly 32 bytes, got ${secretView.byteLength}`);
  }
  const roomPrkBytes = await hkdfExtractPrk(subtle, suite.hash, suite.nh, secretView);
  const prkKey = await importPrkHmacKey(subtle, suite.hash, roomPrkBytes);
  roomPrkBytes.fill(0);
  return prkKey;
}

async function createEpochSlot(subtle, suite, epoch, prkKey) {
  const fpInfo = epoch === 0 ? LABEL_ROOM_FP : concatBytes(LABEL_ROOM_FP, u32be(epoch));
  const fpBytes = await hkdfExpandFromPrkKey(subtle, prkKey, suite.nh, fpInfo, 32);
  return {
    epoch,
    prkKey,
    fingerprintHex: toHex(fpBytes.subarray(0, 4)),
    fullFingerprintHex: toHex(fpBytes),
    // Map<publisherUid, Map<"kind#kid", { keyMat, salt, replay }>>
    publisherRecvBuckets: new Map(),
  };
}

function buildRoomE2eeContextFromSlot(subtle, suite, roomId, roomIdBytes, antiReplay, initialSlot) {
  let activeSlot = initialSlot;
  // Flat single-slot grace window (`{ slot, expiresAtMs }` or `null`). Never chained.
  let prevSlotEntry = null;

  const usedSendStreamIds = new Set();
  const usedLocalRawKids = new Set();
  // Map<publisherUid, { windowStartMs, failCount }> shared across active & previous slots.
  const coldFailLimiter = new Map();

  async function deriveStreamBaseKeyForSlot(slot, publisherUid, kind, kidBig) {
    const uidBytes = te.encode(String(publisherUid));
    const kindBytes = te.encode(String(kind));
    const prefix = slot.epoch === 0 ? LABEL_ROOM_BASEKEY : LABEL_ROOM_EPOCH_BASEKEY;
    const epochBytes = slot.epoch === 0 ? 0 : 4;
    const info = new Uint8Array(
      prefix.byteLength + epochBytes + 20 + roomIdBytes.byteLength + uidBytes.byteLength + kindBytes.byteLength,
    );
    let off = 0;
    info.set(prefix, off);
    off += prefix.byteLength;
    if (slot.epoch !== 0) {
      info.set(u32be(slot.epoch), off);
      off += 4;
    }
    off = writeLp32Bytes(info, off, roomIdBytes);
    off = writeLp32Bytes(info, off, uidBytes);
    off = writeLp32Bytes(info, off, kindBytes);
    writeBeUint(info, off, kidBig, 8);
    return new Uint8Array(await hkdfExpandFromPrkKey(subtle, slot.prkKey, suite.nh, info, suite.nk));
  }

  function installNextSlot(previous, nextSlot, nowMs, graceMs, expectedFingerprint = "") {
    // Derivation yields to WebCrypto. Refuse to overwrite a newer manual or
    // automatic rotation, even when both originally targeted the same epoch.
    if (previous !== activeSlot) throw new Error("Concurrent SFrame rotation");
    if (typeof expectedFingerprint !== "string" ||
        (expectedFingerprint !== "" && !/^[0-9a-f]{8,64}$/.test(expectedFingerprint))) {
      throw new TypeError("Invalid SFrame fingerprint");
    }
    if (expectedFingerprint && !nextSlot.fullFingerprintHex.startsWith(expectedFingerprint)) return null;
    const prior = activeSlot;
    activeSlot = nextSlot;
    if (!Number.isFinite(graceMs) || graceMs <= 0) {
      prior.publisherRecvBuckets.clear();
      prevSlotEntry = null;
    } else {
      if (prevSlotEntry) {
        prevSlotEntry.slot.publisherRecvBuckets.clear();
      }
      prevSlotEntry = { slot: prior, expiresAtMs: nowMs + graceMs };
    }
    return activeSlot.epoch;
  }

  function allocateFreshStreamKid() {
    const rand = new Uint8Array(4);
    for (;;) {
      globalThis.crypto.getRandomValues(rand);
      const timeHi = BigInt(Date.now() >>> 0);
      const randLo =
        (BigInt(rand[0]) << 24n) |
        (BigInt(rand[1]) << 16n) |
        (BigInt(rand[2]) << 8n) |
        BigInt(rand[3]);
      let kid = (timeHi << 32n) | randLo;
      if (kid === 0n) kid = 1n;
      if (!usedLocalRawKids.has(kid)) {
        usedLocalRawKids.add(kid);
        return kid;
      }
    }
  }

  function checkColdPathRateLimit(publisherUid) {
    const now = typeof performance !== "undefined" ? performance.now() : Date.now();
    const st = coldFailLimiter.get(publisherUid);
    if (st && now - st.windowStartMs < COLD_FAIL_WINDOW_MS && st.failCount >= COLD_FAIL_BURST_CAP) {
      throw new Error(`Throttled unauthenticated SFrame KID flood from "${publisherUid}"`);
    }
  }

  function recordColdPathFailure(publisherUid) {
    const now = typeof performance !== "undefined" ? performance.now() : Date.now();
    const st = coldFailLimiter.get(publisherUid);
    if (!st || now - st.windowStartMs >= COLD_FAIL_WINDOW_MS) {
      if (coldFailLimiter.size >= 256 && !coldFailLimiter.has(publisherUid)) {
        coldFailLimiter.delete(coldFailLimiter.keys().next().value);
      }
      coldFailLimiter.set(publisherUid, { windowStartMs: now, failCount: 1 });
    } else {
      st.failCount += 1;
    }
  }

  async function tryCachedSlotDecrypt(slot, publisherUid, streamKey, kid, ctr, aad, body) {
    const existingBucket = slot.publisherRecvBuckets.get(publisherUid);
    const cached = existingBucket ? existingBucket.get(streamKey) : undefined;
    if (!cached) return null;
    if (antiReplay && cached.replay.isDuplicateOrTooOld(ctr)) {
      throw new SFrameReplayError(`SFrame replay detected (uid=${publisherUid}, KID=${kid}, CTR=${ctr})`);
    }
    const nonce = formSFrameNonce(cached.salt, ctr);
    const plaintext = await aeadOpenWithPrepared(subtle, suite, cached.keyMat, nonce, aad, body);
    if (antiReplay) {
      if (cached.replay.isDuplicateOrTooOld(ctr)) {
        plaintext.fill(0);
        throw new SFrameReplayError(`SFrame replay detected across concurrent decrypt (uid=${publisherUid}, KID=${kid}, CTR=${ctr})`);
      }
      cached.replay.commitAuthenticated(ctr);
    }
    existingBucket.delete(streamKey);
    existingBucket.set(streamKey, cached);
    return { kid, ctr, plaintext };
  }

  async function coldDecryptAndAdmit(slot, publisherUid, kind, streamKey, kid, ctr, aad, body) {
    const baseKey = await deriveStreamBaseKeyForSlot(slot, publisherUid, kind, kid);
    const derived = await deriveSFrameKeySalt(suite.id, kid, baseKey);
    baseKey.fill(0);
    const keyMat = await prepareCryptoKeyMaterial(subtle, suite, derived.sframeKey, ["decrypt"]);
    derived.sframeSecret.fill(0);
    derived.sframeKey.fill(0);

    const nonce = formSFrameNonce(derived.sframeSalt, ctr);
    const plaintext = await aeadOpenWithPrepared(subtle, suite, keyMat, nonce, aad, body);

    let bucket = slot.publisherRecvBuckets.get(publisherUid);
    if (!bucket) {
      if (slot.publisherRecvBuckets.size >= MAX_VERIFIED_PUBLISHER_BUCKETS) {
        slot.publisherRecvBuckets.delete(slot.publisherRecvBuckets.keys().next().value);
      }
      bucket = new Map();
      slot.publisherRecvBuckets.set(publisherUid, bucket);
    }
    const raced = bucket.get(streamKey);
    if (raced) {
      if (antiReplay) {
        if (raced.replay.isDuplicateOrTooOld(ctr)) {
          plaintext.fill(0);
          throw new SFrameReplayError(`SFrame replay detected across cold-path race (uid=${publisherUid}, KID=${kid}, CTR=${ctr})`);
        }
        raced.replay.commitAuthenticated(ctr);
      }
      return { kid, ctr, plaintext };
    }
    const replay = new ReplayWindow128();
    if (antiReplay) {
      replay.commitAuthenticated(ctr);
    }
    if (bucket.size >= MAX_VERIFIED_KIDS_PER_PUBLISHER) {
      bucket.delete(bucket.keys().next().value);
    }
    bucket.set(streamKey, { keyMat, salt: derived.sframeSalt, replay });
    return { kid, ctr, plaintext };
  }

  async function decryptFrameWithMeta(
    wireBytes,
    publisherUid,
    kind,
    groupId,
    objectId,
    isKeyframe,
    nowMs = Date.now(),
  ) {
    // Lazily erase expired previous epoch slot before decrypting.
    if (prevSlotEntry && nowMs > prevSlotEntry.expiresAtMs) {
      prevSlotEntry.slot.publisherRecvBuckets.clear();
      prevSlotEntry = null;
    }

    const wire = asUint8View(wireBytes);
    const { kid, ctr, headerBytes, byteLength } = decodeSFrameHeader(wire, { strictCanonical: true });
    if (wire.byteLength < byteLength + suite.nt) {
      throw new Error("Truncated or unencrypted media frame rejected under RFC 9605 SFrame");
    }
    const meta = buildFrameMetadata(roomId, publisherUid, kind, groupId, objectId, isKeyframe);
    const aad = concatBytes(headerBytes, meta);
    const body = wire.subarray(byteLength);
    const streamKey = `${kind}#${kid.toString()}`;

    // 1. Hot path: active epoch verified bucket.
    const activeHit = await tryCachedSlotDecrypt(activeSlot, publisherUid, streamKey, kid, ctr, aad, body);
    if (activeHit) return activeHit;

    // 2. Hot path: previous epoch verified bucket (in-flight frames inside grace window).
    const activePrev = prevSlotEntry;
    if (activePrev) {
      const prevHit = await tryCachedSlotDecrypt(activePrev.slot, publisherUid, streamKey, kid, ctr, aad, body);
      if (prevHit) return prevHit;
    }

    // 3. Cold path: bounded by one unified per-publisher failure rate limiter across both slots.
    checkColdPathRateLimit(publisherUid);
    const curActive = activeSlot;
    try {
      return await coldDecryptAndAdmit(curActive, publisherUid, kind, streamKey, kid, ctr, aad, body);
    } catch (activeErr) {
      if (activePrev && nowMs <= activePrev.expiresAtMs) {
        try {
          return await coldDecryptAndAdmit(activePrev.slot, publisherUid, kind, streamKey, kid, ctr, aad, body);
        } catch {
          recordColdPathFailure(publisherUid);
          throw activeErr;
        }
      }
      recordColdPathFailure(publisherUid);
      throw activeErr;
    }
  }

  return {
    roomId,
    cipherSuiteId: suite.id,
    cipherSuiteName: suite.name,
    get epoch() {
      return activeSlot.epoch;
    },
    get currentEpoch() {
      return activeSlot.epoch;
    },
    get fingerprintHex() {
      return activeSlot.fingerprintHex;
    },
    get fullFingerprintHex() {
      return activeSlot.fullFingerprintHex;
    },
    get hasPreviousEpoch() {
      return prevSlotEntry !== null;
    },

    /**
     * Path A: One-way forward-secrecy epoch ratchet (`1 <= steps <= 64`).
     */
    async rotateRatchet({ steps = 1, nowMs = Date.now(), graceMs = 10_000, expectedFingerprint } = {}) {
      const previous = activeSlot;
      if (!Number.isInteger(steps) || steps < 1 || steps > MAX_RATCHET_STEPS) {
        throw new RangeError(`ratchet steps must be in 1..${MAX_RATCHET_STEPS}, got ${steps}`);
      }
      if (activeSlot.epoch > 0xffff_ffff - steps) {
        throw new RangeError("SFrame epoch overflow");
      }
      let curEpoch = activeSlot.epoch;
      let curPrkKey = activeSlot.prkKey;
      for (let i = 0; i < steps; i += 1) {
        const nextEpoch = curEpoch + 1;
        const info = concatBytes(LABEL_ROOM_EPOCH_RATCHET, u32be(nextEpoch));
        const nextSecret = await hkdfExpandFromPrkKey(subtle, curPrkKey, suite.nh, info, 32);
        const nextPrkBytes = await hkdfExtractPrk(subtle, suite.hash, suite.nh, nextSecret);
        nextSecret.fill(0);
        curPrkKey = await importPrkHmacKey(subtle, suite.hash, nextPrkBytes);
        nextPrkBytes.fill(0);
        curEpoch = nextEpoch;
      }
      const nextSlot = await createEpochSlot(subtle, suite, curEpoch, curPrkKey);
      return installNextSlot(previous, nextSlot, nowMs, graceMs, expectedFingerprint);
    },

    /**
     * Path B (Passphrase): Post-compromise rotation injecting a new passphrase at `epoch + 1`.
     */
    async rotatePassphrase(newPassphrase, { nowMs = Date.now(), graceMs = 10_000, expectedFingerprint } = {}) {
      const previous = activeSlot;
      const clean = typeof newPassphrase === "string" ? newPassphrase : "";
      if (!clean) {
        throw new TypeError("newPassphrase must be a non-empty string");
      }
      if (activeSlot.epoch === 0xffff_ffff) {
        throw new RangeError("SFrame epoch overflow");
      }
      const nextEpoch = activeSlot.epoch + 1;
      const nextPrkKey = await deriveEpochPrkKeyFromPassphrase(subtle, suite, roomId, clean, nextEpoch);
      const nextSlot = await createEpochSlot(subtle, suite, nextEpoch, nextPrkKey);
      return installNextSlot(previous, nextSlot, nowMs, graceMs, expectedFingerprint);
    },

    /**
     * Path B (Raw Secret): Post-compromise rotation injecting a 32-byte external secret at
     * `epoch + 1` (or caller-specified bounded `targetEpoch` for external KMS/MLS alignment).
     */
    async rotateRawSecret(rawSecret, { nowMs = Date.now(), graceMs = 10_000, targetEpoch = undefined, expectedFingerprint } = {}) {
      const previous = activeSlot;
      if (activeSlot.epoch === 0xffff_ffff) {
        throw new RangeError("SFrame epoch overflow");
      }
      const nextEpoch = targetEpoch !== undefined ? Number(targetEpoch) : activeSlot.epoch + 1;
      if (
        !Number.isInteger(nextEpoch) ||
        nextEpoch <= activeSlot.epoch ||
        nextEpoch > 0xffff_ffff ||
        nextEpoch - activeSlot.epoch > MAX_RATCHET_STEPS
      ) {
        throw new RangeError(`Invalid targetEpoch ${nextEpoch} from active epoch ${activeSlot.epoch}`);
      }
      const nextPrkKey = await deriveEpochPrkKeyFromRawSecret(subtle, suite, rawSecret);
      const nextSlot = await createEpochSlot(subtle, suite, nextEpoch, nextPrkKey);
      return installNextSlot(previous, nextSlot, nowMs, graceMs, expectedFingerprint);
    },

    dropPreviousEpoch() {
      if (prevSlotEntry) {
        prevSlotEntry.slot.publisherRecvBuckets.clear();
        prevSlotEntry = null;
      }
    },

    deriveStreamBaseKey: (publisherUid, kind, kid) =>
      deriveStreamBaseKeyForSlot(activeSlot, publisherUid, kind, toU64(kid, "KID")),

    /**
     * Create a per-encoder-stream RFC 9605 encryptor bound to the current active epoch with a fresh
     * 64-bit `KID` (or caller-supplied `explicitKid` for deterministic vector testing) and monotonic `CTR`.
     */
    createStreamEncryptor(publisherUid, kind, explicitKid = undefined) {
      if (!publisherUid || !kind) {
        throw new TypeError("publisherUid and kind must be non-empty strings");
      }
      const kidBig = explicitKid !== undefined ? toU64(explicitKid, "KID") : allocateFreshStreamKid();
      const sendId = `${publisherUid}#${kind}#${kidBig.toString()}`;
      if (usedSendStreamIds.has(sendId)) {
        throw new Error(`Duplicate outbound SFrame KID ${kidBig} for (${publisherUid}, ${kind})`);
      }
      usedSendStreamIds.add(sendId);

      const boundSlot = activeSlot;
      let nextCtr = 0n;
      let exhausted = false;
      const readyPromise = (async () => {
        const baseKey = await deriveStreamBaseKeyForSlot(boundSlot, publisherUid, kind, kidBig);
        const derived = await deriveSFrameKeySalt(suite.id, kidBig, baseKey);
        baseKey.fill(0);
        const keyMat = await prepareCryptoKeyMaterial(subtle, suite, derived.sframeKey, ["encrypt"]);
        derived.sframeSecret.fill(0);
        derived.sframeKey.fill(0);
        return { keyMat, salt: derived.sframeSalt };
      })();

      const encryptFrame = async function encryptFrame(plainBytes, groupId, objectId, isKeyframe) {
        if (activeSlot !== boundSlot) throw new Error("SFrame sender epoch retired");
        if (exhausted) throw new Error("SFrame stream counter exhausted");
        const ctr = nextCtr;
        if (ctr === MAX_U64) exhausted = true;
        else nextCtr = ctr + 1n;

        const { keyMat, salt } = await readyPromise;
        const header = encodeSFrameHeader(kidBig, ctr);
        const nonce = formSFrameNonce(salt, ctr);
        const meta = buildFrameMetadata(roomId, publisherUid, kind, groupId, objectId, isKeyframe);
        const aad = concatBytes(header, meta);
        const ct = await aeadSealWithPrepared(subtle, suite, keyMat, nonce, aad, asUint8View(plainBytes));
        if (activeSlot !== boundSlot) throw new Error("SFrame sender epoch retired");
        return concatBytes(header, ct);
      };
      encryptFrame.kid = kidBig;
      encryptFrame.epoch = boundSlot.epoch;
      return encryptFrame;
    },

    decryptFrameWithMeta,

    async decryptFrame(wireBytes, publisherUid, kind, groupId, objectId, isKeyframe, nowMs = Date.now()) {
      const res = await decryptFrameWithMeta(
        wireBytes,
        publisherUid,
        kind,
        groupId,
        objectId,
        isKeyframe,
        nowMs,
      );
      return res.plaintext;
    },
  };
}

/**
 * Derive a room-bound non-extractable RFC 9605 SFrame media encryption context from `passphrase`.
 * Bit-for-bit interoperable with MoonBit `RoomSFrameKeyring::from_passphrase`.
 */
export async function createRoomE2eeContext(
  roomId,
  passphrase,
  { cipherSuite = SFRAME_SUITE_AES_128_GCM_SHA256_128, antiReplay = true, epoch = 0 } = {},
) {
  const cleanPass = typeof passphrase === "string" ? passphrase : "";
  if (!cleanPass) return null;
  if (typeof roomId !== "string" || roomId.length === 0) {
    throw new TypeError("roomId must be a non-empty string when creating SFrame E2EE context");
  }
  const subtle = requireSubtle();
  const suite = resolveCipherSuite(cipherSuite);
  const roomIdBytes = te.encode(roomId);
  const prkKey = await deriveEpochPrkKeyFromPassphrase(subtle, suite, roomId, cleanPass, epoch);
  const slot = await createEpochSlot(subtle, suite, epoch, prkKey);
  return buildRoomE2eeContextFromSlot(subtle, suite, roomId, roomIdBytes, antiReplay, slot);
}

/**
 * Derive a room-bound non-extractable RFC 9605 SFrame context from an external 32-byte root secret.
 * Bit-for-bit interoperable with MoonBit `RoomSFrameKeyring::from_raw_secret`.
 */
export async function createRoomE2eeContextFromRawSecret(
  roomId,
  rawSecret,
  { cipherSuite = SFRAME_SUITE_AES_128_GCM_SHA256_128, antiReplay = true, epoch = 0 } = {},
) {
  if (typeof roomId !== "string" || roomId.length === 0) {
    throw new TypeError("roomId must be a non-empty string when creating SFrame E2EE context");
  }
  assertValidEpoch(epoch);
  const subtle = requireSubtle();
  const suite = resolveCipherSuite(cipherSuite);
  const roomIdBytes = te.encode(roomId);
  const prkKey = await deriveEpochPrkKeyFromRawSecret(subtle, suite, rawSecret);
  const slot = await createEpochSlot(subtle, suite, epoch, prkKey);
  return buildRoomE2eeContextFromSlot(subtle, suite, roomId, roomIdBytes, antiReplay, slot);
}

// ---------------------------------------------------------------------------
// Standard `draft-ietf-moq-secure-objects` + MSF (`draft-ietf-moq-msf-02`)
// Bit-for-bit interoperable with MoonBit `sframe/secure_objects.mbt`.
// ---------------------------------------------------------------------------

const SO_KDF_PREFIX = te.encode("MOQ Secure Objects 1.0 ");
const SO_AAD_PREFIX = te.encode("MOQ-SO-AAD-v1");
const SO_MAX_OBJECT_ID = 0xffffffffn;

export const MOQ_SECURE_OBJECTS_SUITES = Object.freeze({
  "aes-128-gcm-sha256": SFRAME_SUITE_AES_128_GCM_SHA256_128,
  "aes-256-gcm-sha512": SFRAME_SUITE_AES_256_GCM_SHA512_128,
  "aes-128-ctr-hmac-sha256-80": SFRAME_SUITE_AES_128_CTR_HMAC_SHA256_80,
});

function resolveSecureObjectsSuite(suiteOrName) {
  const id =
    typeof suiteOrName === "string"
      ? MOQ_SECURE_OBJECTS_SUITES[suiteOrName]
      : suiteOrName;
  if (
    id !== SFRAME_SUITE_AES_128_GCM_SHA256_128 &&
    id !== SFRAME_SUITE_AES_256_GCM_SHA512_128 &&
    id !== SFRAME_SUITE_AES_128_CTR_HMAC_SHA256_80
  ) {
    throw new RangeError(`Unsupported moq-secure-objects cipher suite: ${suiteOrName}`);
  }
  return resolveCipherSuite(id);
}

function writeU32BE(out, off, n) {
  out[off] = (n >>> 24) & 0xff;
  out[off + 1] = (n >>> 16) & 0xff;
  out[off + 2] = (n >>> 8) & 0xff;
  out[off + 3] = n & 0xff;
}

function buildSecureObjectsKdfInfo(suiteId, trackNsWire, trackName, kidBig, roleSuffixBytes) {
  const out = new Uint8Array(
    SO_KDF_PREFIX.byteLength +
      2 +
      4 +
      trackNsWire.byteLength +
      4 +
      trackName.byteLength +
      8 +
      roleSuffixBytes.byteLength,
  );
  let off = 0;
  out.set(SO_KDF_PREFIX, off);
  off += SO_KDF_PREFIX.byteLength;
  out[off++] = (suiteId >> 8) & 0xff;
  out[off++] = suiteId & 0xff;
  writeU32BE(out, off, trackNsWire.byteLength);
  off += 4;
  out.set(trackNsWire, off);
  off += trackNsWire.byteLength;
  writeU32BE(out, off, trackName.byteLength);
  off += 4;
  out.set(trackName, off);
  off += trackName.byteLength;
  writeBeUint(out, off, kidBig, 8);
  off += 8;
  out.set(roleSuffixBytes, off);
  return out;
}

export function formSecureObjectNonce(saltBytes, groupId, objectId) {
  const salt = asUint8View(saltBytes);
  if (salt.byteLength !== 12) {
    throw new RangeError(`secure object salt must be 12 bytes, got ${salt.byteLength}`);
  }
  const gBig = toU64(groupId, "groupId");
  const oBig = toU64(objectId, "objectId");
  if (oBig > SO_MAX_OBJECT_ID) {
    throw new RangeError("secure object objectId exceeds 32-bit nonce budget");
  }
  const nonce = new Uint8Array(12);
  for (let i = 0; i < 8; i++) {
    nonce[i] = salt[i] ^ Number((gBig >> BigInt((7 - i) * 8)) & 0xffn);
  }
  for (let j = 0; j < 4; j++) {
    nonce[8 + j] = salt[8 + j] ^ Number((oBig >> BigInt((3 - j) * 8)) & 0xffn);
  }
  return nonce;
}

export function buildSecureObjectAad(
  suiteOrName,
  trackNsWire,
  trackName,
  groupId,
  objectId,
  kid,
  immutableProps = new Uint8Array(0),
) {
  const suite = resolveSecureObjectsSuite(suiteOrName);
  const ns = asUint8View(trackNsWire);
  const tn = asUint8View(trackName);
  const ip = asUint8View(immutableProps);
  const gBig = toU64(groupId, "groupId");
  const oBig = toU64(objectId, "objectId");
  const kBig = toU64(kid, "kid");
  const out = new Uint8Array(
    SO_AAD_PREFIX.byteLength + 2 + 4 + ns.byteLength + 4 + tn.byteLength + 24 + 4 + ip.byteLength,
  );
  let off = 0;
  out.set(SO_AAD_PREFIX, off);
  off += SO_AAD_PREFIX.byteLength;
  out[off++] = (suite.id >> 8) & 0xff;
  out[off++] = suite.id & 0xff;
  writeU32BE(out, off, ns.byteLength);
  off += 4;
  out.set(ns, off);
  off += ns.byteLength;
  writeU32BE(out, off, tn.byteLength);
  off += 4;
  out.set(tn, off);
  off += tn.byteLength;
  writeBeUint(out, off, gBig, 8);
  off += 8;
  writeBeUint(out, off, oBig, 8);
  off += 8;
  writeBeUint(out, off, kBig, 8);
  off += 8;
  writeU32BE(out, off, ip.byteLength);
  off += 4;
  out.set(ip, off);
  return out;
}

export async function deriveSecureObjectKeys(
  suiteOrName,
  trackBaseKey,
  trackNsWire,
  trackName,
  kid,
) {
  const subtle = requireSubtle();
  const suite = resolveSecureObjectsSuite(suiteOrName);
  const baseKey = asUint8View(trackBaseKey);
  if (baseKey.byteLength < 16) {
    throw new RangeError("trackBaseKey must be at least 16 bytes");
  }
  const ns = asUint8View(trackNsWire);
  const tn = asUint8View(trackName);
  const kBig = toU64(kid, "kid");
  const prk = await hkdfExtractPrk(subtle, suite.hash, suite.nh, baseKey);
  const prkKey = await importPrkHmacKey(subtle, suite.hash, prk);
  const keyInfo = buildSecureObjectsKdfInfo(suite.id, ns, tn, kBig, te.encode(" key"));
  const saltInfo = buildSecureObjectsKdfInfo(suite.id, ns, tn, kBig, te.encode(" salt"));
  const key = new Uint8Array(await hkdfExpandFromPrkKey(subtle, prkKey, suite.nh, keyInfo, suite.nk));
  const salt = new Uint8Array(await hkdfExpandFromPrkKey(subtle, prkKey, suite.nh, saltInfo, suite.nn));
  prk.fill(0);
  return { key, salt };
}

export async function createSecureObjectsContext(
  suiteOrName,
  trackBaseKey,
  trackNsWire,
  trackName,
  kid,
) {
  const subtle = requireSubtle();
  const suite = resolveSecureObjectsSuite(suiteOrName);
  const ns = new Uint8Array(asUint8View(trackNsWire));
  const tn = new Uint8Array(asUint8View(trackName));
  const kBig = toU64(kid, "kid");
  const { key, salt } = await deriveSecureObjectKeys(suite.id, trackBaseKey, ns, tn, kBig);
  const encKeyMat = await prepareCryptoKeyMaterial(subtle, suite, key, ["encrypt"]);
  const decKeyMat = await prepareCryptoKeyMaterial(subtle, suite, key, ["decrypt"]);
  key.fill(0);
  let hasSealed = false;
  let lastGroupId = 0n;
  let lastObjectId = 0n;
  return {
    kid: kBig,
    suiteId: suite.id,
    async sealObject(groupId, objectId, immutableProps, plaintext) {
      const gBig = toU64(groupId, "groupId");
      const oBig = toU64(objectId, "objectId");
      if (
        hasSealed &&
        (gBig < lastGroupId || (gBig === lastGroupId && oBig <= lastObjectId))
      ) {
        throw new RangeError(
          "secure object (groupId, objectId) must strictly increase per sender context",
        );
      }
      const nonce = formSecureObjectNonce(salt, gBig, oBig);
      const aad = buildSecureObjectAad(suite.id, ns, tn, gBig, oBig, kBig, immutableProps);
      const ct = await aeadSealWithPrepared(
        subtle,
        suite,
        encKeyMat,
        nonce,
        aad,
        asUint8View(plaintext),
      );
      hasSealed = true;
      lastGroupId = gBig;
      lastObjectId = oBig;
      return ct;
    },
    async openObject(groupId, objectId, immutableProps, ciphertext) {
      const nonce = formSecureObjectNonce(salt, groupId, objectId);
      const aad = buildSecureObjectAad(suite.id, ns, tn, groupId, objectId, kBig, immutableProps);
      return aeadOpenWithPrepared(subtle, suite, decKeyMat, nonce, aad, asUint8View(ciphertext));
    },
  };
}

// ---------------------------------------------------------------------------
// LOC-05 Private Properties (`0x0A`) E2EE Payload Framing
// Bit-for-bit interoperable with MoonBit `loc/private_props.mbt`.
// ---------------------------------------------------------------------------

export const LOC_PROP_PRIVATE_PROPERTIES = 0x0an;

function encodeQuicVarint(val) {
  const v = BigInt(val);
  if (v < 0n || v > 0x3fffffffffffffffn) {
    throw new RangeError(`QUIC varint out of range: ${val}`);
  }
  if (v <= 63n) return new Uint8Array([Number(v)]);
  if (v <= 16383n) {
    return new Uint8Array([0x40 | Number((v >> 8n) & 0x3fn), Number(v & 0xffn)]);
  }
  if (v <= 1073741823n) {
    return new Uint8Array([
      0x80 | Number((v >> 24n) & 0x3fn),
      Number((v >> 16n) & 0xffn),
      Number((v >> 8n) & 0xffn),
      Number(v & 0xffn),
    ]);
  }
  const out = new Uint8Array(8);
  out[0] = 0xc0 | Number((v >> 56n) & 0x3fn);
  for (let i = 1; i < 8; i++) {
    out[i] = Number((v >> BigInt((7 - i) * 8)) & 0xffn);
  }
  return out;
}

function decodeQuicVarint(buf, offset = 0) {
  if (offset >= buf.byteLength) {
    throw new Error("Truncated QUIC varint");
  }
  const first = buf[offset];
  const prefix = first >>> 6;
  const len = 1 << prefix;
  if (offset + len > buf.byteLength) {
    throw new Error("Truncated QUIC varint");
  }
  let v = BigInt(first & 0x3f);
  for (let i = 1; i < len; i++) {
    v = (v << 8n) | BigInt(buf[offset + i]);
  }
  return { value: v, bytesRead: len };
}

export function encodePrivateLocPayload(privatePropsKvp, mediaPayload) {
  const kvp = asUint8View(privatePropsKvp);
  const media = asUint8View(mediaPayload);
  const tagBytes = encodeQuicVarint(LOC_PROP_PRIVATE_PROPERTIES);
  const lenBytes = encodeQuicVarint(kvp.byteLength);
  const out = new Uint8Array(
    tagBytes.byteLength + lenBytes.byteLength + kvp.byteLength + media.byteLength,
  );
  let off = 0;
  out.set(tagBytes, off);
  off += tagBytes.byteLength;
  out.set(lenBytes, off);
  off += lenBytes.byteLength;
  out.set(kvp, off);
  off += kvp.byteLength;
  out.set(media, off);
  return out;
}

export function decodePrivateLocPayload(plaintext) {
  const raw = asUint8View(plaintext);
  const tagRes = decodeQuicVarint(raw, 0);
  if (tagRes.value !== LOC_PROP_PRIVATE_PROPERTIES) {
    throw new Error(`Expected LOC Private Properties tag 0x0A, got 0x${tagRes.value.toString(16)}`);
  }
  const lenRes = decodeQuicVarint(raw, tagRes.bytesRead);
  const off = tagRes.bytesRead + lenRes.bytesRead;
  const rem = BigInt(raw.byteLength - off);
  if (lenRes.value > rem) {
    throw new Error("LOC Private Properties length exceeds decrypted payload");
  }
  const propLen = Number(lenRes.value);
  return {
    privatePropsRaw: raw.subarray(off, off + propLen),
    mediaPayload: raw.subarray(off + propLen),
  };
}

// ----------------------------------------------------------------------------
// Stage 8.2 (Decision 3A): Enterprise E2EE Automatic Epoch Coordinator
// - Handles admin-authenticated `e2ee-ctrl` MSF `eventtimeline` records
//   (`eventType = "lunacast.e2ee.epoch.v1"`).
// - Strictly rejects plaintext key material inside event JSON (zero-knowledge SFU!).
// - Enforces bounded monotonic jump `curEpoch < nextEpoch <= curEpoch + 64`.
// - Preserves flat dual-slot `prev_epoch` grace window (default 10,000 ms).
// - Delegates `"external-kms"` / `"mls"` to pluggable authenticated key provider.
// ----------------------------------------------------------------------------

export const E2EE_EPOCH_EVENT_TYPE = "lunacast.e2ee.epoch.v1";
export const E2EE_MAX_EPOCH_JUMP = 64;
const FORBIDDEN_E2EE_CTRL_KEY_FIELDS = new Set([
  "rawSecret",
  "raw_secret",
  "trackBaseKey",
  "track_base_key",
  "baseKey",
  "base_key",
  "secret",
  "passphrase",
  "key",
]);

function assertNoForbiddenKeyFieldsRecursive(val, depth = 0) {
  if (depth > 8) {
    throw new Error("e2ee-ctrl record exceeds max nesting depth (8)");
  }
  if (!val || typeof val !== "object") return;
  if (Array.isArray(val)) {
    for (const item of val) assertNoForbiddenKeyFieldsRecursive(item, depth + 1);
    return;
  }
  for (const [k, v] of Object.entries(val)) {
    if (FORBIDDEN_E2EE_CTRL_KEY_FIELDS.has(k)) {
      throw new Error(`Forbidden plaintext key field '${k}' in e2ee-ctrl event`);
    }
    assertNoForbiddenKeyFieldsRecursive(v, depth + 1);
  }
}

export function validateE2eeEpochControlRecord(data) {
  if (!data || typeof data !== "object" || Array.isArray(data)) {
    throw new Error("e2ee-ctrl record data must be a JSON object");
  }
  assertNoForbiddenKeyFieldsRecursive(data, 0);
  const epoch = data.epoch;
  if (!Number.isInteger(epoch) || epoch < 1 || epoch > 0xffff_ffff) {
    throw new Error("e2ee-ctrl record requires integer epoch in 1..4294967295");
  }
  const scheme = String(data.scheme || "sframe").trim().toLowerCase();
  if (scheme !== "sframe" && scheme !== "moq-secure-objects") {
    throw new Error(`Unsupported e2ee-ctrl scheme '${scheme}'`);
  }
  const keyDelivery = String(data.key_delivery || "ratchet").trim().toLowerCase();
  if (keyDelivery !== "ratchet" && keyDelivery !== "external-kms" && keyDelivery !== "mls") {
    throw new Error(`Unsupported e2ee-ctrl key_delivery '${keyDelivery}'`);
  }
  const graceRaw = data.grace_ms === undefined ? 10_000 : Number(data.grace_ms);
  if (!Number.isFinite(graceRaw) || graceRaw < 0 || graceRaw > 300_000) {
    throw new Error("e2ee-ctrl grace_ms must be in 0..300000");
  }
  const fingerprint = data.fingerprint === undefined ? "" : String(data.fingerprint).trim().toLowerCase();
  if (data.fingerprint !== undefined && (typeof data.fingerprint !== "string" || !/^[0-9a-f]{8,64}$/.test(fingerprint))) {
    throw new Error("e2ee-ctrl fingerprint must be lowercase hex (8..64 chars)");
  }
  return {
    epoch,
    scheme,
    keyDelivery,
    graceMs: Math.trunc(graceRaw),
    fingerprint,
  };
}

export class E2eeEpochCoordinator {
  constructor(roomE2eeCtx, { onExternalKeyRequest = null, onRotated = null, maxJump = E2EE_MAX_EPOCH_JUMP } = {}) {
    if (!roomE2eeCtx) {
      throw new Error("E2eeEpochCoordinator requires an active roomE2eeCtx");
    }
    this.ctx = roomE2eeCtx;
    this.onExternalKeyRequest = onExternalKeyRequest;
    this.onRotated = onRotated;
    this.maxJump = Math.max(1, Math.min(E2EE_MAX_EPOCH_JUMP, Number(maxJump) || E2EE_MAX_EPOCH_JUMP));
    this._chain = Promise.resolve();
  }

  async handleControlRecord(rawData, { nowMs = Date.now() } = {}) {
    const parsed = validateE2eeEpochControlRecord(rawData);
    const run = async () => {
      const curEpoch = Number(this.ctx.epoch);
      if (parsed.epoch <= curEpoch) {
        return { applied: false, reason: "stale_epoch", curEpoch, targetEpoch: parsed.epoch };
      }
      const delta = parsed.epoch - curEpoch;
      if (delta > this.maxJump) {
        return { applied: false, reason: "epoch_jump_exceeds_guard", curEpoch, targetEpoch: parsed.epoch };
      }
      const options = {nowMs, graceMs: parsed.graceMs, expectedFingerprint: parsed.fingerprint};
      let installed;
      if (parsed.keyDelivery === "ratchet") {
        installed = await this.ctx.rotateRatchet({...options, steps: delta});
      } else {
        if (typeof this.onExternalKeyRequest !== "function") {
          return { applied: false, reason: "missing_external_kms_provider", curEpoch, targetEpoch: parsed.epoch };
        }
        const rawSecret = await this.onExternalKeyRequest({ ...parsed, curEpoch });
        const bytes = asUint8View(rawSecret);
        if (bytes.byteLength !== 32) {
          throw new Error("External KMS/MLS provider must return exactly 32 bytes raw_secret");
        }
        if (this.ctx.epoch !== curEpoch) throw new Error("Concurrent SFrame rotation");
        installed = await this.ctx.rotateRawSecret(bytes, {...options, targetEpoch: parsed.epoch});
      }
      if (installed === null) {
        return {applied: false, reason: "fingerprint_mismatch", curEpoch, targetEpoch: parsed.epoch};
      }
      const out = {
        applied: true,
        epoch: Number(this.ctx.epoch),
        keyDelivery: parsed.keyDelivery,
        graceMs: parsed.graceMs,
        fingerprintHex: this.ctx.fingerprintHex,
        fullFingerprintHex: this.ctx.fullFingerprintHex,
      };
      if (typeof this.onRotated === "function") {
        await this.onRotated(out);
      }
      return out;
    };
    const next = this._chain.then(run, run);
    this._chain = next.catch(() => {});
    return next;
  }
}
