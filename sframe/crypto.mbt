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
  let out : FixedArray[Byte] = FixedArray::make(12, b'\x00')
  for i = 0; i < 4; i = i + 1 {
    out[i] = sframe_salt[i]
  }
  for i = 0; i < 8; i = i + 1 {
    let shift = (7 - i) * 8
    let cb = ((ctr >> shift) & 0xFFUL).to_byte()
    out[4 + i] = sframe_salt[4 + i] ^ cb
  }
  Bytes::from_array(out)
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
fn compute_ctr_hmac_tag(
  suite : CipherSuite,
  auth_key : BytesView,
  nonce : BytesView,
  aad : BytesView,
  ct : BytesView,
) -> Bytes {
  let nt = suite.nt()
  let buf = Buffer(capacity=24 + nonce.length() + aad.length() + ct.length())
  append_u64_be(buf, aad.length().to_uint64())
  append_u64_be(buf, ct.length().to_uint64())
  append_u64_be(buf, nt.to_uint64())
  buf.write_bytesview(nonce)
  buf.write_bytesview(aad)
  buf.write_bytesview(ct)
  let full_mac = @hmac.mac(auth_key, buf.to_bytes()[:], suite_hasher(suite))
  full_mac[0:nt].to_owned()
}

///|
fn make_ctr_initial_counter(nonce : BytesView) -> Bytes {
  let ic : FixedArray[Byte] = FixedArray::make(16, b'\x00')
  for i = 0; i < 12; i = i + 1 {
    ic[i] = nonce[i]
  }
  Bytes::from_array(ic)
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
  if key.length() != suite.nk() || nonce.length() != suite.nn() {
    raise InvalidKeyUsage("invalid AEAD key or nonce length")
  }
  if plaintext.length() > max_sframe_plaintext_bytes {
    raise InvalidKeyUsage("plaintext exceeds maximum SFrame frame size")
  }
  let nka = suite.nka()
  if nka > 0 {
    let enc_key = key[0:nka]
    let auth_key = key[nka:]
    let ic = make_ctr_initial_counter(nonce)
    let aes_blk = @aes.Cipher::new(enc_key) catch {
      _ => raise InvalidKeyUsage("invalid AES-CTR subkey")
    }
    let ctr_mode = @mode.Ctr::new(aes_blk, ic[:]) catch {
      _ => raise InvalidKeyUsage("invalid AES-CTR initial counter")
    }
    let ct = ctr_mode.apply(plaintext)
    let tag = compute_ctr_hmac_tag(suite, auth_key, nonce, aad, ct[:])
    let out = Buffer(capacity=ct.length() + tag.length())
    out.write_bytesview(ct[:])
    out.write_bytesview(tag[:])
    out.to_bytes()
  } else {
    let aes_blk = @aes.Cipher::new(key) catch {
      _ => raise InvalidKeyUsage("invalid AES-GCM key")
    }
    let gcm = @gcm.Gcm::new(aes_blk, tag=suite.nt()) catch {
      _ => raise InvalidKeyUsage("invalid AES-GCM tag length")
    }
    gcm.seal(nonce~, plain=plaintext, aad~)
  }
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
  let nt = suite.nt()
  if key.length() != suite.nk() || nonce.length() != suite.nn() {
    raise InvalidKeyUsage("invalid AEAD key or nonce length")
  }
  if ciphertext.length() < nt {
    raise AuthenticationFailed
  }
  if ciphertext.length() - nt > max_sframe_plaintext_bytes {
    raise AuthenticationFailed
  }
  let nka = suite.nka()
  if nka > 0 {
    let split = ciphertext.length() - nt
    let inner_ct = ciphertext[0:split]
    let got_tag = ciphertext[split:]
    let enc_key = key[0:nka]
    let auth_key = key[nka:]
    let want_tag = compute_ctr_hmac_tag(suite, auth_key, nonce, aad, inner_ct)
    if !constant_time_eq(got_tag, want_tag[:]) {
      raise AuthenticationFailed
    }
    let ic = make_ctr_initial_counter(nonce)
    let aes_blk = @aes.Cipher::new(enc_key) catch {
      _ => raise AuthenticationFailed
    }
    let ctr_mode = @mode.Ctr::new(aes_blk, ic[:]) catch {
      _ => raise AuthenticationFailed
    }
    ctr_mode.apply(inner_ct)
  } else {
    let aes_blk = @aes.Cipher::new(key) catch {
      _ => raise AuthenticationFailed
    }
    let gcm = @gcm.Gcm::new(aes_blk, tag=nt) catch {
      _ => raise AuthenticationFailed
    }
    gcm.open(nonce~, cipher=ciphertext, aad~) catch {
      _ => raise AuthenticationFailed
    }
  }
}

///|
priv struct SendKeyEntry {
  key : Bytes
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
  key : Bytes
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
    key: d.sframe_key,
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
    key: d.sframe_key,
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
  suite : CipherSuite,
  entry : SendKeyEntry,
  kid : UInt64,
  ctr : UInt64,
  plaintext : BytesView,
  metadata : BytesView,
) -> Bytes raise SFrameError {
  let hdr = encode_header(kid~, ctr~)
  let nonce = form_nonce(entry.salt[:], ctr)
  let aad = concat_header_and_metadata(hdr[:], metadata)
  let ct = aead_seal(suite, entry.key[:], nonce[:], aad[:], plaintext)
  let out = Buffer(capacity=hdr.length() + ct.length())
  out.write_bytesview(hdr[:])
  out.write_bytesview(ct[:])
  out.to_bytes()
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
  seal_frame_with_entry(self.suite, entry, kid, ctr, plaintext, metadata)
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
  seal_frame_with_entry(self.suite, entry, kid, ctr, plaintext, metadata)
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
  let pt = aead_open(self.suite, entry.key[:], nonce[:], aad[:], body)
  if self.anti_replay {
    entry.replay.commit_authenticated(hdr.ctr)
  }
  (hdr.kid, hdr.ctr, pt)
}
