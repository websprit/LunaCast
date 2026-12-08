///|
/// RFC 9605 (Secure Frame / SFrame) & RFC 10079 Cipher Suite Registry + Compact Header Codec.
///
/// Wire format (RFC 9605 §4.3):
/// ```text
///   0 1 2 3 4 5 6 7
///  +-+-+-+-+-+-+-+-+------------+------------+
///  |X|  K  |Y|  C  |   KID...   |   CTR...   |
///  +-+-+-+-+-+-+-+-+------------+------------+
/// ```
/// - `X == 0`: `K` carries `KID` (`0..7`), zero extra KID bytes.
/// - `X == 1`: `K` carries `KLEN - 1` (`1..8` big-endian KID bytes).
/// - `Y == 0`: `C` carries `CTR` (`0..7`), zero extra CTR bytes.
/// - `Y == 1`: `C` carries `CLEN - 1` (`1..8` big-endian CTR bytes).

///|
#derive(Eq, Debug)
pub(all) suberror SFrameError {
  TruncatedHeader(String)
  NonCanonicalHeader(String)
  UnsupportedCipherSuite(UInt16)
  InvalidKeyUsage(String)
  MissingKey(UInt64)
  CounterExhausted
  ReplayDetected(UInt64)
  AuthenticationFailed
}

///|
/// Official IANA SFrame Cipher Suites defined by RFC 9605 §4.5 / §8.1 (`0x0001..0x0005`)
/// and RFC 10079 (`0x0006..0x0008`).
#derive(Eq, Debug)
pub(all) enum CipherSuite {
  Aes128CtrHmacSha256_80
  Aes128CtrHmacSha256_64
  Aes128CtrHmacSha256_32
  Aes128GcmSha256_128
  Aes256GcmSha512_128
  Aes256CtrHmacSha512_80
  Aes256CtrHmacSha512_64
  Aes256CtrHmacSha512_32
}

///|
pub fn CipherSuite::to_id(self : CipherSuite) -> UInt16 {
  match self {
    Aes128CtrHmacSha256_80 => 0x0001
    Aes128CtrHmacSha256_64 => 0x0002
    Aes128CtrHmacSha256_32 => 0x0003
    Aes128GcmSha256_128 => 0x0004
    Aes256GcmSha512_128 => 0x0005
    Aes256CtrHmacSha512_80 => 0x0006
    Aes256CtrHmacSha512_64 => 0x0007
    Aes256CtrHmacSha512_32 => 0x0008
  }
}

///|
pub fn CipherSuite::from_id(id : UInt16) -> CipherSuite raise SFrameError {
  match id {
    0x0001 => Aes128CtrHmacSha256_80
    0x0002 => Aes128CtrHmacSha256_64
    0x0003 => Aes128CtrHmacSha256_32
    0x0004 => Aes128GcmSha256_128
    0x0005 => Aes256GcmSha512_128
    0x0006 => Aes256CtrHmacSha512_80
    0x0007 => Aes256CtrHmacSha512_64
    0x0008 => Aes256CtrHmacSha512_32
    _ => raise UnsupportedCipherSuite(id)
  }
}

///|
pub fn CipherSuite::iana_name(self : CipherSuite) -> String {
  match self {
    Aes128CtrHmacSha256_80 => "AES_128_CTR_HMAC_SHA256_80"
    Aes128CtrHmacSha256_64 => "AES_128_CTR_HMAC_SHA256_64"
    Aes128CtrHmacSha256_32 => "AES_128_CTR_HMAC_SHA256_32"
    Aes128GcmSha256_128 => "AES_128_GCM_SHA256_128"
    Aes256GcmSha512_128 => "AES_256_GCM_SHA512_128"
    Aes256CtrHmacSha512_80 => "AES_256_CTR_HMAC_SHA512_80"
    Aes256CtrHmacSha512_64 => "AES_256_CTR_HMAC_SHA512_64"
    Aes256CtrHmacSha512_32 => "AES_256_CTR_HMAC_SHA512_32"
  }
}

///|
/// Hash digest length `Nh` in bytes (RFC 9605 Table 1 / RFC 10079).
pub fn CipherSuite::nh(self : CipherSuite) -> Int32 {
  match self {
    Aes128CtrHmacSha256_80
    | Aes128CtrHmacSha256_64
    | Aes128CtrHmacSha256_32
    | Aes128GcmSha256_128 => 32
    Aes256GcmSha512_128
    | Aes256CtrHmacSha512_80
    | Aes256CtrHmacSha512_64
    | Aes256CtrHmacSha512_32 => 64
  }
}

///|
/// Underlying AES-CTR encryption subkey length `Nka` in bytes (`0` for native AES-GCM suites).
pub fn CipherSuite::nka(self : CipherSuite) -> Int32 {
  match self {
    Aes128CtrHmacSha256_80 | Aes128CtrHmacSha256_64 | Aes128CtrHmacSha256_32 =>
      16
    Aes256CtrHmacSha512_80 | Aes256CtrHmacSha512_64 | Aes256CtrHmacSha512_32 =>
      32
    Aes128GcmSha256_128 | Aes256GcmSha512_128 => 0
  }
}

///|
/// AEAD key length `Nk` in bytes (`Nka + Nh` for CTR-HMAC suites).
pub fn CipherSuite::nk(self : CipherSuite) -> Int32 {
  match self {
    Aes128CtrHmacSha256_80 | Aes128CtrHmacSha256_64 | Aes128CtrHmacSha256_32 =>
      48
    Aes128GcmSha256_128 => 16
    Aes256GcmSha512_128 => 32
    Aes256CtrHmacSha512_80 | Aes256CtrHmacSha512_64 | Aes256CtrHmacSha512_32 =>
      96
  }
}

