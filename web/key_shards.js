// Systematic erasure coding over the original encrypted camera IDR.
// P is XOR. Q weights source shard i by 2^i in GF(256) modulo 0x11d.
// There are at most 23 source shards, so all weights are distinct.
import {keyShardLayout} from "./camera_send.js";

const exp = new Uint8Array(510);
const log = new Uint8Array(256);
for (let i = 0, x = 1; i < 255; i++) {
  exp[i] = exp[i + 255] = x;
  log[x] = i;
  x <<= 1;
  if (x & 256) x ^= 0x11d;
}

// Multiply by 2^power. The zero element has no logarithm.
const scale = (x, power) => x === 0 ? 0 : exp[log[x] + power];

// The shorter final shard contributes zeros beyond its actual length.
function add(shard, index, p, q) {
  if (p) for (let i = 0; i < shard.length; i++) p[i] ^= shard[i];
  if (q) for (let i = 0; i < shard.length; i++) q[i] ^= scale(shard[i], index);
}

export function keyParity(payload, index) {
  if (!(payload instanceof Uint8Array) || (index !== 0 && index !== 1)) return null;
  const layout = keyShardLayout(payload.length);
  if (!layout) return null;
  const {count, size} = layout;
  const out = new Uint8Array(size);
  for (let i = 0; i < count; i++) {
    const shard = payload.subarray(i * size, (i + 1) * size);
    add(shard, i, index === 0 ? out : null, index === 1 ? out : null);
  }
  return out;
}

// A null slot represents a missing shard. A partial shard must never be
// treated as a complete one. The caller still authenticates the recovered
// SFrame before using it, even if all algebraic checks pass.
export function recoverKey(length, parts, equations) {
  const layout = keyShardLayout(length);
  if (!layout || !Array.isArray(parts) || parts.length !== layout.count ||
      !(equations instanceof Map) || equations.size > 2) return null;
  const {count, size} = layout;
  let p = null, q = null;
  for (const [index, row] of equations) {
    if (!(row instanceof Uint8Array) || row.length !== size) return null;
    if (index === 0) p = new Uint8Array(row);
    else if (index === 1) q = new Uint8Array(row);
    else return null;
  }
  const output = new Uint8Array(length);
  const missing = [];
  for (let i = 0; i < count; i++) {
    const shard = parts[i];
    if (shard === null) {
      missing.push(i);
      if (missing.length > equations.size) return null;
      continue;
    }
    const start = i * size;
    if (!(shard instanceof Uint8Array) || shard.length !== Math.min(size, length - start)) return null;
    output.set(shard, start);
    add(shard, i, p, q);
  }
  if (!missing.length) {
    if (p?.some(v => v !== 0) || q?.some(v => v !== 0)) return null;
    return output;
  }
  const [a, b] = missing;
  if (b === undefined) {
    for (let i = 0; i < size; i++) {
      const x = p ? p[i] : scale(q[i], 255 - a);
      if (p && q && scale(x, a) !== q[i]) return null;
      const at = a * size + i;
      if (at < length) output[at] = x;
      else if (x) return null;
    }
  } else {
    // Eliminate x from P = x + y and Q = 2^a x + 2^b y.
    const inverse = 255 - log[exp[a] ^ exp[b]];
    for (let i = 0; i < size; i++) {
      const y = scale(q[i] ^ scale(p[i], a), inverse);
      output[a * size + i] = p[i] ^ y;
      const at = b * size + i;
      if (at < length) output[at] = y;
      else if (y) return null;
    }
  }
  return output;
}
