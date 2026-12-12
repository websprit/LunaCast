// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0
//
// Modified from moonbitstack/mooncrypt 0.5.3, src/cipher/aes/ct64.mbt.
// Preserve the fixed Boolean AES circuit and the original round-key layout.
// The batch path loads and stores directly and shares eight bit planes across
// the full counter batch. MoonCrypt still controls authentication, counter
// construction and key expansion.
//
// The bitsliced core is based on BearSSL's aes_ct64.c and aes_ct64_enc.c.
// Copyright (c) 2016 Thomas Pornin <pornin@bolet.org>
//
// Permission is hereby granted, free of charge, to any person obtaining a
// copy of this software and associated documentation files (the "Software"),
// to deal in the Software without restriction, including without limitation
// the rights to use, copy, modify, merge, publish, distribute, sublicense,
// and/or sell copies of the Software, and to permit persons to whom the
// Software is furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included
// in all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL
// THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
// FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
// DEALINGS IN THE SOFTWARE.

///|
priv struct GcmAes {
  aes : @aes.Cipher
}

///|
impl @spec.Block for GcmAes with fn block(self) {
  self.aes.block()
}

///|
impl @spec.Block for GcmAes with fn encrypt(self, input) {
  self.aes.encrypt(input)
}

///|
impl @spec.Block for GcmAes with fn decrypt(self, input) {
  self.aes.decrypt(input)
}

///|
impl @spec.Block for GcmAes with fn decrypt_blocks(self, input) {
  self.aes.decrypt_blocks(input)
}

///|
/// Spread one 32-bit little-endian word into alternating bytes.
fn spread_word(word : UInt32) -> UInt64 {
  let x = word.to_uint64()
  let x = (x | (x << 16)) & 0x0000FFFF0000FFFFUL
  (x | (x << 8)) & 0x00FF00FF00FF00FFUL
}

///|
fn compact_word(x : UInt64) -> UInt32 {
  let x = x & 0x00FF00FF00FF00FFUL
  let x = (x | (x >> 8)) & 0x0000FFFF0000FFFFUL
  (x | (x >> 16)).to_uint()
}

///|
/// GCM calls this only for counter blocks. Both opening and sealing use the
/// forward permutation. Delegate incomplete four-lane groups to MoonCrypt.
impl @spec.Block for GcmAes with fn encrypt_blocks(self, input) {
  let n = input.length()
  guard n > 0 && n % 64 == 0 else { return self.aes.encrypt_blocks(input) }
  let out = FixedArray::make(n, b'\x00')
  let q = FixedArray::make(8, 0UL)
  let mut at = 0
  while at < n {
    // The full-group guard bounds each lane's last word at at+60..at+63.
    for lane in 0..<4 {
      let i = at + lane * 16
      q[lane] = spread_word(input.unsafe_read_uint32_le(i)) |
        (spread_word(input.unsafe_read_uint32_le(i + 8)) << 8)
      q[lane + 4] = spread_word(input.unsafe_read_uint32_le(i + 4)) |
        (spread_word(input.unsafe_read_uint32_le(i + 12)) << 8)
    }
    transpose(q)
    encrypt_planes(self.aes.rounds, self.aes.enc, q)
    transpose(q)
    for lane in 0..<4 {
      let i = at + lane * 16
      let a = q[lane]
      let b = q[lane + 4]
      out.unsafe_write_uint32_le(i, compact_word(a))
      out.unsafe_write_uint32_le(i + 4, compact_word(b))
      out.unsafe_write_uint32_le(i + 8, compact_word(a >> 8))
      out.unsafe_write_uint32_le(i + 12, compact_word(b >> 8))
    }
    at += 64
  }
  out.unsafe_reinterpret_as_bytes()
}

///|
let aes_all_bits : UInt64 = 0xFFFFFFFFFFFFFFFFUL

///|
/// `SWAPN` from `aes_ct64.c`: move the bits selected by `cl` down/up between two
/// words, `ch` being the complement.
fn swap_bits(
  q : FixedArray[UInt64],
  a : Int32,
  b : Int32,
  cl : UInt64,
  ch : UInt64,
  s : Int32,
) -> Unit {
  let x = q[a]
  let y = q[b]
  q[a] = (x & cl) | ((y & cl) << s)
  q[b] = ((x & ch) >> s) | (y & ch)
}

