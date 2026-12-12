///|
/// Standard `draft-ietf-moq-secure-objects` + MSF (`draft-ietf-moq-msf-02`) object-level E2EE.
///
/// Pure Sans-I/O with zero local package dependencies: accepts pre-encoded wire byte slices
/// (`track_ns_wire`, `track_name`, `immutable_props`) and reuses the RFC 9605/10079 AEAD and HKDF
/// primitives in `sframe/crypto.mbt`.
///
/// Supported MSF `moq-secure-objects` cipher suites (`draft-ietf-moq-msf-02` §cipherSuite):
/// - `"aes-128-gcm-sha256"` (`0x0004`, MUST support)
/// - `"aes-256-gcm-sha512"` (`0x0005`, MAY support)
/// - `"aes-128-ctr-hmac-sha256-80"` (`0x0001`, SHOULD support)

///|
let so_kdf_prefix : Bytes = b"MOQ Secure Objects 1.0 "

///|
let so_aad_prefix : Bytes = b"MOQ-SO-AAD-v1"

///|
let so_max_object_id : UInt64 = 0xFFFF_FFFFUL

///|
/// Map an MSF `moq-secure-objects` lowercase `cipherSuite` identifier to `CipherSuite`.
pub fn secure_objects_suite_from_name(name : String) -> CipherSuite? {
  match name {
    "aes-128-gcm-sha256" => Some(Aes128GcmSha256_128)
    "aes-256-gcm-sha512" => Some(Aes256GcmSha512_128)
    "aes-128-ctr-hmac-sha256-80" => Some(Aes128CtrHmacSha256_80)
    _ => None
  }
}

///|
/// Map a supported `CipherSuite` to its canonical MSF `moq-secure-objects` lowercase identifier.
pub fn secure_objects_suite_name(suite : CipherSuite) -> String? {
  match suite {
    Aes128GcmSha256_128 => Some("aes-128-gcm-sha256")
    Aes256GcmSha512_128 => Some("aes-256-gcm-sha512")
    Aes128CtrHmacSha256_80 => Some("aes-128-ctr-hmac-sha256-80")
    _ => None
  }
}

///|
fn append_u32_be_so(buf : Buffer, v : Int32) -> Unit {
  let u = v.reinterpret_as_uint()
  buf.write_byte(((u >> 24) & 0xFFU).to_byte())
  buf.write_byte(((u >> 16) & 0xFFU).to_byte())
  buf.write_byte(((u >> 8) & 0xFFU).to_byte())
  buf.write_byte((u & 0xFFU).to_byte())
}

///|
fn build_so_kdf_info(
  suite : CipherSuite,
  track_ns_wire : BytesView,
  track_name : BytesView,
  kid : UInt64,
  role_suffix : Bytes,
) -> Bytes {
  let cap = so_kdf_prefix.length() +
    2 +
    4 +
    track_ns_wire.length() +
    4 +
    track_name.length() +
    8 +
    role_suffix.length()
  let buf = Buffer(capacity=cap)
  buf.write_bytesview(so_kdf_prefix[:])
  append_u16_be(buf, suite.to_id())
  append_u32_be_so(buf, track_ns_wire.length())
  buf.write_bytesview(track_ns_wire)
  append_u32_be_so(buf, track_name.length())
  buf.write_bytesview(track_name)
  append_u64_be(buf, kid)
  buf.write_bytesview(role_suffix[:])
  buf.to_bytes()
}

///|
/// Derived per-(track, KID) key and salt for `moq-secure-objects`.
#derive(Eq, Debug)
pub(all) struct SecureObjectKeys {
  key : Bytes
  salt : Bytes
}

///|
/// Derive per-track AEAD key and 12-byte salt from `track_base_key` (must be >= 16 bytes)
/// bound to `(suite, track_ns_wire, track_name, kid)`.
pub fn derive_secure_object_keys(
  suite : CipherSuite,
  track_base_key : BytesView,
  track_ns_wire : BytesView,
  track_name : BytesView,
  kid : UInt64,
) -> SecureObjectKeys raise SFrameError {
  if secure_objects_suite_name(suite) is None {
    raise UnsupportedCipherSuite(suite.to_id())
  }
  if track_base_key.length() < 16 {
    raise InvalidKeyUsage("track_base_key must be at least 16 bytes")
  }
  let hash = suite_hasher(suite)
  let prk = @hkdf.extract(track_base_key, hash)
  let key_info = build_so_kdf_info(
    suite, track_ns_wire, track_name, kid, b" key",
  )
  let salt_info = build_so_kdf_info(
    suite, track_ns_wire, track_name, kid, b" salt",
  )
  let key = @hkdf.expand(prk, info=key_info[:], len=suite.nk())
  let salt = @hkdf.expand(prk, info=salt_info[:], len=suite.nn())
  { key, salt, }
}

