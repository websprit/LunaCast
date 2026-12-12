///|
/// Room-Scoped Passphrase & Epoch Key Management for RFC 9605 SFrame (`sframe/room_keyring.mbt`).
///
/// Bit-for-bit isomorphic with `createRoomE2eeContext` in `web/e2ee_crypto.js`:
/// 1. `epoch == 0` (100% backward compatible):
///    - `room_epoch_secret = PBKDF2-HMAC-SHA256(utf8(passphrase), utf8("lunacast-sframe-v1:" + room_id), 100_000, 32)`
///    - `room_prk = HKDF-Extract("", room_epoch_secret)` (using the cipher suite's hash)
///    - `fingerprint = hex(HKDF-Expand(room_prk, "LunaCast SFrame 1.0 Fingerprint", 4))`
///    - `base_key = HKDF-Expand(room_prk, "LunaCast SFrame 1.0 BaseKey " || lp32(room_id) || lp32(uid) || lp32(kind) || u64_be(kid), suite.nk())`
/// 2. `epoch >= 1` rotation paths:
///    - Path A (Forward-Secrecy Ratchet, `1 <= steps <= 64`):
///      `next_secret = HKDF-Expand(prk_e, "LunaCast SFrame 1.0 EpochRatchet" || u32_be(e + 1), 32)`
///      `prk_{e+1} = HKDF-Extract("", next_secret)`
///    - Path B (Post-Compromise New Passphrase / 32B Raw Secret):
///      * Passphrase: `salt_e = utf8("lunacast-sframe-v1:" + room_id + ":e" + u32_dec(epoch))`
///      * Raw secret: `prk_e = HKDF-Extract("", raw_secret)` (strictly 32 bytes)
///    - Domain-separated epoch derivations:
///      * `fingerprint_e = hex(HKDF-Expand(prk_e, "LunaCast SFrame 1.0 Fingerprint" || u32_be(epoch), 4))`
///      * `base_key_e = HKDF-Expand(prk_e, "LunaCast SFrame 1.0 EpochBaseKey " || u32_be(epoch) || lp32(room_id) || lp32(uid) || lp32(kind) || u64_be(kid), suite.nk())`
/// 3. Flat dual-slot receiver grace window (`active` + at most one bounded `prev` slot, never a
///    chained list), with per-publisher isolated verified receiver buckets (`<= 8` KIDs/publisher,
///    `<= 64` publishers) and immediate erasure on expiry or `grace_ms == 0`.

///|
let pbkdf2_iterations : Int32 = 100_000

///|
let max_ratchet_steps : UInt32 = 64U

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
let room_epoch_base_key_prefix : Bytes = b"LunaCast SFrame 1.0 EpochBaseKey "

///|
let room_epoch_ratchet_prefix : Bytes = b"LunaCast SFrame 1.0 EpochRatchet"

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
fn append_u32_be(buf : Buffer, v : UInt32) -> Unit {
  buf.write_byte(((v >> 24) & 0xFFU).to_byte())
  buf.write_byte(((v >> 16) & 0xFFU).to_byte())
  buf.write_byte(((v >> 8) & 0xFFU).to_byte())
  buf.write_byte((v & 0xFFU).to_byte())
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
  let prefix = frame_metadata_prefix(
    str_to_utf8(room_id),
    publisher_uid,
    media_kind,
  )
  frame_aad(b"", prefix, group_id, object_id, is_keyframe)
}

///|
/// The wire header and final 17 bytes change each frame. Encode the static
/// room/publisher/kind section just once per verified stream.
fn frame_metadata_prefix(
  r : Bytes,
  publisher_uid : String,
  media_kind : String,
) -> Bytes {
  let u = str_to_utf8(publisher_uid)
  let k = str_to_utf8(media_kind)
  let buf = Buffer(
    capacity=frame_meta_magic.length() +
      12 +
      r.length() +
      u.length() +
      k.length(),
  )
  buf.write_bytesview(frame_meta_magic[:])
  append_lp32_bytes(buf, r[:])
  append_lp32_bytes(buf, u[:])
  append_lp32_bytes(buf, k[:])
  buf.to_bytes()
}