///|
/// `br_aes_ct64_ortho`: the 8x8 bit-matrix transpose that turns four blocks of
/// bytes into eight bit planes.
fn transpose(q : FixedArray[UInt64]) -> Unit {
  swap_bits(q, 0, 1, 0x5555555555555555UL, 0xAAAAAAAAAAAAAAAAUL, 1)
  swap_bits(q, 2, 3, 0x5555555555555555UL, 0xAAAAAAAAAAAAAAAAUL, 1)
  swap_bits(q, 4, 5, 0x5555555555555555UL, 0xAAAAAAAAAAAAAAAAUL, 1)
  swap_bits(q, 6, 7, 0x5555555555555555UL, 0xAAAAAAAAAAAAAAAAUL, 1)
  swap_bits(q, 0, 2, 0x3333333333333333UL, 0xCCCCCCCCCCCCCCCCUL, 2)
  swap_bits(q, 1, 3, 0x3333333333333333UL, 0xCCCCCCCCCCCCCCCCUL, 2)
  swap_bits(q, 4, 6, 0x3333333333333333UL, 0xCCCCCCCCCCCCCCCCUL, 2)
  swap_bits(q, 5, 7, 0x3333333333333333UL, 0xCCCCCCCCCCCCCCCCUL, 2)
  swap_bits(q, 0, 4, 0x0F0F0F0F0F0F0F0FUL, 0xF0F0F0F0F0F0F0F0UL, 4)
  swap_bits(q, 1, 5, 0x0F0F0F0F0F0F0F0FUL, 0xF0F0F0F0F0F0F0F0UL, 4)
  swap_bits(q, 2, 6, 0x0F0F0F0F0F0F0F0FUL, 0xF0F0F0F0F0F0F0F0UL, 4)
  swap_bits(q, 3, 7, 0x0F0F0F0F0F0F0F0FUL, 0xF0F0F0F0F0F0F0F0UL, 4)
}

///|
/// `br_aes_ct64_bitslice_Sbox`: the Boyar-Peralta circuit, transcribed gate for
/// gate. `q[0]` is the low bit plane and `q[7]` the high, which is why the
/// inputs are read in reverse.
fn bitslice_sbox(q : FixedArray[UInt64]) -> Unit {
  let x0 = q[7]
  let x1 = q[6]
  let x2 = q[5]
  let x3 = q[4]
  let x4 = q[3]
  let x5 = q[2]
  let x6 = q[1]
  let x7 = q[0]
  // Top linear transformation.
  let y14 = x3 ^ x5
  let y13 = x0 ^ x6
  let y9 = x0 ^ x3
  let y8 = x0 ^ x5
  let t0 = x1 ^ x2
  let y1 = t0 ^ x7
  let y4 = y1 ^ x3
  let y12 = y13 ^ y14
  let y2 = y1 ^ x0
  let y5 = y1 ^ x6
  let y3 = y5 ^ y8
  let t1 = x4 ^ y12
  let y15 = t1 ^ x5
  let y20 = t1 ^ x1
  let y6 = y15 ^ x7
  let y10 = y15 ^ t0
  let y11 = y20 ^ y9
  let y7 = x7 ^ y11
  let y17 = y10 ^ y11
  let y19 = y10 ^ y8
  let y16 = t0 ^ y11
  let y21 = y13 ^ y16
  let y18 = x0 ^ y16
  // Non-linear section.
  let t2 = y12 & y15
  let t3 = y3 & y6
  let t4 = t3 ^ t2
  let t5 = y4 & x7
  let t6 = t5 ^ t2
  let t7 = y13 & y16
  let t8 = y5 & y1
  let t9 = t8 ^ t7
  let t10 = y2 & y7
  let t11 = t10 ^ t7
  let t12 = y9 & y11
  let t13 = y14 & y17
  let t14 = t13 ^ t12
  let t15 = y8 & y10
  let t16 = t15 ^ t12
  let t17 = t4 ^ t14
  let t18 = t6 ^ t16
  let t19 = t9 ^ t14
  let t20 = t11 ^ t16
  let t21 = t17 ^ y20
  let t22 = t18 ^ y19
  let t23 = t19 ^ y21
  let t24 = t20 ^ y18
  let t25 = t21 ^ t22
  let t26 = t21 & t23
  let t27 = t24 ^ t26
  let t28 = t25 & t27
  let t29 = t28 ^ t22
  let t30 = t23 ^ t24
  let t31 = t22 ^ t26
  let t32 = t31 & t30
  let t33 = t32 ^ t24
  let t34 = t23 ^ t33
  let t35 = t27 ^ t33
  let t36 = t24 & t35
  let t37 = t36 ^ t34
  let t38 = t27 ^ t36
  let t39 = t29 & t38
  let t40 = t25 ^ t39
  let t41 = t40 ^ t37
  let t42 = t29 ^ t33
  let t43 = t29 ^ t40
  let t44 = t33 ^ t37
  let t45 = t42 ^ t41
  let z0 = t44 & y15
  let z1 = t37 & y6
  let z2 = t33 & x7
  let z3 = t43 & y16
  let z4 = t40 & y1
  let z5 = t29 & y7
  let z6 = t42 & y11
  let z7 = t45 & y17
  let z8 = t41 & y10
  let z9 = t44 & y12
  let z10 = t37 & y3
  let z11 = t33 & y4
  let z12 = t43 & y13
  let z13 = t40 & y5
  let z14 = t29 & y2
  let z15 = t42 & y9
  let z16 = t45 & y14
  let z17 = t41 & y8
  // Bottom linear transformation.
  let t46 = z15 ^ z16
  let t47 = z10 ^ z11
  let t48 = z5 ^ z13
  let t49 = z9 ^ z10
  let t50 = z2 ^ z12
  let t51 = z2 ^ z5
  let t52 = z7 ^ z8
  let t53 = z0 ^ z3
  let t54 = z6 ^ z7
  let t55 = z16 ^ z17
  let t56 = z12 ^ t48
  let t57 = t50 ^ t53
  let t58 = z4 ^ t46
  let t59 = z3 ^ t54
  let t60 = t46 ^ t57
  let t61 = z14 ^ t57
  let t62 = t52 ^ t58
  let t63 = t49 ^ t58
  let t64 = z4 ^ t59
  let t65 = t61 ^ t62
  let t66 = z1 ^ t63
  let s0 = t59 ^ t63
  let s6 = t56 ^ (t62 ^ aes_all_bits)
  let s7 = t48 ^ (t60 ^ aes_all_bits)
  let t67 = t64 ^ t65
  let s3 = t53 ^ t66
  let s4 = t51 ^ t66
  let s5 = t47 ^ t65
  let s1 = t64 ^ (s3 ^ aes_all_bits)
  let s2 = t55 ^ (t67 ^ aes_all_bits)
  q[7] = s0
  q[6] = s1
  q[5] = s2
  q[4] = s3
  q[3] = s4
  q[2] = s5
  q[1] = s6
  q[0] = s7
}