///|
/// AEAD nonce length `Nn` in bytes (`12` for all RFC 9605 / RFC 10079 suites).
pub fn CipherSuite::nn(self : CipherSuite) -> Int32 {
  ignore(self)
  12
}

///|
/// Authentication tag overhead `Nt` in bytes.
pub fn CipherSuite::nt(self : CipherSuite) -> Int32 {
  match self {
    Aes128CtrHmacSha256_80 | Aes256CtrHmacSha512_80 => 10
    Aes128CtrHmacSha256_64 | Aes256CtrHmacSha512_64 => 8
    Aes128CtrHmacSha256_32 | Aes256CtrHmacSha512_32 => 4
    Aes128GcmSha256_128 | Aes256GcmSha512_128 => 16
  }
}

///|
#derive(Eq, Debug)
pub(all) struct SFrameHeader {
  kid : UInt64
  ctr : UInt64
  raw : Bytes
  is_canonical : Bool
}

///|
fn min_be_bytes_len(v : UInt64) -> Int32 {
  if v <= 0xFFUL {
    1
  } else if v <= 0xFFFFUL {
    2
  } else if v <= 0xFF_FFFFUL {
    3
  } else if v <= 0xFFFF_FFFFUL {
    4
  } else if v <= 0xFF_FFFF_FFFFUL {
    5
  } else if v <= 0xFFFF_FFFF_FFFFUL {
    6
  } else if v <= 0xFF_FFFF_FFFF_FFFFUL {
    7
  } else {
    8
  }
}

///|
fn write_be_uint(buf : Buffer, v : UInt64, nbytes : Int32) -> Unit {
  for i = nbytes - 1; i >= 0; i = i - 1 {
    let shift = i * 8
    buf.write_byte(((v >> shift) & 0xFFUL).to_byte())
  }
}

///|
fn read_be_uint(view : BytesView, offset : Int32, nbytes : Int32) -> UInt64 {
  let mut acc = 0UL
  for i = 0; i < nbytes; i = i + 1 {
    acc = (acc << 8) | view[offset + i].to_uint64()
  }
  acc
}

///|
/// Encode `(kid, ctr)` into a canonical minimal-length RFC 9605 §4.3 SFrame header (`1..17` bytes).
pub fn encode_header(kid~ : UInt64, ctr~ : UInt64) -> Bytes {
  let (x_bit, k_field, k_len) : (Int32, Int32, Int32) = if kid < 8UL {
    (0, kid.to_int(), 0)
  } else {
    let kl = min_be_bytes_len(kid)
    (1, kl - 1, kl)
  }
  let (y_bit, c_field, c_len) : (Int32, Int32, Int32) = if ctr < 8UL {
    (0, ctr.to_int(), 0)
  } else {
    let cl = min_be_bytes_len(ctr)
    (1, cl - 1, cl)
  }
  let cfg = (x_bit << 7) | (k_field << 4) | (y_bit << 3) | c_field
  let buf = Buffer(capacity=1 + k_len + c_len)
  buf.write_byte(cfg.to_byte())
  if k_len > 0 {
    write_be_uint(buf, kid, k_len)
  }
  if c_len > 0 {
    write_be_uint(buf, ctr, c_len)
  }
  buf.to_bytes()
}

///|
/// Decode an RFC 9605 §4.3 SFrame header from `input`, returning `(header, consumed_bytes)`.
/// Preserves the exact wire bytes in `header.raw` for AEAD AAD computation (`header || metadata`).
/// When `strict_canonical` is `true` (the default per RFC 9605 §4.3 MUST), non-minimal KID/CTR
/// encodings raise `NonCanonicalHeader`.
pub fn decode_header(
  input : BytesView,
  strict_canonical~ : Bool = true,
) -> (SFrameHeader, Int32) raise SFrameError {
  if input.length() < 1 {
    raise TruncatedHeader("empty SFrame packet")
  }
  let cfg = input[0].to_int()
  let x_flag = (cfg >> 7) & 1
  let k_bits = (cfg >> 4) & 0x07
  let y_flag = (cfg >> 3) & 1
  let c_bits = cfg & 0x07
  let k_len = if x_flag == 1 { k_bits + 1 } else { 0 }
  let c_len = if y_flag == 1 { c_bits + 1 } else { 0 }
  let total = 1 + k_len + c_len
  if input.length() < total {
    raise TruncatedHeader(
      "need \{total} bytes for SFrame header, got \{input.length()}",
    )
  }
  let mut canonical = true
  let kid = if x_flag == 0 {
    k_bits.to_uint64()
  } else {
    let v = read_be_uint(input, 1, k_len)
    if v < 8UL || (k_len > 1 && input[1] == b'\x00') {
      canonical = false
    }
    v
  }
  let ctr = if y_flag == 0 {
    c_bits.to_uint64()
  } else {
    let off = 1 + k_len
    let v = read_be_uint(input, off, c_len)
    if v < 8UL || (c_len > 1 && input[off] == b'\x00') {
      canonical = false
    }
    v
  }
  if strict_canonical && !canonical {
    raise NonCanonicalHeader("non-minimal KID or CTR encoding in SFrame header")
  }
  (
    { kid, ctr, raw: input[0:total].to_owned(), is_canonical: canonical, },
    total,
  )
}