///|
fn frame_aad(
  header : Bytes,
  prefix : Bytes,
  group_id : UInt64,
  object_id : UInt64,
  is_keyframe : Bool,
) -> Bytes {
  // Reserve exactly two u64 words and the keyframe flag after the prefix.
  // The fresh buffer is never mutated after conversion to Bytes.
  let pos = header.length() + prefix.length()
  let aad = FixedArray::make(pos + 17, b'\x00')
  aad.blit_from_bytesview(0, header[:])
  aad.blit_from_bytesview(header.length(), prefix[:])
  aad.unsafe_write_uint64_be(pos, group_id)
  aad.unsafe_write_uint64_be(pos + 8, object_id)
  aad[pos + 16] = if is_keyframe { b'\x01' } else { b'\x00' }
  aad.unsafe_reinterpret_as_bytes()
}

///|
priv struct VerifiedRecvStream {
  media_kind : String
  kid : UInt64
  prefix : Bytes
  cipher : FrameCipher
  salt : Bytes
  replay : ReplayWindow128
}

///|
#valtype
priv struct RoomFrame {
  header : SFrameHeader
  group_id : UInt64
  object_id : UInt64
  is_keyframe : Bool
}

///|
fn VerifiedRecvStream::decrypt(
  self : VerifiedRecvStream,
  frame : RoomFrame,
  anti_replay : Bool,
  body : BytesView,
) -> Bytes raise SFrameError {
  let ctr = frame.header.ctr
  if anti_replay && self.replay.is_duplicate_or_too_old(ctr) {
    raise ReplayDetected(ctr)
  }
  let nonce = form_nonce(self.salt[:], ctr)
  let aad = frame_aad(
    frame.header.raw,
    self.prefix,
    frame.group_id,
    frame.object_id,
    frame.is_keyframe,
  )
  let pt = self.cipher.open(nonce[:], aad[:], body)
  if anti_replay {
    self.replay.commit_authenticated(ctr)
  }
  pt
}

///|
priv struct EpochSlot {
  epoch : UInt32
  prk_bytes : Bytes
  fingerprint_hex : String
  recv_buckets : Map[String, Array[VerifiedRecvStream]]
  recv_uid_order : Array[String]
}

///|
fn derive_epoch_prk_from_passphrase(
  suite : CipherSuite,
  room_utf8 : Bytes,
  passphrase : String,
  epoch : UInt32,
) -> Bytes raise SFrameError {
  if room_utf8.is_empty() || passphrase.is_empty() {
    raise InvalidKeyUsage("room_id and passphrase must be non-empty")
  }
  let pass_utf8 = str_to_utf8(passphrase)
  let salt_str = if epoch == 0U { "" } else { ":e\{epoch}" }
  let salt_tail = str_to_utf8(salt_str)
  let salt_buf = Buffer(
    capacity=room_salt_prefix.length() + room_utf8.length() + salt_tail.length(),
  )
  salt_buf.write_bytesview(room_salt_prefix[:])
  salt_buf.write_bytesview(room_utf8[:])
  if !salt_tail.is_empty() {
    salt_buf.write_bytesview(salt_tail[:])
  }
  let epoch_secret = @pbkdf2.key(
    pass_utf8[:],
    salt_buf.to_bytes()[:],
    () => @sha2.Hasher::new(kind=@sha2.Kind::Sha256),
    rounds=pbkdf2_iterations,
    len=32,
  )
  @hkdf.extract(epoch_secret[:], suite_hasher(suite)).bytes()
}

