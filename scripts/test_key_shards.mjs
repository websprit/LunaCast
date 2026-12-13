import assert from "node:assert/strict";
import test from "node:test";
import {keyShardLayout} from "../web/camera_send.js";
import {keyParity, recoverKey} from "../web/key_shards.js";
import {createRoomE2eeContextFromRawSecret} from "../web/e2ee_crypto.js";

function split(payload, profile = 0) {
  const {count, size} = keyShardLayout(payload.length, profile);
  const parts = Array.from({length: count}, (_, i) => payload.subarray(i * size, (i + 1) * size));
  const p = keyParity(payload, 0, profile);
  const q = keyParity(payload, 1, profile);
  const equations = new Map([[1, q], [0, p]]);
  if (profile) equations.set(2, keyParity(payload, 2, profile));
  return {parts, p, q, equations};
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

test("v2 adds R with weights 1, 4, 16 without changing the v1 P and Q bytes", () => {
  const payload = new Uint8Array(1441);
  payload[0] = 0x33;
  payload[481] = 0x80;
  payload[962] = 0x40;
  payload[963] = 1;
  payload[961] = 3;
  const {p, q, equations} = split(payload, 1);
  assert.deepEqual(p, keyParity(payload, 0));
  assert.deepEqual(q, keyParity(payload, 1));
  assert.equal(keyParity(payload, 2), null);
  const r = equations.get(2);
  assert.ok(r instanceof Uint8Array);
  assert.equal(r[0], 0x33 ^ 0x3a ^ 0x74);
  assert.equal(r[1], 16);
  assert.equal(r.at(-1), 12);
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

test("each v2 profile recovers any three erasures and can use any subset of repair rows", () => {
  for (const profile of [1, 2, 3]) {
    const payload = Uint8Array.from({length: 3803}, (_, i) => i * 37 + (i >> 8));
    const {parts, equations} = split(payload, profile);
    assert.equal(parts.length, [6, 8, 10][profile - 1]);
    const rows = [...equations].reverse();
    const singles = rows.map(row => new Map([row]));
    const pairs = rows.map(skip => new Map(rows.filter(row => row !== skip)));
    const all = new Map(rows);
    const check = (lost, eq) => {
      assert.deepEqual(recoverKey(payload.length, lose(parts, ...lost), eq, profile), payload);
    };
    for (let i = 0; i < parts.length; i++) {
      for (const row of singles) check([i], row);
      for (let j = i + 1; j < parts.length; j++) {
        for (const pair of pairs) check([i, j], pair);
        for (let k = j + 1; k < parts.length; k++) check([i, j, k], all);
      }
    }
    const max = Uint8Array.from({length: 16_384}, (_, i) => i ^ (i >> 8));
    const wide = split(max, profile);
    const end = wide.parts.length - 1;
    assert.deepEqual(recoverKey(max.length, lose(wide.parts, 0, end - 1, end),
      wide.equations, profile), max);
  }
});

test("v2 rejects invalid profiles, extra equations, inconsistent residuals and padded bytes", () => {
  const source = new Uint8Array(3803).fill(0x1b);
  const {parts, equations} = split(source, 1);
  const tail = parts.length - 1;
  const r = equations.get(2);
  const decode = (...lost) => recoverKey(source.length, lose(parts, ...lost), equations, 1);
  for (const profile of [-1, 1.5, 4, null, "1", true]) {
    assert.equal(keyParity(source, 0, profile), null);
    assert.equal(recoverKey(source.length, parts, new Map(), profile), null);
  }
  for (const index of [-1, "2", 2.5, 3]) {
    assert.equal(keyParity(source, index, 1), null);
    assert.equal(recoverKey(source.length, parts, new Map([[index, r]]), 1), null);
  }
  assert.equal(recoverKey(source.length, parts, equations), null);
  assert.equal(recoverKey(source.length, parts, equations, 2), null);
  assert.equal(recoverKey(source.length, parts, new Map([[2, r.slice(1)]]), 1), null);
  assert.equal(decode(0, 1, 2, 3), null);
  assert.deepEqual(decode(0, tail), source);
  r[0] ^= 1;
  assert.equal(decode(), null);
  assert.equal(decode(0), null);
  assert.equal(decode(0, tail), null);
  r[0] ^= 1;
  assert.ok(parts[tail].length < r.length);
  r[r.length - 1] ^= 1;
  assert.equal(decode(0, 2, tail), null);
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

for (const profile of [0, 3]) {
  test(`SFrame rejects corruption and replay after profile ${profile} recovery`, async () => {
    const secret = crypto.getRandomValues(new Uint8Array(32));
    const tx = await createRoomE2eeContextFromRawSecret("netem", secret);
    const rx = await createRoomE2eeContextFromRawSecret("netem", secret);
    const plain = crypto.getRandomValues(new Uint8Array(3800));
    const cipher = await tx.createStreamEncryptor("sender1", "video")(plain, 5n, 0n, true);
    const decrypt = candidate => rx.decryptFrameWithMeta(candidate, "sender1", "video", 5n, 0n, true);
    const {parts, p, equations} = split(cipher, profile);
    const lost = parts.map((part, i) => i < parts.length - equations.size ? part : null);
    p[3] ^= 1;
    const corrupt = recoverKey(cipher.length, lost, equations, profile);
    assert.ok(corrupt instanceof Uint8Array);
    await assert.rejects(decrypt(corrupt));
    p[3] ^= 1;
    const recovered = recoverKey(cipher.length, lost, equations, profile);
    assert.deepEqual((await decrypt(recovered)).plaintext, plain);
    await assert.rejects(decrypt(cipher), /replay/i);
  });
}
