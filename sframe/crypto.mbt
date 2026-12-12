///|
/// RFC 9605 §4.4 / §4.5 / §5.1 Key Derivation, AEAD Primitives, Ratcheting & `SFrameContext`.

///|
let label_prefix_key : Bytes = b"SFrame 1.0 Secret key "

///|
let label_prefix_salt : Bytes = b"SFrame 1.0 Secret salt "

///|
let label_ratchet : Bytes = b"SFrame 1.0 Ratchet"

///|
/// Maximum single-frame plaintext size (64 MiB), ensuring 32-bit AES-CTR block counters never wrap
/// or carry into the upper 96-bit SFrame nonce (RFC 9605 §4.5.1).
let max_sframe_plaintext_bytes : Int32 = 67_108_864

///|
/// Width of the per-KID sliding anti-replay window in frames (RFC 9605 §7.4 & §9.3).
/// Two 64-bit bitmap words cover 128 frames (~5.3s of 24fps video or ~2.5s of 20ms Opus audio).
let replay_window_width : UInt64 = 128UL

///|
#derive(Eq, Debug)
pub(all) struct DerivedSecrets {
  sframe_key_label : Bytes
  sframe_salt_label : Bytes
  sframe_secret : Bytes
  sframe_key : Bytes
  sframe_salt : Bytes
}

///|
fn suite_hasher(suite : CipherSuite) -> () -> &@spec.Hash {
  if suite.nh() == 64 {
    () => @sha2.Hasher::new(kind=@sha2.Kind::Sha512)
  } else {
    () => @sha2.Hasher::new(kind=@sha2.Kind::Sha256)
  }
}

///|
fn append_u64_be(buf : Buffer, v : UInt64) -> Unit {
  for i = 7; i >= 0; i = i - 1 {
    buf.write_byte(((v >> (i * 8)) & 0xFFUL).to_byte())
  }
}

///|
fn append_u16_be(buf : Buffer, v : UInt16) -> Unit {
  let n = v.to_int()
  buf.write_byte(((n >> 8) & 0xFF).to_byte())
  buf.write_byte((n & 0xFF).to_byte())
}

///|
fn build_hkdf_label(prefix : Bytes, kid : UInt64, suite : CipherSuite) -> Bytes {
  let buf = Buffer(capacity=prefix.length() + 10)
  buf.write_bytesview(prefix[:])
  append_u64_be(buf, kid)
  append_u16_be(buf, suite.to_id())
  buf.to_bytes()
}

///|
/// RFC 9605 §4.4.2 `derive_key_salt(KID, base_key)` returning intermediate labels, `sframe_secret`,
/// `sframe_key` (`AEAD.Nk` bytes), and `sframe_salt` (`AEAD.Nn = 12` bytes).
pub fn derive_key_salt(
  suite : CipherSuite,
  kid : UInt64,
  base_key : BytesView,
) -> DerivedSecrets {
  let hash = suite_hasher(suite)
  let prk = @hkdf.extract(base_key, hash)
  let key_label = build_hkdf_label(label_prefix_key, kid, suite)
  let salt_label = build_hkdf_label(label_prefix_salt, kid, suite)
  let sframe_key = @hkdf.expand(prk, info=key_label[:], len=suite.nk())
  let sframe_salt = @hkdf.expand(prk, info=salt_label[:], len=suite.nn())
  {
    sframe_key_label: key_label,
    sframe_salt_label: salt_label,
    sframe_secret: prk.bytes(),
    sframe_key,
    sframe_salt,
  }
}

///|
/// RFC 9605 §5.1 forward-secrecy sender key ratcheting:
/// `base_key[i+1] = HKDF-Expand(HKDF-Extract("", base_key[i]), "SFrame 1.0 Ratchet", Nh)`.
pub fn ratchet_base_key(suite : CipherSuite, base_key : BytesView) -> Bytes {
  let hash = suite_hasher(suite)
  let prk = @hkdf.extract(base_key, hash)
  @hkdf.expand(prk, info=label_ratchet[:], len=suite.nh())
}

