///|
/// Room-Scoped Passphrase Key Management for RFC 9605 SFrame (`sframe/room_keyring.mbt`).
///
/// Bit-for-bit isomorphic with `createRoomE2eeContext` in `web/e2ee_crypto.js`:
/// 1. `room_epoch_secret = PBKDF2-HMAC-SHA256(utf8(passphrase), utf8("lunacast-sframe-v1:" + room_id), 100_000, 32)`
/// 2. `room_prk = HKDF-Extract("", room_epoch_secret)` (using the cipher suite's hash)
/// 3. `fingerprint = hex(HKDF-Expand(room_prk, "LunaCast SFrame 1.0 Fingerprint", 4))`
///    (cryptographically isolated from all media keys so public UI display leaks zero key bits)
/// 4. Per-sender, per-media-kind, per-stream `base_key` with length-prefixed domain separation:
///    `HKDF-Expand(room_prk, "LunaCast SFrame 1.0 BaseKey " || lp32(room_id) || lp32(publisher_uid) || lp32(media_kind) || u64_be(kid), suite.nk())`
/// 5. Standard RFC 9605 §4.4.2 `derive_key_salt(suite, kid, base_key)` + §4.4.3/§4.4.4 AEAD with
///    length-prefixed binary `metadata` AAD binding `(room_id, publisher_uid, media_kind, group_id, object_id, is_keyframe)`.
/// 6. Per-publisher isolated verified receiver buckets (`<= 8` verified KIDs per `publisher_uid`,
///    `<= 64` publisher buckets), admitting entries ONLY after AEAD authentication succeeds so neither
///    unauthenticated random-KID floods nor an insider rotating KIDs can evict honest peers' anti-replay windows.

///|
let pbkdf2_iterations : Int32 = 100_000

///|
let max_verified_kids_per_publisher : Int32 = 8

///|
let max_verified_publisher_buckets : Int32 = 64

///|
let room_salt_prefix : Bytes = b"lunacast-sframe-v1:"

///|
let room_fp_info : Bytes = b"LunaCast SFrame 1.0 Fingerprint"

///|
let room_base_key_prefix : Bytes = b"LunaCast SFrame 1.0 BaseKey "

///|
let frame_meta_magic : Bytes = b"lc-sframe-v1\x00"

///|
fn str_to_utf8(s : String) -> Bytes {
  let buf = Buffer(capacity=s.length())
  for ch in s {
    let cp = ch.to_int()
    if cp >= 0xD800 && cp <= 0xDFFF {
      // Match W3C `TextEncoder` UTF-8 replacement (`U+FFFD`) for lone surrogates.
      buf.write_byte(b'\xEF')
      buf.write_byte(b'\xBF')
      buf.write_byte(b'\xBD')
    } else if cp < 0x80 {
      buf.write_byte(cp.to_byte())
    } else if cp < 0x800 {
      buf.write_byte((0xC0 | (cp >> 6)).to_byte())
      buf.write_byte((0x80 | (cp & 0x3F)).to_byte())
    } else if cp < 0x10000 {
      buf.write_byte((0xE0 | (cp >> 12)).to_byte())
      buf.write_byte((0x80 | ((cp >> 6) & 0x3F)).to_byte())
      buf.write_byte((0x80 | (cp & 0x3F)).to_byte())
    } else {
      buf.write_byte((0xF0 | (cp >> 18)).to_byte())
      buf.write_byte((0x80 | ((cp >> 12) & 0x3F)).to_byte())
      buf.write_byte((0x80 | ((cp >> 6) & 0x3F)).to_byte())
      buf.write_byte((0x80 | (cp & 0x3F)).to_byte())
    }
  }
  buf.to_bytes()
}

///|
fn append_lp32_bytes(buf : Buffer, b : BytesView) -> Unit {
  let n = b.length()
  buf.write_byte(((n >> 24) & 0xFF).to_byte())
  buf.write_byte(((n >> 16) & 0xFF).to_byte())
  buf.write_byte(((n >> 8) & 0xFF).to_byte())
  buf.write_byte((n & 0xFF).to_byte())
  buf.write_bytesview(b)
}

///|
fn bytes_to_lower_hex(b : BytesView) -> String {
  let hex_digits = b"0123456789abcdef"
  let sb = StringBuilder(capacity=b.length() * 2)
  for i = 0; i < b.length(); i = i + 1 {
    let v = b[i].to_int()
    sb.write_char(Int32::unsafe_to_char(hex_digits[(v >> 4) & 0x0F].to_int()))
    sb.write_char(Int32::unsafe_to_char(hex_digits[v & 0x0F].to_int()))
  }
  sb.to_string()
}

