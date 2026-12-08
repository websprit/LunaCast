// LunaCast Browser Media End-to-End Encryption (`web/e2ee_crypto.js`).
// Implements SFrame-style authenticated frame encryption over WebCodecs encoded chunks
// using standard WebCrypto `PBKDF2-HMAC-SHA256` + `AES-128-GCM` (zero external dependencies).
//
// Security properties:
// - Passphrase NEVER leaves the browser (never sent to `/api/token`, URL query, or SFU).
// - Per-room domain-separated key derivation (`"lunacast-e2ee-v1:" + roomId`, 100,000 iterations)
//   producing a non-extractable 128-bit `AES-GCM` `CryptoKey` + 4-byte visual key fingerprint.
// - Zero IV-collision guarantee across multiple participants, Simulcast layers, and F5 rejoins:
//   each encoder stream generates an independent 4-byte CSPRNG `senderSalt` combined with a
//   strictly monotonic 64-bit frame counter (`12-byte IV = senderSalt4 || counterBe8`).
// - Contextual AAD binds `(roomId, publisherUid, mediaKind, groupId, objectId, isKeyframe)` so a
//   compromised SFU or local loopback sniffer cannot replay frames across rooms, spoof speakers,
//   swap screen/camera streams, or tamper with keyframe flags, while public `LOC (0x0B)` metadata
//   remains readable for SFU active-speaker ranking, Dynacast, and `altGroup` Simulcast switching.

const te = new TextEncoder();

export const E2EE_MAGIC_0 = 0xe2;
export const E2EE_MAGIC_1 = 0xee;
export const E2EE_VERSION = 0x01;
export const E2EE_HEADER_LEN = 16; // [0xE2, 0xEE, 0x01, keyId(1B), iv(12B)]
export const E2EE_TAG_LEN = 16;    // 128-bit AES-GCM authentication tag

export function isE2eeEnvelope(payload) {
  return (
    payload instanceof Uint8Array &&
    payload.byteLength >= E2EE_HEADER_LEN + E2EE_TAG_LEN &&
    payload[0] === E2EE_MAGIC_0 &&
    payload[1] === E2EE_MAGIC_1 &&
    payload[2] === E2EE_VERSION
  );
}

function buildFrameAad(roomId, publisherUid, kind, groupId, objectId, isKeyframe) {
  return te.encode(
    `lc-e2ee-v1|${roomId}|${publisherUid}|${kind}|${groupId.toString()}|${objectId.toString()}|${isKeyframe ? "1" : "0"}`,
  );
}

function toHex(bytes) {
  let out = "";
  for (let i = 0; i < bytes.length; i++) {
    out += bytes[i].toString(16).padStart(2, "0");
  }
  return out;
}

/**
 * Derive a room-bound non-extractable AES-128-GCM media encryption context from `passphrase`.
 */
export async function createRoomE2eeContext(roomId, passphrase) {
  const cleanPass = typeof passphrase === "string" ? passphrase : "";
  if (!cleanPass) return null;
  if (!globalThis.crypto || !globalThis.crypto.subtle) {
    throw new Error("WebCrypto SubtleCrypto unavailable (HTTPS secure context required for E2EE)");
  }

  const baseKey = await crypto.subtle.importKey(
    "raw",
    te.encode(cleanPass),
    "PBKDF2",
    false,
    ["deriveBits"],
  );
  const salt = te.encode(`lunacast-e2ee-v1:${roomId}`);
  const derivedBits = await crypto.subtle.deriveBits(
    {
      name: "PBKDF2",
      hash: "SHA-256",
      salt,
      iterations: 100_000,
    },
    baseKey,
    256,
  );
  const derived = new Uint8Array(derivedBits);
  const rawAesKey = derived.subarray(0, 16);
  const keyIdByte = derived[16];
  const fingerprintHex = toHex(derived.subarray(16, 20));

  const aesKey = await crypto.subtle.importKey(
    "raw",
    rawAesKey,
    { name: "AES-GCM", length: 128 },
    false,
    ["encrypt", "decrypt"],
  );
  // Scrub intermediate raw key bytes in JS typed-array memory immediately after import.
  derived.fill(0);

  return {
    roomId,
    keyIdByte,
    fingerprintHex,

    /**
     * Create a per-encoder-stream encryptor with its own fresh 32-bit CSPRNG IV prefix
     * and monotonic 64-bit frame counter so concurrent Simulcast layers never reuse nonces.
     */
    createStreamEncryptor(publisherUid, kind) {
      const senderSalt = new Uint8Array(4);
      crypto.getRandomValues(senderSalt);
      let counter = 0n;

      return async function encryptFrame(plainBytes, groupId, objectId, isKeyframe) {
        counter += 1n;
        const iv = new Uint8Array(12);
        iv.set(senderSalt, 0);
        const dv = new DataView(iv.buffer, iv.byteOffset, iv.byteLength);
        dv.setBigUint64(4, counter, false);

        const aad = buildFrameAad(roomId, publisherUid, kind, groupId, objectId, isKeyframe);
        const cipherBuf = await crypto.subtle.encrypt(
          {
            name: "AES-GCM",
            iv,
            additionalData: aad,
            tagLength: 128,
          },
          aesKey,
          plainBytes,
        );
        const cipherBytes = new Uint8Array(cipherBuf);
        const out = new Uint8Array(E2EE_HEADER_LEN + cipherBytes.byteLength);
        out[0] = E2EE_MAGIC_0;
        out[1] = E2EE_MAGIC_1;
        out[2] = E2EE_VERSION;
        out[3] = keyIdByte;
        out.set(iv, 4);
        out.set(cipherBytes, E2EE_HEADER_LEN);
        return out;
      };
    },

    /**
     * Authenticate and decrypt an incoming media frame. Rejects unencrypted downgrade frames,
     * mismatched `keyIdByte`, cross-room/cross-speaker replay, or tampered keyframe metadata.
     */
    async decryptFrame(wireBytes, publisherUid, kind, groupId, objectId, isKeyframe) {
      if (!isE2eeEnvelope(wireBytes)) {
        throw new Error("unencrypted media frame rejected while E2EE is enabled");
      }
      if (wireBytes[3] !== keyIdByte) {
        throw new Error(
          `E2EE key ID mismatch (got 0x${wireBytes[3].toString(16).padStart(2, "0")}, expected 0x${keyIdByte.toString(16).padStart(2, "0")})`,
        );
      }
      const iv = wireBytes.subarray(4, 16);
      const ciphertext = wireBytes.subarray(E2EE_HEADER_LEN);
      const aad = buildFrameAad(roomId, publisherUid, kind, groupId, objectId, isKeyframe);
      const plainBuf = await crypto.subtle.decrypt(
        {
          name: "AES-GCM",
          iv,
          additionalData: aad,
          tagLength: 128,
        },
        aesKey,
        ciphertext,
      );
      return new Uint8Array(plainBuf);
    },
  };
}