///|
/// RFC 9605 §4.4.3 nonce construction: XOR `12`-byte `sframe_salt` with `12`-byte big-endian `ctr`.
pub fn form_nonce(
  sframe_salt : BytesView,
  ctr : UInt64,
) -> Bytes raise SFrameError {
  if sframe_salt.length() != 12 {
    raise InvalidKeyUsage(
      "sframe_salt must be 12 bytes, got \{sframe_salt.length()}",
    )
  }
  // Both ranges are exactly 12 bytes. XOR only the low 64 bits, retaining
  // the four high salt bytes. No mutable reference escapes this function.
  let out = sframe_salt.to_fixedarray()
  out.unsafe_write_uint64_be(4, sframe_salt.unsafe_read_uint64_be(4) ^ ctr)
  out.unsafe_reinterpret_as_bytes()
}

///|
fn constant_time_eq(a : BytesView, b : BytesView) -> Bool {
  if a.length() != b.length() {
    return false
  }
  let mut diff : Byte = b'\x00'
  for i = 0; i < a.length(); i = i + 1 {
    diff = diff | (a[i] ^ b[i])
  }
  diff == b'\x00'
}

///|
/// Only the expanded key and authentication setup live for a stream's
/// lifetime. Nonces, CTR counters and authentication inputs are per frame.
priv enum FrameCipher {
  Gcm(@gcm.Gcm)
  CtrHmac(@aes.Cipher, @hmac.Hmac, Int32)
}

///|
fn FrameCipher::new(
  suite : CipherSuite,
  key : BytesView,
) -> FrameCipher raise SFrameError {
  guard key.length() == suite.nk() else {
    raise InvalidKeyUsage("invalid AEAD key or nonce length")
  }
  let nka = suite.nka()
  let aes = @aes.Cipher::new(if nka == 0 { key } else { key[:nka] }) catch {
    _ => raise InvalidKeyUsage("invalid AES key")
  }
  if nka == 0 {
    let batch : GcmAes = { aes, }
    let gcm = @gcm.Gcm::new(batch, tag=suite.nt()) catch {
      _ => raise InvalidKeyUsage("invalid AES-GCM tag length")
    }
    Gcm(gcm)
  } else {
    CtrHmac(aes, @hmac.Hmac::new(key[nka:], suite_hasher(suite)), suite.nt())
  }
}

///|
fn compute_ctr_hmac_tag(
  mac : @hmac.Hmac,
  nt : Int32,
  nonce : BytesView,
  aad : BytesView,
  ct : BytesView,
) -> Bytes {
  // RFC 9605 §4.5.1. Feed large frame bodies directly to the keyed hash.
  let lengths = Buffer(capacity=24)
  lengths.write_uint64_be(aad.length().to_uint64())
  lengths.write_uint64_be(ct.length().to_uint64())
  lengths.write_uint64_be(nt.to_uint64())
  mac.reset()
  mac.write(lengths.to_bytes()[:])
  mac.write(nonce)
  mac.write(aad)
  mac.write(ct)
  mac.finish()[:nt].to_owned()
}

///|
fn frame_ctr(
  aes : @aes.Cipher,
  nonce : BytesView,
) -> @mode.Ctr raise SFrameError {
  let ic : FixedArray[Byte] = FixedArray::make(16, b'\x00')
  for i in 0..<12 {
    ic[i] = nonce[i]
  }
  @mode.Ctr::new(aes, ic.unsafe_reinterpret_as_bytes()[:]) catch {
    _ => raise InvalidKeyUsage("invalid AES-CTR initial counter")
  }
}