///|
/// Build the canonical length-prefixed binary `metadata` passed to RFC 9605 §4.4 `aad = header || metadata`.
pub fn build_frame_metadata(
  room_id : String,
  publisher_uid : String,
  media_kind : String,
  group_id : UInt64,
  object_id : UInt64,
  is_keyframe : Bool,
) -> Bytes {
  let r = str_to_utf8(room_id)
  let u = str_to_utf8(publisher_uid)
  let k = str_to_utf8(media_kind)
  let buf = Buffer(
    capacity=frame_meta_magic.length() +
      12 +
      r.length() +
      u.length() +
      k.length() +
      17,
  )
  buf.write_bytesview(frame_meta_magic[:])
  append_lp32_bytes(buf, r[:])
  append_lp32_bytes(buf, u[:])
  append_lp32_bytes(buf, k[:])
  append_u64_be(buf, group_id)
  append_u64_be(buf, object_id)
  buf.write_byte(if is_keyframe { b'\x01' } else { b'\x00' })
  buf.to_bytes()
}

///|
priv struct VerifiedRecvStream {
  stream_key : String
  key : Bytes
  salt : Bytes
  replay : ReplayWindow128
}

///|
/// Per-outbound-stream RFC 9605 encryptor bound to `(room_id, publisher_uid, media_kind, kid)`.
pub struct RoomStreamEncryptor {
  priv suite : CipherSuite
  priv room_id : String
  priv publisher_uid : String
  priv media_kind : String
  priv kid : UInt64
  priv entry : SendKeyEntry
}

///|
pub fn RoomStreamEncryptor::kid(self : RoomStreamEncryptor) -> UInt64 {
  self.kid
}

///|
pub fn RoomStreamEncryptor::encrypt_frame(
  self : RoomStreamEncryptor,
  plaintext : BytesView,
  group_id : UInt64,
  object_id : UInt64,
  is_keyframe : Bool,
) -> Bytes raise SFrameError {
  if self.entry.exhausted {
    raise CounterExhausted
  }
  let ctr = self.entry.next_ctr
  if ctr == 0xFFFF_FFFF_FFFF_FFFFUL {
    self.entry.exhausted = true
  } else {
    self.entry.next_ctr = ctr + 1UL
  }
  let meta = build_frame_metadata(
    self.room_id,
    self.publisher_uid,
    self.media_kind,
    group_id,
    object_id,
    is_keyframe,
  )
  seal_frame_with_entry(
    self.suite,
    self.entry,
    self.kid,
    ctr,
    plaintext,
    meta[:],
  )
}

///|
pub struct RoomSFrameKeyring {
  priv suite : CipherSuite
  priv room_id : String
  priv room_id_utf8 : Bytes
  priv room_prk_bytes : Bytes
  priv fingerprint_hex : String
  priv anti_replay : Bool
  priv used_send_kids : Map[String, Bool]
  priv recv_buckets : Map[String, Array[VerifiedRecvStream]]
  priv recv_uid_order : Array[String]
}

///|
/// Derive a room-bound RFC 9605 SFrame keyring from `room_id` and `passphrase`.
pub fn RoomSFrameKeyring::from_passphrase(
  room_id : String,
  passphrase : String,
  suite~ : CipherSuite = Aes128GcmSha256_128,
  anti_replay~ : Bool = true,
) -> RoomSFrameKeyring raise SFrameError {
  if room_id.is_empty() || passphrase.is_empty() {
    raise InvalidKeyUsage("room_id and passphrase must be non-empty")
  }
  let room_utf8 = str_to_utf8(room_id)
  let pass_utf8 = str_to_utf8(passphrase)
  let salt_buf = Buffer(capacity=room_salt_prefix.length() + room_utf8.length())
  salt_buf.write_bytesview(room_salt_prefix[:])
  salt_buf.write_bytesview(room_utf8[:])
  let epoch_secret = @pbkdf2.key(
    pass_utf8[:],
    salt_buf.to_bytes()[:],
    () => @sha2.Hasher::new(kind=@sha2.Kind::Sha256),
    rounds=pbkdf2_iterations,
    len=32,
  )
  let hash = suite_hasher(suite)
  let room_prk = @hkdf.extract(epoch_secret[:], hash)
  let fp_bytes = @hkdf.expand(room_prk, info=room_fp_info[:], len=4)
  {
    suite,
    room_id,
    room_id_utf8: room_utf8,
    room_prk_bytes: room_prk.bytes(),
    fingerprint_hex: bytes_to_lower_hex(fp_bytes[:]),
    anti_replay,
    used_send_kids: Map([]),
    recv_buckets: Map([]),
    recv_uid_order: [],
  }
}

///|
pub fn RoomSFrameKeyring::fingerprint_hex(self : RoomSFrameKeyring) -> String {
  self.fingerprint_hex
}

///|
pub fn RoomSFrameKeyring::cipher_suite(self : RoomSFrameKeyring) -> CipherSuite {
  self.suite
}

