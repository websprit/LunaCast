///|
test "1-RTT EVP matches software across offsets, key updates, authentication failures and reuse" {
  let suite = @crypto.chacha20
  let secret = Bytes::make(32, 37)
  let original = @crypto.Keys::of(secret[:], suite~)
  let (_, changed) = @crypto.next(secret[:], suite~)
  let available = packet_cipher_available()
  if @env.get_env_var("LUNACAST_TEST_REQUIRE_EVP") == Some("1") {
    assert_true(available)
  }
  assert_true(prepare_packet_cipher(@crypto.Keys::of(secret[:])) is None)
  for keys in [original, { ..changed, hp: original.hp, }] {
    guard prepare_packet_cipher(keys) is Some(fast) else {
      assert_false(available)
      continue
    }
    let accelerated = { ..keys, suite: fast, }
    let aead = (fast.aead)(keys.key)
    let reference = (suite.aead)(keys.key)
    let header = b"\x41\x00\x01"
    for n in [0, 1, 2, 16, 127, 1152, 4096] {
      let data = Bytes::make(n + 4, 17)
      let plain = data[3:n + 3]
      let nonce = secret[4:16]
      let aad = secret[1:9]
      let encrypted = aead.seal(nonce~, plain~, aad~)
      assert_eq(encrypted, reference.seal(nonce~, plain~, aad~))
      let packet = b"1234" + encrypted + b"5678"
      let cipher = packet[4:n + 20]
      assert_eq(aead.open(nonce~, cipher~, aad~), plain.to_owned())
      assert_true(
        (Some(aead.open(nonce~, cipher~, aad=b"wrong")) catch {
          Tag => None
          e => raise e
        })
        is None,
      )
      assert_true(
        (Some(aead.open(nonce~, cipher=packet[3:n + 19], aad~)) catch {
          Tag => None
          e => raise e
        })
        is None,
      )
      assert_eq(aead.open(nonce~, cipher~, aad~), plain.to_owned())
      assert_eq(accelerated.mask(packet[4:20]), keys.mask(packet[4:20]))
      if n >= 2 {
        let wire = keys.seal(header[:], plain, number=1L)
        assert_eq(accelerated.seal(header[:], plain, number=1L), wire)
        assert_eq(
          accelerated.open(wire[:], largest=0L, at=1),
          Some((plain.to_owned(), 1L)),
        )
      }
    }
  }
}

///|
test "native packet primitive actually executes and wipes a rejected message" {
  guard packet_cipher_available() else { return }
  let ctx = new_packet_contexts()
  assert_true(packet_contexts_ready(ctx))
  let key = Bytes::make(32, 7)
  let msg = b"data-payload!"
  let nonce = b"aa0123456789ab"
  let aad = b"xxheader"
  let ct = FixedArray::make(23, b'\x00')
  let mask = FixedArray::make(5, b'\x00')
  let reference = @crypto.chacha_poly(key)
  for at in [0, 1, 2] {
    let plain = msg[5:12]
    let expected = reference.seal(nonce=nonce[at:at + 12], plain~, aad=aad[2:])
    assert_eq(
      packet_cipher(ctx, true, key, nonce, at, aad, 2, 6, msg, 5, 7, ct),
      1,
    )
    assert_eq(Bytes::from_array(ct[:]), expected)
    assert_true(packet_mask(ctx, key, expected, 3, mask))
    assert_eq(
      Bytes::from_array(mask[:]),
      @crypto.chacha_mask(key, expected[3:19]),
    )
    let buf = FixedArray::make(7, b'\xff')
    let wire = b"abc" + expected
    assert_eq(
      packet_cipher(ctx, false, key, nonce, at, aad, 1, 6, wire, 3, 23, buf),
      0,
    )
    assert_eq(Bytes::from_array(buf[:]), Bytes::make(7, 0))
    assert_eq(
      packet_cipher(ctx, false, key, nonce, at, aad, 2, 6, wire, 3, 23, buf),
      1,
    )
    assert_eq(Bytes::from_array(buf[:]), plain.to_owned())
  }
}