///|
fn derive_epoch_fingerprint(
  suite : CipherSuite,
  prk_bytes : Bytes,
  epoch : UInt32,
) -> String {
  let prk = @hkdf.Prk::new(prk_bytes[:], suite_hasher(suite))
  let info = if epoch == 0U {
    room_fp_info
  } else {
    let buf = Buffer(capacity=room_fp_info.length() + 4)
    buf.write_bytesview(room_fp_info[:])
    append_u32_be(buf, epoch)
    buf.to_bytes()
  }
  let fp_bytes = @hkdf.expand(prk, info=info[:], len=4)
  bytes_to_lower_hex(fp_bytes[:])
}

///|
fn EpochSlot::new(
  suite : CipherSuite,
  epoch : UInt32,
  prk_bytes : Bytes,
) -> EpochSlot {
  {
    epoch,
    prk_bytes,
    fingerprint_hex: derive_epoch_fingerprint(suite, prk_bytes, epoch),
    recv_buckets: Map([]),
    recv_uid_order: [],
  }
}

///|
fn EpochSlot::derive_stream_base_key(
  self : EpochSlot,
  suite : CipherSuite,
  room_id_utf8 : Bytes,
  publisher_uid : String,
  media_kind : String,
  kid : UInt64,
) -> Bytes {
  let uid_utf8 = str_to_utf8(publisher_uid)
  let kind_utf8 = str_to_utf8(media_kind)
  let prefix = if self.epoch == 0U {
    room_base_key_prefix
  } else {
    room_epoch_base_key_prefix
  }
  let extra_epoch = if self.epoch == 0U { 0 } else { 4 }
  let info_buf = Buffer(
    capacity=prefix.length() +
      extra_epoch +
      20 +
      room_id_utf8.length() +
      uid_utf8.length() +
      kind_utf8.length(),
  )
  info_buf.write_bytesview(prefix[:])
  if self.epoch != 0U {
    append_u32_be(info_buf, self.epoch)
  }
  append_lp32_bytes(info_buf, room_id_utf8[:])
  append_lp32_bytes(info_buf, uid_utf8[:])
  append_lp32_bytes(info_buf, kind_utf8[:])
  append_u64_be(info_buf, kid)
  let prk = @hkdf.Prk::new(self.prk_bytes[:], suite_hasher(suite))
  @hkdf.expand(prk, info=info_buf.to_bytes()[:], len=suite.nk())
}

///|
fn EpochSlot::try_cached_decrypt(
  self : EpochSlot,
  anti_replay : Bool,
  publisher_uid : String,
  media_kind : String,
  frame : RoomFrame,
  body : BytesView,
) -> Bytes? raise SFrameError {
  guard self.recv_buckets.get(publisher_uid) is Some(bucket) else {
    return None
  }
  // MRU first. A failed authentication never changes the eviction order.
  for i = bucket.length() - 1; i >= 0; i = i - 1 {
    let stream = bucket[i]
    if stream.kid == frame.header.kid && stream.media_kind == media_kind {
      let pt = stream.decrypt(frame, anti_replay, body)
      if i + 1 < bucket.length() {
        bucket.push(bucket.remove(i))
      }
      return Some(pt)
    }
  }
  None
}

///|
fn EpochSlot::cold_decrypt_and_admit(
  self : EpochSlot,
  suite : CipherSuite,
  room_id_utf8 : Bytes,
  anti_replay : Bool,
  publisher_uid : String,
  media_kind : String,
  frame : RoomFrame,
  body : BytesView,
) -> Bytes raise SFrameError {
  let kid = frame.header.kid
  let base_key = self.derive_stream_base_key(
    suite, room_id_utf8, publisher_uid, media_kind, kid,
  )
  let d = derive_key_salt(suite, kid, base_key[:])
  let stream : VerifiedRecvStream = {
    media_kind,
    kid,
    prefix: frame_metadata_prefix(room_id_utf8, publisher_uid, media_kind),
    cipher: FrameCipher::new(suite, d.sframe_key[:]),
    salt: d.sframe_salt,
    replay: ReplayWindow128::new(),
  }
  let pt = stream.decrypt(frame, anti_replay, body)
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
  bucket.push(stream)
  pt
}

