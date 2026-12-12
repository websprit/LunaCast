///|
/// Generate reproducible nonuniform test vectors, including unaligned data.
fn gcm_test_vectors(initial : UInt32) -> (Int32) -> Bytes {
  let mut seed = initial
  fn(n) {
    let data = FixedArray::make(n, b'\x00')
    for i in 0..<n {
      seed = seed * 1664525U + 1013904223U
      data[i] = (seed >> 24).to_byte()
    }
    data.unsafe_reinterpret_as_bytes()
  }
}

///|
test "GCM batch AES matches MoonCrypt for unaligned and incomplete groups" {
  let sample = gcm_test_vectors(0x85E2F9C3U)
  for n in [16, 32] {
    for _ in 0..<4 {
      let key = sample(n)
      let aes = @aes.Cipher::new(key[:])
      let adapt : GcmAes = { aes, }
      let batch : &@spec.Block = adapt
      for blocks in 0..<=35 {
        let wrapped = sample(blocks * 16 + 8)
        let offset = blocks % 8
        let input = wrapped[offset:offset + blocks * 16]
        assert_eq(batch.encrypt_blocks(input), aes.encrypt_blocks(input))
      }
    }
  }
}

///|
test "SFrame GCM matches the reference and rejects altered large frames" {
  let bytes = gcm_test_vectors(0xF7695703U)
  for suite in [Aes128GcmSha256_128, Aes256GcmSha512_128] {
    let key = bytes(suite.nk())
    let aes = @aes.Cipher::new(key[:])
    let reference = @gcm.Gcm::new(aes)
    let cipher = FrameCipher::new(suite, key[:])
    for
      size in [
        0, 1, 15, 16, 17, 47, 48, 49, 63, 64, 65, 127, 128, 129, 239, 240, 241, 255,
        256, 257, 511, 512, 513, 4095, 4096, 4097, 25_000, 65_537,
      ] {
      let nonce = bytes(12)
      let aad = bytes(size % 37)
      let data = bytes(size + 6)
      let plain = data[3:size + 3]
      let wire = reference.seal(nonce=nonce[:], plain~, aad=aad[:])
      assert_eq(cipher.seal(nonce[:], aad[:], plain), wire)
      let wrapped = b"#" + wire + b"end"
      let ct = wrapped[1:wire.length() + 1]
      for i in [size / 2, wire.length() - 1] {
        let altered = ct.to_fixedarray()
        altered[i] = altered[i] ^ b'\x01'
        let rejected = try {
          ignore(
            cipher.open(
              nonce[:],
              aad[:],
              altered.unsafe_reinterpret_as_bytes()[:],
            ),
          )
          false
        } catch {
          AuthenticationFailed => true
          e => raise e
        }
        assert_true(rejected)
      }
      assert_eq(cipher.open(nonce[:], aad[:], ct), plain.to_owned())
    }
  }
}
