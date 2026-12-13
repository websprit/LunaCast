import assert from "node:assert/strict";
import test from "node:test";
import {keyShardLayout} from "../web/camera_send.js";
import {keyParity, recoverKey} from "../web/key_shards.js";
import {createRoomE2eeContextFromRawSecret} from "../web/e2ee_crypto.js";

function split(payload) {
  const {count, size} = keyShardLayout(payload.length);
  const parts = Array.from({length: count}, (_, i) => payload.subarray(i * size, (i + 1) * size));
  const p = keyParity(payload, 0);
  const q = keyParity(payload, 1);
  return {parts, p, q, equations: new Map([[1, q], [0, p]])};
}

function lose(parts, ...indices) {
  return parts.map((part, i) => indices.includes(i) ? null : part);
}

test("P and Q use XOR and powers of two modulo 0x11d with zero-filled tails", () => {
  const payload = new Uint8Array(1441);
  const {size} = keyShardLayout(payload.length);
  payload[0] = 0x33;
  payload[size] = 0x80;
  payload[2 * size] = 0x40;
  payload[2 * size + 1] = 1;
  payload[2 * size - 1] = 3;
  const {p, q} = split(payload);
  assert.equal(p[0], 0x33 ^ 0x80 ^ 0x40);
  assert.equal(q[0], 0x33 ^ 0x1d ^ 0x1d);
  assert.equal(q[1], 4);
  assert.equal(p.at(-1), 3);
  assert.equal(q.at(-1), 6);
});

test("each single erasure works with P or Q, every pair works with both", () => {
  // A stable sequence exercises arbitrary byte patterns and varying tail lengths.
  let seed = 20261213;
  const random = () => {
    seed ^= seed << 13;
    seed ^= seed >>> 17;
    seed ^= seed << 5;
    return seed >>> 0;
  };
  const sizes = [1, 720, 721, 1440, 1441, 3779, 4097, 16_384];
  for (let i = 0; i < 15; i++) sizes.push(1 + random() % 16_384);
  for (const length of sizes) {
    const source = Uint8Array.from({length: length + 19}, random);
    const payload = source.subarray(19);
    const expected = payload.slice();
    const {parts, p, q, equations} = split(payload);
    assert.deepEqual(recoverKey(length, parts, new Map()), expected);
    for (let i = 0; i < parts.length; i++) {
      const one = lose(parts, i);
      assert.deepEqual(recoverKey(length, one, new Map([[0, p]])), expected);
      assert.deepEqual(recoverKey(length, one, new Map([[1, q]])), expected);
      assert.deepEqual(recoverKey(length, one, equations), expected);
      for (let j = i + 1; j < parts.length; j++) {
        assert.deepEqual(recoverKey(length, lose(parts, i, j), equations), expected);
      }
    }
    assert.deepEqual(payload, expected);
    assert.deepEqual(p, keyParity(expected, 0));
    assert.deepEqual(q, keyParity(expected, 1));
  }
});

test("partial, oversized, sparse and ambiguous input cannot satisfy an equation", () => {
  const source = new Uint8Array(3800).fill(1);
  const {parts, p, q, equations} = split(source);
  for (const index of [-1, 2, "1", null]) assert.equal(keyParity(source, index), null);
  for (const input of [new Uint8Array(0), new Uint8Array(16_385), [], null]) {
    assert.equal(keyParity(input, 0), null);
  }
  for (const n of [0, 1.5, 16_385, 3799, 3801]) assert.equal(recoverKey(n, parts, equations), null);
  for (const invalid of [null, parts.slice(1), [...parts, null], new Array(parts.length),
    [parts[0].subarray(1), ...parts.slice(1)], [...parts.slice(0, -1), parts[0]],
    [new Uint16Array(p.length), ...parts.slice(1)], lose(parts, 1, 2, 3)]) {
    assert.equal(recoverKey(source.length, invalid, equations), null);
  }
  for (const invalid of [null, [], new Map([[2, p], [1, q]]), new Map([[0, p.slice(1)]]),
    new Map([[0, null]]), new Map([[1, new Uint16Array(q.length)]])]) {
    assert.equal(recoverKey(source.length, parts, invalid), null);
  }
  assert.equal(recoverKey(source.length, lose(parts, 0), new Map()), null);
  assert.equal(recoverKey(source.length, lose(parts, 1, 2), new Map([[1, q]])), null);
});

test("reject inconsistent extra equations and nonzero decoded tail padding", () => {
  const source = new Uint8Array(3800).fill(0xa1);
  const {parts, p, q, equations} = split(source);
  const tail = parts.length - 1;
  assert.ok(parts[tail].length < p.length);
  p[0] ^= 1;
  assert.equal(recoverKey(source.length, parts, equations), null);
  assert.equal(recoverKey(source.length, lose(parts, 1), equations), null);
  p[0] ^= 1;
  p[p.length - 1] ^= 1;
  assert.equal(recoverKey(source.length, lose(parts, tail), new Map([[0, p]])), null);
  assert.equal(recoverKey(source.length, lose(parts, 1, tail), equations), null);
  q[q.length - 1] ^= 1;
  assert.equal(recoverKey(source.length, lose(parts, tail), new Map([[1, q]])), null);
});

test("SFrame rejects a corrupted two-erasure reconstruction, accepts the genuine IDR only once", async () => {
  const secret = crypto.getRandomValues(new Uint8Array(32));
  const tx = await createRoomE2eeContextFromRawSecret("netem", secret);
  const rx = await createRoomE2eeContextFromRawSecret("netem", secret);
  const plain = crypto.getRandomValues(new Uint8Array(3800));
  const cipher = await tx.createStreamEncryptor("sender1", "video")(plain, 5n, 0n, true);
  const decrypt = candidate => rx.decryptFrameWithMeta(candidate, "sender1", "video", 5n, 0n, true);
  const {parts, p, equations} = split(cipher);
  const lost = lose(parts, parts.length - 2, parts.length - 1);
  p[3] ^= 1;
  const corrupt = recoverKey(cipher.length, lost, equations);
  assert.ok(corrupt instanceof Uint8Array);
  await assert.rejects(decrypt(corrupt));
  p[3] ^= 1;
  const recovered = recoverKey(cipher.length, lost, equations);
  assert.deepEqual((await decrypt(recovered)).plaintext, plain);
  await assert.rejects(decrypt(cipher), /replay/i);
});