///|
/// Per-outbound-stream RFC 9605 encryptor bound to `(room_id, publisher_uid, media_kind, kid)`.
pub struct RoomStreamEncryptor {
  priv prefix : Bytes
  priv kid : UInt64
  priv epoch : UInt32
  priv entry : SendKeyEntry
}

///|
pub fn RoomStreamEncryptor::kid(self : RoomStreamEncryptor) -> UInt64 {
  self.kid
}

///|
pub fn RoomStreamEncryptor::epoch(self : RoomStreamEncryptor) -> UInt32 {
  self.epoch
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
  let hdr = encode_header(kid=self.kid, ctr~)
  let nonce = form_nonce(self.entry.salt[:], ctr)
  let aad = frame_aad(hdr, self.prefix, group_id, object_id, is_keyframe)
  hdr + self.entry.cipher.seal(nonce[:], aad[:], plaintext)
}

///|
pub struct RoomSFrameKeyring {
  priv suite : CipherSuite
  priv room_id_utf8 : Bytes
  priv anti_replay : Bool
  priv mut active : EpochSlot
  /// Flat single-slot grace window `(previous_slot, expires_at_ms)`. Never chained.
  priv mut prev : (EpochSlot, UInt64)?
  priv used_send_kids : Map[String, Bool]
}

///|
/// Derive a room-bound RFC 9605 SFrame keyring from `room_id` and `passphrase` at `epoch` (default `0`).
pub fn RoomSFrameKeyring::from_passphrase(
  room_id : String,
  passphrase : String,
  suite~ : CipherSuite = Aes128GcmSha256_128,
  anti_replay~ : Bool = true,
  epoch~ : UInt32 = 0U,
) -> RoomSFrameKeyring raise SFrameError {
  let room_id_utf8 = str_to_utf8(room_id)
  let prk_bytes = derive_epoch_prk_from_passphrase(
    suite, room_id_utf8, passphrase, epoch,
  )
  {
    suite,
    room_id_utf8,
    anti_replay,
    active: EpochSlot::new(suite, epoch, prk_bytes),
    prev: None,
    used_send_kids: Map([]),
  }
}

///|
/// Derive a room-bound RFC 9605 SFrame keyring from an external 32-byte root secret (e.g. MLS / KMS).
pub fn RoomSFrameKeyring::from_raw_secret(
  room_id : String,
  raw_secret : BytesView,
  suite~ : CipherSuite = Aes128GcmSha256_128,
  anti_replay~ : Bool = true,
  epoch~ : UInt32 = 0U,
) -> RoomSFrameKeyring raise SFrameError {
  if room_id.is_empty() {
    raise InvalidKeyUsage("room_id must be non-empty")
  }
  if raw_secret.length() != 32 {
    raise InvalidKeyUsage(
      "raw_secret must be exactly 32 bytes, got \{raw_secret.length()}",
    )
  }
  let prk_bytes = @hkdf.extract(raw_secret, suite_hasher(suite)).bytes()
  {
    suite,
    room_id_utf8: str_to_utf8(room_id),
    anti_replay,
    active: EpochSlot::new(suite, epoch, prk_bytes),
    prev: None,
    used_send_kids: Map([]),
  }
}

///|
pub fn RoomSFrameKeyring::current_epoch(self : RoomSFrameKeyring) -> UInt32 {
  self.active.epoch
}

///|
pub fn RoomSFrameKeyring::has_previous_epoch(self : RoomSFrameKeyring) -> Bool {
  self.prev is Some(_)
}

///|
pub fn RoomSFrameKeyring::fingerprint_hex(self : RoomSFrameKeyring) -> String {
  self.active.fingerprint_hex
}

///|
pub fn RoomSFrameKeyring::cipher_suite(self : RoomSFrameKeyring) -> CipherSuite {
  self.suite
}

