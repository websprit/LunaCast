// Systematic erasure coding over the original encrypted camera IDR.
// P, Q and (v2 only) R weight source shard i by 1, 2^i and 2^(2i)
// in GF(256) modulo 0x11d. At most 43 shards keep all 2^i distinct.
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
function add(out, shard, power) {
  if (!power) {
    for (let i = 0; i < shard.length; i++) out[i] ^= shard[i];
  } else {
    for (let i = 0; i < shard.length; i++) out[i] ^= scale(shard[i], power);
  }
}

function validIndex(index, profile) {
  return index === 0 || index === 1 || (profile !== 0 && index === 2);
}

export function keyParity(payload, index, profile = 0) {
  if (!(payload instanceof Uint8Array) || !validIndex(index, profile)) return null;
  const layout = keyShardLayout(payload.length, profile);
  if (!layout) return null;
  const {count, size} = layout;
  const out = new Uint8Array(size);
  for (let i = 0; i < count; i++) {
    const shard = payload.subarray(i * size, (i + 1) * size);
    add(out, shard, index * i);
  }
  return out;
}

// Reduce the at-most 3 x 3 coefficient matrix once for all byte positions.
// Every square minor is invertible: the full matrix is Vandermonde, and
// squaring distinct nonzero weights also keeps them distinct for P/R.
// This holds for any row order, so no pivot search is needed.
function solve(rows, missing) {
  const matrix = rows.map(row => missing.map(i => exp[row.index * i]));
  for (let col = 0; col < missing.length; col++) {
    const pivot = matrix[col];
    const bytes = rows[col].bytes;
    if (!pivot[col]) return false;
    if (pivot[col] !== 1) {
      const inverse = 255 - log[pivot[col]];
      for (let j = col; j < pivot.length; j++) pivot[j] = scale(pivot[j], inverse);
      for (let k = 0; k < bytes.length; k++) bytes[k] = scale(bytes[k], inverse);
    }
    for (let i = 0; i < rows.length; i++) {
      const row = matrix[i];
      if (i === col || !row[col]) continue;
      const power = log[row[col]];
      for (let j = col; j < row.length; j++) row[j] ^= scale(pivot[j], power);
      add(rows[i].bytes, bytes, power);
    }
  }
  // Any unused equation must reduce to zero, including its padding.
  for (let i = missing.length; i < rows.length; i++) {
    if (rows[i].bytes.some(v => v !== 0)) return false;
  }
  return true;
}

// A null slot represents a missing shard. A partial shard must never be
// treated as a complete one. The caller still authenticates the recovered
// SFrame before using it, even if all algebraic checks pass.
export function recoverKey(length, parts, equations, profile = 0) {
  const layout = keyShardLayout(length, profile);
  if (!layout || !Array.isArray(parts) || parts.length !== layout.count ||
      !(equations instanceof Map) || equations.size > (profile ? 3 : 2)) return null;
  const {count, size} = layout;
  const rows = [];
  for (const [index, row] of equations) {
    if (!validIndex(index, profile) || !(row instanceof Uint8Array) || row.length !== size) return null;
    rows.push({index, bytes: new Uint8Array(row)});
  }
  const output = new Uint8Array(length);
  const missing = [];
  for (let i = 0; i < count; i++) {
    const shard = parts[i];
    if (shard === null) {
      missing.push(i);
      if (missing.length > rows.length) return null;
      continue;
    }
    const start = i * size;
    if (!(shard instanceof Uint8Array) || shard.length !== Math.min(size, length - start)) return null;
    output.set(shard, start);
    for (const row of rows) add(row.bytes, shard, row.index * i);
  }
  if (!solve(rows, missing)) return null;
  for (let i = 0; i < missing.length; i++) {
    const start = missing[i] * size;
    const used = Math.min(size, length - start);
    const shard = rows[i].bytes;
    for (let k = used; k < size; k++) if (shard[k]) return null;
    output.set(shard.subarray(0, used), start);
  }
  return output;
}