///|
fn FrameCipher::seal(
  self : FrameCipher,
  nonce : BytesView,
  aad : BytesView,
  plaintext : BytesView,
) -> Bytes raise SFrameError {
  guard nonce.length() == 12 else {
    raise InvalidKeyUsage("invalid AEAD key or nonce length")
  }
  if plaintext.length() > max_sframe_plaintext_bytes {
    raise InvalidKeyUsage("plaintext exceeds maximum SFrame frame size")
  }
  match self {
    Gcm(gcm) => gcm.seal(nonce~, plain=plaintext, aad~)
    CtrHmac(aes, mac, nt) => {
      let ct = frame_ctr(aes, nonce).apply(plaintext)
      ct + compute_ctr_hmac_tag(mac, nt, nonce, aad, ct[:])
    }
  }
}

///|
fn FrameCipher::open(
  self : FrameCipher,
  nonce : BytesView,
  aad : BytesView,
  ciphertext : BytesView,
) -> Bytes raise SFrameError {
  guard nonce.length() == 12 else {
    raise InvalidKeyUsage("invalid AEAD key or nonce length")
  }
  let nt = match self {
    Gcm(gcm) => gcm.size()
    CtrHmac(_, _, len) => len
  }
  let split = ciphertext.length() - nt
  guard split >= 0 && split <= max_sframe_plaintext_bytes else {
    raise AuthenticationFailed
  }
  match self {
    Gcm(gcm) =>
      gcm.open(nonce~, cipher=ciphertext, aad~) catch {
        _ => raise AuthenticationFailed
      }
    CtrHmac(aes, mac, nt) => {
      let ct = ciphertext[:split]
      let tag = compute_ctr_hmac_tag(mac, nt, nonce, aad, ct)
      guard constant_time_eq(ciphertext[split:], tag[:]) else {
        raise AuthenticationFailed
      }
      frame_ctr(aes, nonce).apply(ct)
    }
  }
}

///|
/// Low-level AEAD encrypt per RFC 9605 §4.5 & §4.5.1 (exposed for RFC 9605 Appendix C.2 testing).
pub fn aead_seal(
  suite : CipherSuite,
  key : BytesView,
  nonce : BytesView,
  aad : BytesView,
  plaintext : BytesView,
) -> Bytes raise SFrameError {
  FrameCipher::new(suite, key).seal(nonce, aad, plaintext)
}

///|
/// Low-level AEAD decrypt per RFC 9605 §4.5 & §4.5.1. Verifies authentication tag in constant time
/// BEFORE running AES-CTR decryption.
pub fn aead_open(
  suite : CipherSuite,
  key : BytesView,
  nonce : BytesView,
  aad : BytesView,
  ciphertext : BytesView,
) -> Bytes raise SFrameError {
  FrameCipher::new(suite, key).open(nonce, aad, ciphertext)
}

///|
priv struct SendKeyEntry {
  cipher : FrameCipher
  salt : Bytes
  mut next_ctr : UInt64
  mut exhausted : Bool
}

///|
priv struct ReplayWindow128 {
  mut initialized : Bool
  mut max_ctr : UInt64
  // Bit `d` (`0 <= d < 128`, where `d = max_ctr - ctr`) is `1` iff `ctr` has been authenticated.
  mut lo_mask : UInt64
  mut hi_mask : UInt64
}

///|
fn ReplayWindow128::new() -> ReplayWindow128 {
  { initialized: false, max_ctr: 0UL, lo_mask: 0UL, hi_mask: 0UL, }
}

///|
fn ReplayWindow128::is_duplicate_or_too_old(
  self : ReplayWindow128,
  ctr : UInt64,
) -> Bool {
  if !self.initialized {
    return false
  }
  if ctr > self.max_ctr {
    return false
  }
  let delta = self.max_ctr - ctr
  if delta >= replay_window_width {
    return true
  }
  let d = delta.to_int()
  if d < 64 {
    ((self.lo_mask >> d) & 1UL) != 0UL
  } else {
    ((self.hi_mask >> (d - 64)) & 1UL) != 0UL
  }
}