///|
/// Immediately clear the previous epoch slot and its verified receiver buckets.
pub fn RoomSFrameKeyring::drop_previous_epoch(self : RoomSFrameKeyring) -> Unit {
  self.prev = None
}

///|
fn RoomSFrameKeyring::install_next_epoch(
  self : RoomSFrameKeyring,
  next_slot : EpochSlot,
  now_ms : UInt64,
  grace_ms : UInt64,
) -> UInt32 {
  let prior_active = self.active
  self.active = next_slot
  if grace_ms == 0UL {
    self.prev = None
  } else {
    let max_u64 = 0xFFFF_FFFF_FFFF_FFFFUL
    let expires_at = if grace_ms > max_u64 - now_ms {
      max_u64
    } else {
      now_ms + grace_ms
    }
    self.prev = Some((prior_active, expires_at))
  }
  self.active.epoch
}

///|
/// Path A: One-way forward-secrecy epoch ratchet (`1 <= steps <= 64`).
/// `next_secret = HKDF-Expand(prk_e, "LunaCast SFrame 1.0 EpochRatchet" || u32_be(e + 1), 32)`
/// `prk_{e+1} = HKDF-Extract("", next_secret)`
pub fn RoomSFrameKeyring::rotate_ratchet(
  self : RoomSFrameKeyring,
  steps~ : UInt32 = 1U,
  now_ms~ : UInt64 = 0UL,
  grace_ms~ : UInt64 = 10_000UL,
) -> UInt32 raise SFrameError {
  if steps == 0U || steps > max_ratchet_steps {
    raise InvalidKeyUsage(
      "ratchet steps must be in 1..\{max_ratchet_steps}, got \{steps}",
    )
  }
  if self.active.epoch > 0xFFFF_FFFFU - steps {
    raise InvalidKeyUsage("epoch overflow")
  }
  let mut cur_epoch = self.active.epoch
  let mut cur_prk = self.active.prk_bytes
  let hash = suite_hasher(self.suite)
  for _i = 0U; _i < steps; _i = _i + 1U {
    let next_epoch = cur_epoch + 1U
    let info_buf = Buffer(capacity=room_epoch_ratchet_prefix.length() + 4)
    info_buf.write_bytesview(room_epoch_ratchet_prefix[:])
    append_u32_be(info_buf, next_epoch)
    let prk = @hkdf.Prk::new(cur_prk[:], hash)
    let next_secret = @hkdf.expand(prk, info=info_buf.to_bytes()[:], len=32)
    cur_prk = @hkdf.extract(next_secret[:], hash).bytes()
    cur_epoch = next_epoch
  }
  let next_slot = EpochSlot::new(self.suite, cur_epoch, cur_prk)
  self.install_next_epoch(next_slot, now_ms, grace_ms)
}

///|
/// Path B (Passphrase): Post-compromise rotation injecting a fresh room passphrase at `epoch + 1`.
pub fn RoomSFrameKeyring::rotate_passphrase(
  self : RoomSFrameKeyring,
  new_passphrase : String,
  now_ms~ : UInt64 = 0UL,
  grace_ms~ : UInt64 = 10_000UL,
) -> UInt32 raise SFrameError {
  if self.active.epoch == 0xFFFF_FFFFU {
    raise InvalidKeyUsage("epoch overflow")
  }
  let next_epoch = self.active.epoch + 1U
  let next_prk = derive_epoch_prk_from_passphrase(
    self.suite,
    self.room_id_utf8,
    new_passphrase,
    next_epoch,
  )
  let next_slot = EpochSlot::new(self.suite, next_epoch, next_prk)
  self.install_next_epoch(next_slot, now_ms, grace_ms)
}