///|
/// `add_round_key` from `aes_ct64_enc.c`.
fn add_round_key(
  q : FixedArray[UInt64],
  skey : FixedArray[UInt64],
  at : Int32,
) -> Unit {
  for i in 0..<8 {
    q[i] = q[i] ^ skey[at + i]
  }
}

///|
/// `shift_rows` from `aes_ct64_enc.c`: the row rotation is a mask-and-shift on
/// each bit plane.
fn shift_rows(q : FixedArray[UInt64]) -> Unit {
  for i in 0..<8 {
    let x = q[i]
    q[i] = (x & 0x000000000000FFFFUL) |
      ((x & 0x00000000FFF00000UL) >> 4) |
      ((x & 0x00000000000F0000UL) << 12) |
      ((x & 0x0000FF0000000000UL) >> 8) |
      ((x & 0x000000FF00000000UL) << 8) |
      ((x & 0xF000000000000000UL) >> 12) |
      ((x & 0x0FFF000000000000UL) << 4)
  }
}

///|
/// The 32-bit halves swapped.
fn rotr32(x : UInt64) -> UInt64 {
  (x << 32) | (x >> 32)
}

///|
/// `mix_columns` from `aes_ct64_enc.c`.
fn mix_columns(q : FixedArray[UInt64]) -> Unit {
  let q0 = q[0]
  let q1 = q[1]
  let q2 = q[2]
  let q3 = q[3]
  let q4 = q[4]
  let q5 = q[5]
  let q6 = q[6]
  let q7 = q[7]
  let r0 = (q0 >> 16) | (q0 << 48)
  let r1 = (q1 >> 16) | (q1 << 48)
  let r2 = (q2 >> 16) | (q2 << 48)
  let r3 = (q3 >> 16) | (q3 << 48)
  let r4 = (q4 >> 16) | (q4 << 48)
  let r5 = (q5 >> 16) | (q5 << 48)
  let r6 = (q6 >> 16) | (q6 << 48)
  let r7 = (q7 >> 16) | (q7 << 48)
  q[0] = q7 ^ r7 ^ r0 ^ rotr32(q0 ^ r0)
  q[1] = q0 ^ r0 ^ q7 ^ r7 ^ r1 ^ rotr32(q1 ^ r1)
  q[2] = q1 ^ r1 ^ r2 ^ rotr32(q2 ^ r2)
  q[3] = q2 ^ r2 ^ q7 ^ r7 ^ r3 ^ rotr32(q3 ^ r3)
  q[4] = q3 ^ r3 ^ q7 ^ r7 ^ r4 ^ rotr32(q4 ^ r4)
  q[5] = q4 ^ r4 ^ r5 ^ rotr32(q5 ^ r5)
  q[6] = q5 ^ r5 ^ r6 ^ rotr32(q6 ^ r6)
  q[7] = q6 ^ r6 ^ r7 ^ rotr32(q7 ^ r7)
}

///|
/// `br_aes_ct64_bitslice_encrypt` from `aes_ct64_enc.c`.
fn encrypt_planes(
  rounds : Int32,
  skey : FixedArray[UInt64],
  q : FixedArray[UInt64],
) -> Unit {
  let r = rounds
  add_round_key(q, skey, 0)
  for u in 1..<r {
    bitslice_sbox(q)
    shift_rows(q)
    mix_columns(q)
    add_round_key(q, skey, u * 8)
  }
  bitslice_sbox(q)
  shift_rows(q)
  add_round_key(q, skey, r * 8)
}