///|
fn ReplayWindow128::commit_authenticated(
  self : ReplayWindow128,
  ctr : UInt64,
) -> Unit {
  if !self.initialized {
    self.initialized = true
    self.max_ctr = ctr
    self.lo_mask = 1UL
    self.hi_mask = 0UL
    return
  }
  if ctr > self.max_ctr {
    let shift_u = ctr - self.max_ctr
    if shift_u >= replay_window_width {
      self.lo_mask = 1UL
      self.hi_mask = 0UL
    } else {
      let s = shift_u.to_int()
      if s >= 64 {
        self.hi_mask = self.lo_mask << (s - 64)
        self.lo_mask = 1UL
      } else {
        self.hi_mask = (self.hi_mask << s) | (self.lo_mask >> (64 - s))
        self.lo_mask = (self.lo_mask << s) | 1UL
      }
    }
    self.max_ctr = ctr
  } else {
    let delta = self.max_ctr - ctr
    if delta >= replay_window_width {
      return
    }
    let d = delta.to_int()
    if d < 64 {
      self.lo_mask = self.lo_mask | (1UL << d)
    } else {
      self.hi_mask = self.hi_mask | (1UL << (d - 64))
    }
  }
}

///|
priv struct RecvKeyEntry {
  cipher : FrameCipher
  salt : Bytes
  replay : ReplayWindow128
}

///|
/// Stateful RFC 9605 SFrame encryption/decryption context enforcing send/receive key separation
/// (§4.4.1), monotonic send counters (§9.1), and optional 128-frame sliding anti-replay (§9.3).
pub struct SFrameContext {
  priv suite : CipherSuite
  priv anti_replay : Bool
  priv send_keys : Map[UInt64, SendKeyEntry]
  priv recv_keys : Map[UInt64, RecvKeyEntry]
}

///|
pub fn SFrameContext::new(
  suite : CipherSuite,
  anti_replay~ : Bool = true,
) -> SFrameContext {
  { suite, anti_replay, send_keys: Map([]), recv_keys: Map([]), }
}

///|
pub fn SFrameContext::cipher_suite(self : SFrameContext) -> CipherSuite {
  self.suite
}

///|
/// Provision `kid` for outbound encryption (RFC 9605 §4.4.1: a KID MUST NEVER be registered for
/// both send and receive in the same context).
pub fn SFrameContext::add_send_key(
  self : SFrameContext,
  kid : UInt64,
  base_key : BytesView,
) -> Unit raise SFrameError {
  if self.send_keys.contains(kid) {
    raise InvalidKeyUsage(
      "KID \{kid} is already registered as a send key (call remove_key before rotating to avoid CTR reset)",
    )
  }
  if self.recv_keys.contains(kid) {
    raise InvalidKeyUsage(
      "KID \{kid} is already registered as a receive key (§4.4.1 forbids dual send/recv use)",
    )
  }
  let d = derive_key_salt(self.suite, kid, base_key)
  self.send_keys[kid] = {
    cipher: FrameCipher::new(self.suite, d.sframe_key[:]),
    salt: d.sframe_salt,
    next_ctr: 0UL,
    exhausted: false,
  }
}

///|
/// Provision `kid` for inbound decryption.
pub fn SFrameContext::add_recv_key(
  self : SFrameContext,
  kid : UInt64,
  base_key : BytesView,
) -> Unit raise SFrameError {
  if self.send_keys.contains(kid) {
    raise InvalidKeyUsage(
      "KID \{kid} is already registered as a send key (§4.4.1 forbids dual send/recv use)",
    )
  }
  let d = derive_key_salt(self.suite, kid, base_key)
  self.recv_keys[kid] = {
    cipher: FrameCipher::new(self.suite, d.sframe_key[:]),
    salt: d.sframe_salt,
    replay: ReplayWindow128::new(),
  }
}