///|
/// Deterministically derive the RFC 9605 `base_key` for `(publisher_uid, media_kind, kid)` inside this room.
pub fn RoomSFrameKeyring::derive_stream_base_key(
  self : RoomSFrameKeyring,
  publisher_uid : String,
  media_kind : String,
  kid : UInt64,
) -> Bytes {
  let uid_utf8 = str_to_utf8(publisher_uid)
  let kind_utf8 = str_to_utf8(media_kind)
  let info_buf = Buffer(
    capacity=room_base_key_prefix.length() +
      20 +
      self.room_id_utf8.length() +
      uid_utf8.length() +
      kind_utf8.length(),
  )
  info_buf.write_bytesview(room_base_key_prefix[:])
  append_lp32_bytes(info_buf, self.room_id_utf8[:])
  append_lp32_bytes(info_buf, uid_utf8[:])
  append_lp32_bytes(info_buf, kind_utf8[:])
  append_u64_be(info_buf, kid)
  let prk = @hkdf.Prk::new(self.room_prk_bytes[:], suite_hasher(self.suite))
  @hkdf.expand(prk, info=info_buf.to_bytes()[:], len=self.suite.nk())
}

///|
pub fn RoomSFrameKeyring::create_stream_encryptor(
  self : RoomSFrameKeyring,
  publisher_uid : String,
  media_kind : String,
  kid : UInt64,
) -> RoomStreamEncryptor raise SFrameError {
  if publisher_uid.is_empty() || media_kind.is_empty() {
    raise InvalidKeyUsage("publisher_uid and media_kind must be non-empty")
  }
  let send_id = "\{publisher_uid}#\{media_kind}#\{kid}"
  if self.used_send_kids.contains(send_id) {
    raise InvalidKeyUsage(
      "duplicate outbound SFrame KID \{kid} for (\{publisher_uid}, \{media_kind})",
    )
  }
  self.used_send_kids[send_id] = true
  let base_key = self.derive_stream_base_key(publisher_uid, media_kind, kid)
  let d = derive_key_salt(self.suite, kid, base_key[:])
  {
    suite: self.suite,
    room_id: self.room_id,
    publisher_uid,
    media_kind,
    kid,
    entry: {
      key: d.sframe_key,
      salt: d.sframe_salt,
      next_ctr: 0UL,
      exhausted: false,
    },
  }
}

///|
/// Authenticate and decrypt an incoming RFC 9605 SFrame media payload for `(publisher_uid, media_kind)`.
pub fn RoomSFrameKeyring::decrypt_frame(
  self : RoomSFrameKeyring,
  wire_bytes : BytesView,
  publisher_uid : String,
  media_kind : String,
  group_id : UInt64,
  object_id : UInt64,
  is_keyframe : Bool,
) -> Bytes raise SFrameError {
  let (hdr, hdr_len) = decode_header(wire_bytes, strict_canonical=true)
  let stream_key = "\{media_kind}#\{hdr.kid}"
  let meta = build_frame_metadata(
    self.room_id,
    publisher_uid,
    media_kind,
    group_id,
    object_id,
    is_keyframe,
  )
  let aad = concat_header_and_metadata(hdr.raw[:], meta[:])
  let body = wire_bytes[hdr_len:]

  if self.recv_buckets.get(publisher_uid) is Some(bucket) {
    let mut found_idx : Int32 = -1
    for i = 0; i < bucket.length(); i = i + 1 {
      if bucket[i].stream_key == stream_key {
        found_idx = i
        break
      }
    }
    if found_idx >= 0 {
      let stream = bucket[found_idx]
      if self.anti_replay && stream.replay.is_duplicate_or_too_old(hdr.ctr) {
        raise ReplayDetected(hdr.ctr)
      }
      let nonce = form_nonce(stream.salt[:], hdr.ctr)
      let pt = aead_open(self.suite, stream.key[:], nonce[:], aad[:], body)
      if self.anti_replay {
        stream.replay.commit_authenticated(hdr.ctr)
      }
      if found_idx + 1 < bucket.length() {
        let promoted = bucket.remove(found_idx)
        bucket.push(promoted)
      }
      return pt
    }
  }

  let base_key = self.derive_stream_base_key(publisher_uid, media_kind, hdr.kid)
  let d = derive_key_salt(self.suite, hdr.kid, base_key[:])
  let nonce = form_nonce(d.sframe_salt[:], hdr.ctr)
  let pt = aead_open(self.suite, d.sframe_key[:], nonce[:], aad[:], body)
  let replay = ReplayWindow128::new()
  if self.anti_replay {
    replay.commit_authenticated(hdr.ctr)
  }

  let bucket = match self.recv_buckets.get(publisher_uid) {
    Some(b) => b
    None => {
      if self.recv_uid_order.length() >= max_verified_publisher_buckets {
        let evicted_uid = self.recv_uid_order.remove(0)
        self.recv_buckets.remove(evicted_uid)
      }
      let fresh : Array[VerifiedRecvStream] = []
      self.recv_buckets[publisher_uid] = fresh
      self.recv_uid_order.push(publisher_uid)
      fresh
    }
  }
  if bucket.length() >= max_verified_kids_per_publisher {
    ignore(bucket.remove(0))
  }
  bucket.push({ stream_key, key: d.sframe_key, salt: d.sframe_salt, replay, })
  pt
}