///|
/// Build deterministic 96-bit nonce XORing `salt` with `group_id (64-bit BE) || object_id (32-bit BE)`.
pub fn form_secure_object_nonce(
  salt : BytesView,
  group_id : UInt64,
  object_id : UInt64,
) -> Bytes raise SFrameError {
  if salt.length() != 12 {
    raise InvalidKeyUsage("secure object salt must be 12 bytes")
  }
  if object_id > so_max_object_id {
    raise InvalidKeyUsage("secure object object_id exceeds 32-bit nonce budget")
  }
  let out : FixedArray[Byte] = FixedArray::make(12, b'\x00')
  for i = 0; i < 8; i = i + 1 {
    let shift = (7 - i) * 8
    out[i] = salt[i] ^ ((group_id >> shift) & 0xFFUL).to_byte()
  }
  for j = 0; j < 4; j = j + 1 {
    let shift = (3 - j) * 8
    out[8 + j] = salt[8 + j] ^ ((object_id >> shift) & 0xFFUL).to_byte()
  }
  Bytes::from_array(out)
}

///|
/// Build length-prefixed AAD binding `(suite, track_ns_wire, track_name, group_id, object_id, kid, immutable_props)`.
pub fn build_secure_object_aad(
  suite : CipherSuite,
  track_ns_wire : BytesView,
  track_name : BytesView,
  group_id : UInt64,
  object_id : UInt64,
  kid : UInt64,
  immutable_props : BytesView,
) -> Bytes {
  let cap = so_aad_prefix.length() +
    2 +
    4 +
    track_ns_wire.length() +
    4 +
    track_name.length() +
    24 +
    4 +
    immutable_props.length()
  let buf = Buffer(capacity=cap)
  buf.write_bytesview(so_aad_prefix[:])
  append_u16_be(buf, suite.to_id())
  append_u32_be_so(buf, track_ns_wire.length())
  buf.write_bytesview(track_ns_wire)
  append_u32_be_so(buf, track_name.length())
  buf.write_bytesview(track_name)
  append_u64_be(buf, group_id)
  append_u64_be(buf, object_id)
  append_u64_be(buf, kid)
  append_u32_be_so(buf, immutable_props.length())
  buf.write_bytesview(immutable_props)
  buf.to_bytes()
}

///|
/// Stateful track-scoped `moq-secure-objects` AEAD context for one `(track, kid)`.
pub struct SecureObjectsContext {
  priv suite : CipherSuite
  priv track_ns_wire : Bytes
  priv track_name : Bytes
  priv kid : UInt64
  priv cipher : FrameCipher
  priv salt : Bytes
  priv mut has_sealed : Bool
  priv mut last_group_id : UInt64
  priv mut last_object_id : UInt64
}

///|
pub fn SecureObjectsContext::new(
  suite : CipherSuite,
  track_base_key : BytesView,
  track_ns_wire : BytesView,
  track_name : BytesView,
  kid : UInt64,
) -> SecureObjectsContext raise SFrameError {
  let derived = derive_secure_object_keys(
    suite, track_base_key, track_ns_wire, track_name, kid,
  )
  {
    suite,
    track_ns_wire: track_ns_wire.to_owned(),
    track_name: track_name.to_owned(),
    kid,
    cipher: FrameCipher::new(suite, derived.key[:]),
    salt: derived.salt,
    has_sealed: false,
    last_group_id: 0UL,
    last_object_id: 0UL,
  }
}

///|
pub fn SecureObjectsContext::kid(self : SecureObjectsContext) -> UInt64 {
  self.kid
}

///|
pub fn SecureObjectsContext::suite(self : SecureObjectsContext) -> CipherSuite {
  self.suite
}

///|
/// Encrypt `plaintext` (typically `[PrivateProperties || LOC Payload]`) with authenticated
/// MOQT track identity, location `(group_id, object_id)`, `kid`, and `immutable_props`.
/// Enforces strictly increasing `(group_id, object_id)` to prevent catastrophic AEAD nonce reuse.
pub fn SecureObjectsContext::seal_object(
  self : SecureObjectsContext,
  group_id : UInt64,
  object_id : UInt64,
  immutable_props : BytesView,
  plaintext : BytesView,
) -> Bytes raise SFrameError {
  if self.has_sealed &&
    (
      group_id < self.last_group_id ||
      (group_id == self.last_group_id && object_id <= self.last_object_id)
    ) {
    raise InvalidKeyUsage(
      "secure object (group_id, object_id) must strictly increase per sender context",
    )
  }
  let nonce = form_secure_object_nonce(self.salt[:], group_id, object_id)
  let aad = build_secure_object_aad(
    self.suite,
    self.track_ns_wire[:],
    self.track_name[:],
    group_id,
    object_id,
    self.kid,
    immutable_props,
  )
  let ct = self.cipher.seal(nonce[:], aad[:], plaintext)
  self.has_sealed = true
  self.last_group_id = group_id
  self.last_object_id = object_id
  ct
}

///|
/// Authenticate and decrypt an encrypted MOQT object payload.
pub fn SecureObjectsContext::open_object(
  self : SecureObjectsContext,
  group_id : UInt64,
  object_id : UInt64,
  immutable_props : BytesView,
  ciphertext : BytesView,
) -> Bytes raise SFrameError {
  let nonce = form_secure_object_nonce(self.salt[:], group_id, object_id)
  let aad = build_secure_object_aad(
    self.suite,
    self.track_ns_wire[:],
    self.track_name[:],
    group_id,
    object_id,
    self.kid,
    immutable_props,
  )
  self.cipher.open(nonce[:], aad[:], ciphertext)
}