///|
/// Path B (Raw Secret): Post-compromise rotation injecting a 32-byte external root secret at `epoch + 1`.
pub fn RoomSFrameKeyring::rotate_raw_secret(
  self : RoomSFrameKeyring,
  raw_secret : BytesView,
  now_ms~ : UInt64 = 0UL,
  grace_ms~ : UInt64 = 10_000UL,
) -> UInt32 raise SFrameError {
  if raw_secret.length() != 32 {
    raise InvalidKeyUsage(
      "raw_secret must be exactly 32 bytes, got \{raw_secret.length()}",
    )
  }
  if self.active.epoch == 0xFFFF_FFFFU {
    raise InvalidKeyUsage("epoch overflow")
  }
  let next_epoch = self.active.epoch + 1U
  let next_prk = @hkdf.extract(raw_secret, suite_hasher(self.suite)).bytes()
  let next_slot = EpochSlot::new(self.suite, next_epoch, next_prk)
  self.install_next_epoch(next_slot, now_ms, grace_ms)
}

///|
/// Deterministically derive the RFC 9605 `base_key` for `(publisher_uid, media_kind, kid)`
/// under the currently active epoch.
pub fn RoomSFrameKeyring::derive_stream_base_key(
  self : RoomSFrameKeyring,
  publisher_uid : String,
  media_kind : String,
  kid : UInt64,
) -> Bytes {
  self.active.derive_stream_base_key(
    self.suite,
    self.room_id_utf8,
    publisher_uid,
    media_kind,
    kid,
  )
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
    prefix: frame_metadata_prefix(self.room_id_utf8, publisher_uid, media_kind),
    kid,
    epoch: self.active.epoch,
    entry: {
      cipher: FrameCipher::new(self.suite, d.sframe_key[:]),
      salt: d.sframe_salt,
      next_ctr: 0UL,
      exhausted: false,
    },
  }
}

///|
/// Authenticate and decrypt an incoming RFC 9605 SFrame media payload for `(publisher_uid, media_kind)`.
/// Supports flat dual-slot grace fallback to the previous epoch when `now_ms <= prev_expires_at_ms`,
/// and lazily erases expired previous epoch material.
pub fn RoomSFrameKeyring::decrypt_frame(
  self : RoomSFrameKeyring,
  wire_bytes : BytesView,
  publisher_uid : String,
  media_kind : String,
  group_id : UInt64,
  object_id : UInt64,
  is_keyframe : Bool,
  now_ms~ : UInt64 = 0UL,
) -> Bytes raise SFrameError {
  // Lazily erase expired previous epoch slot before inspecting keys.
  if self.prev is Some((_, exp)) && now_ms > exp {
    self.prev = None
  }

  let (hdr, hdr_len) = decode_header(wire_bytes, strict_canonical=true)
  let frame : RoomFrame = { header: hdr, group_id, object_id, is_keyframe, }
  let body = wire_bytes[hdr_len:]

  // 1. Hot path: active epoch verified bucket.
  match
    self.active.try_cached_decrypt(
      self.anti_replay,
      publisher_uid,
      media_kind,
      frame,
      body,
    ) {
    Some(pt) => return pt
    None => ()
  }

  // 2. Hot path: previous epoch verified bucket (still inside grace window).
  if self.prev is Some((prev_slot, _)) {
    match
      prev_slot.try_cached_decrypt(
        self.anti_replay,
        publisher_uid,
        media_kind,
        frame,
        body,
      ) {
      Some(pt) => return pt
      None => ()
    }
  }

  // 3. Cold path: try active epoch first; only fall back to previous epoch on auth failure.
  let active_res : Result[Bytes, SFrameError] = Ok(
    self.active.cold_decrypt_and_admit(
      self.suite,
      self.room_id_utf8,
      self.anti_replay,
      publisher_uid,
      media_kind,
      frame,
      body,
    ),
  ) catch {
    e => Err(e)
  }
  match active_res {
    Ok(pt) => pt
    Err(err) =>
      match self.prev {
        Some((prev_slot, _)) =>
          prev_slot.cold_decrypt_and_admit(
            self.suite,
            self.room_id_utf8,
            self.anti_replay,
            publisher_uid,
            media_kind,
            frame,
            body,
          )
        None => raise err
      }
  }
}