///|
pub fn SFrameContext::remove_key(self : SFrameContext, kid : UInt64) -> Unit {
  self.send_keys.remove(kid)
  self.recv_keys.remove(kid)
}

///|
fn concat_header_and_metadata(hdr : BytesView, metadata : BytesView) -> Bytes {
  if metadata.length() == 0 {
    return hdr.to_owned()
  }
  let buf = Buffer(capacity=hdr.length() + metadata.length())
  buf.write_bytesview(hdr)
  buf.write_bytesview(metadata)
  buf.to_bytes()
}

///|
fn seal_frame_with_entry(
  entry : SendKeyEntry,
  kid : UInt64,
  ctr : UInt64,
  plaintext : BytesView,
  metadata : BytesView,
) -> Bytes raise SFrameError {
  let hdr = encode_header(kid~, ctr~)
  let nonce = form_nonce(entry.salt[:], ctr)
  let aad = concat_header_and_metadata(hdr[:], metadata)
  hdr + entry.cipher.seal(nonce[:], aad[:], plaintext)
}

///|
/// Encrypt `plaintext` with `kid` using the next monotonic counter (`0, 1, 2, ...`).
pub fn SFrameContext::protect(
  self : SFrameContext,
  kid : UInt64,
  plaintext : BytesView,
  metadata~ : BytesView = b""[:],
) -> Bytes raise SFrameError {
  guard self.send_keys.get(kid) is Some(entry) else { raise MissingKey(kid) }
  if entry.exhausted {
    raise CounterExhausted
  }
  let ctr = entry.next_ctr
  if ctr == 0xFFFF_FFFF_FFFF_FFFFUL {
    entry.exhausted = true
  } else {
    entry.next_ctr = ctr + 1UL
  }
  seal_frame_with_entry(entry, kid, ctr, plaintext, metadata)
}

///|
/// Encrypt `plaintext` with an explicit strictly advancing `ctr` (for RFC 9605 test vectors or
/// external counter persistence per §9.1; rejects any `ctr < next_ctr` to prevent nonce reuse).
pub fn SFrameContext::protect_with_ctr(
  self : SFrameContext,
  kid : UInt64,
  ctr : UInt64,
  plaintext : BytesView,
  metadata~ : BytesView = b""[:],
) -> Bytes raise SFrameError {
  guard self.send_keys.get(kid) is Some(entry) else { raise MissingKey(kid) }
  if entry.exhausted || ctr < entry.next_ctr {
    raise CounterExhausted
  }
  if ctr == 0xFFFF_FFFF_FFFF_FFFFUL {
    entry.exhausted = true
  } else {
    entry.next_ctr = ctr + 1UL
  }
  seal_frame_with_entry(entry, kid, ctr, plaintext, metadata)
}

///|
/// Authenticate and decrypt an RFC 9605 SFrame packet, returning `(kid, ctr, plaintext)`.
/// Anti-replay state is committed ONLY after AEAD authentication succeeds.
pub fn SFrameContext::unprotect(
  self : SFrameContext,
  sframe_ciphertext : BytesView,
  metadata~ : BytesView = b""[:],
) -> (UInt64, UInt64, Bytes) raise SFrameError {
  let (hdr, hdr_len) = decode_header(sframe_ciphertext)
  guard self.recv_keys.get(hdr.kid) is Some(entry) else {
    raise MissingKey(hdr.kid)
  }
  if self.anti_replay && entry.replay.is_duplicate_or_too_old(hdr.ctr) {
    raise ReplayDetected(hdr.ctr)
  }
  let nonce = form_nonce(entry.salt[:], hdr.ctr)
  let aad = concat_header_and_metadata(hdr.raw[:], metadata)
  let body = sframe_ciphertext[hdr_len:]
  let pt = entry.cipher.open(nonce[:], aad[:], body)
  if self.anti_replay {
    entry.replay.commit_authenticated(hdr.ctr)
  }
  (hdr.kid, hdr.ctr, pt)
}
