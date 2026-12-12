///|
/// Each direction of a 1-RTT key phase owns its EVP state. The session
/// uses it synchronously on the MoonQUIC worker thread.
priv type PacketContexts

///|
extern "c" fn packet_cipher_available() -> Bool = "lc_packet_cipher_available"

///|
extern "c" fn new_packet_contexts() -> PacketContexts = "lc_packet_contexts_new"

///|
#borrow(ctx)
extern "c" fn packet_contexts_ready(ctx : PacketContexts) -> Bool = "lc_packet_contexts_ready"

///|
#borrow(ctx, key, nonce, aad, input, output)
extern "c" fn packet_cipher(
  ctx : PacketContexts,
  encrypt : Bool,
  key : Bytes,
  nonce : Bytes,
  nonce_at : Int32,
  aad : Bytes,
  aad_at : Int32,
  aad_len : Int32,
  input : Bytes,
  start : Int32,
  length : Int32,
  output : FixedArray[Byte],
) -> Int32 = "lc_packet_cipher"

///|
#borrow(ctx, key, sample, output)
extern "c" fn packet_mask(
  ctx : PacketContexts,
  key : Bytes,
  sample : Bytes,
  start : Int32,
  output : FixedArray[Byte],
) -> Bool = "lc_packet_mask"

///|
priv struct PacketCipher {
  ctx : PacketContexts
  key : Bytes
}

///|
impl @spec.Aead for PacketCipher with fn seal(self, nonce~, plain~, aad~) {
  let buf = FixedArray::make(plain.length() + 16, b'\x00')
  if nonce.length() == 12 &&
    packet_cipher(
      self.ctx,
      true,
      self.key,
      nonce.data(),
      nonce.start_offset(),
      aad.data(),
      aad.start_offset(),
      aad.length(),
      plain.data(),
      plain.start_offset(),
      plain.length(),
      buf,
    ) ==
    1 {
    return buf.unsafe_reinterpret_as_bytes()
  }
  @crypto.chacha_poly(self.key).seal(nonce~, plain~, aad~)
}

///|
impl @spec.Aead for PacketCipher with fn open(self, nonce~, cipher~, aad~) {
  guard nonce.length() == 12 && cipher.length() >= 16 else { raise Tag }
  let buf = FixedArray::make(cipher.length() - 16, b'\x00')
  match
    packet_cipher(
      self.ctx,
      false,
      self.key,
      nonce.data(),
      nonce.start_offset(),
      aad.data(),
      aad.start_offset(),
      aad.length(),
      cipher.data(),
      cipher.start_offset(),
      cipher.length(),
      buf,
    ) {
    1 => buf.unsafe_reinterpret_as_bytes()
    -1 => @crypto.chacha_poly(self.key).open(nonce~, cipher~, aad~)
    _ => raise Tag
  }
}

///|
/// Retain the exact negotiated suite, including the software implementation
/// for custom suites, other algorithms and platforms without EVP.
fn prepare_packet_cipher(keys : @crypto.Keys) -> @crypto.Suite? {
  let suite = keys.suite
  guard physical_equal(suite, @crypto.chacha20) && packet_cipher_available() else {
    return None
  }
  let ctx = new_packet_contexts()
  guard packet_contexts_ready(ctx) else { return None }
  let key = keys.key
  let hp = keys.hp
  let cipher : &@spec.Aead = PacketCipher::{ ctx, key, }
  Some({
    ..suite,
    aead: k => if physical_equal(k, key) { cipher } else { (suite.aead)(k) },
    mask: (k, sample) => {
      let buf = FixedArray::make(5, b'\x00')
      if physical_equal(k, hp) &&
        sample.length() >= 16 &&
        packet_mask(ctx, k, sample.data(), sample.start_offset(), buf) {
        buf.unsafe_reinterpret_as_bytes()
      } else {
        (suite.mask)(k, sample)
      }
    },
  })
}
