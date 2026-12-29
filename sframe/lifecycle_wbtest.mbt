///|
fn frame_error(action : () -> Unit raise SFrameError) -> SFrameError raise {
  action() catch {
    err => return err
  }
  fail("expected frame operation to fail")
}

///|
test "packet header bounds and unknown suites report their own errors" {
  for raw in [b"", b"\xff", b"\x88\x01"] {
    assert_true(
      frame_error(() => ignore(decode_header(raw[:]))) is TruncatedHeader(_),
    )
  }
  assert_true(
    frame_error(() => ignore(CipherSuite::from_id(0xffff)))
    is UnsupportedCipherSuite(0xffff),
  )
  assert_false(constant_time_eq(b"a"[:], b"aa"[:]))
  let suite = CipherSuite::Aes128GcmSha256_128
  let short = b"abc"[:]
  assert_true(
    frame_error(() => ignore(FrameCipher::new(suite, short)))
    is InvalidKeyUsage(_),
  )
  let frame = FrameCipher::new(suite, Bytes::make(suite.nk(), 1)[:])
  assert_true(
    frame_error(() => ignore(frame.seal(short, short, short)))
    is InvalidKeyUsage(_),
  )
  assert_true(
    frame_error(() => ignore(frame.open(short, short, short)))
    is InvalidKeyUsage(_),
  )
  assert_true(
    frame_error(() => ignore(frame.open(Bytes::make(12, 0)[:], short, short)))
    is AuthenticationFailed,
  )
}

///|
test "authenticated sequence window retains out-of-order packets across word and window boundaries" {
  let w = ReplayWindow128::new()
  for ctr in [1UL, 65UL, 64UL, 66UL] {
    assert_false(w.is_duplicate_or_too_old(ctr))
    w.commit_authenticated(ctr)
  }
  for ctr in [1UL, 64UL, 65UL, 66UL] {
    assert_true(w.is_duplicate_or_too_old(ctr))
  }
  assert_false(w.is_duplicate_or_too_old(2UL))
  w.commit_authenticated(194UL)
  assert_true(w.is_duplicate_or_too_old(66UL))
  assert_false(w.is_duplicate_or_too_old(67UL))
  w.commit_authenticated(66UL)
  assert_eq(w.max_ctr, 194UL)
  assert_eq(w.hi_mask, 0UL)
  assert_eq(w.lo_mask, 1UL)
}

///|
test "last frame counter can be sent once with either counter API and key removal takes effect immediately" {
  let suite = CipherSuite::Aes128GcmSha256_128
  let secret = Bytes::make(32, 1)
  let end = 0xffffffffffffffffUL
  let tx = SFrameContext::new(suite)
  let rx = SFrameContext::new(suite)
  assert_eq(tx.cipher_suite(), suite)
  for kid in [1UL, 2UL] {
    tx.add_send_key(kid, secret[:])
    rx.add_recv_key(kid, secret[:])
    assert_true(
      frame_error(() => rx.add_send_key(kid, secret[:])) is InvalidKeyUsage(_),
    )
    let last = if kid == 1UL {
      let prev = tx.protect_with_ctr(kid, end - 1UL, b"first"[:])
      assert_eq(rx.unprotect(prev[:]), (kid, end - 1UL, b"first"))
      tx.protect(kid, b"last"[:])
    } else {
      tx.protect_with_ctr(kid, end, b"last"[:])
    }
    assert_eq(rx.unprotect(last[:]), (kid, end, b"last"))
    assert_true(
      frame_error(() => ignore(tx.protect(kid, b""[:]))) is CounterExhausted,
    )
    assert_true(
      frame_error(() => ignore(tx.protect_with_ctr(kid, end, b""[:])))
      is CounterExhausted,
    )
    tx.remove_key(kid)
    rx.remove_key(kid)
    assert_eq(frame_error(() => ignore(rx.unprotect(last[:]))), MissingKey(kid))
    assert_eq(
      frame_error(() => ignore(tx.protect(kid, b""[:]))),
      MissingKey(kid),
    )
  }
}

///|
test "room and publisher identities round-trip UTF-8 and counter exhaustion is terminal" {
  let secret = Bytes::make(32, 7)
  let room = RoomSFrameKeyring::from_raw_secret("Café 🎤", secret[:])
  let receiver = RoomSFrameKeyring::from_raw_secret("Café 🎤", secret[:])
  assert_eq(str_to_utf8("é🎤"), b"\xc3\xa9\xf0\x9f\x8e\xa4")
  assert_eq(room.cipher_suite(), receiver.cipher_suite())
  let sender = room.create_stream_encryptor("主播", "audio", 12UL)
  assert_eq(sender.kid(), 12UL)
  sender.entry.next_ctr = 0xffffffffffffffffUL
  let frame = sender.encrypt_frame(b"voice"[:], 1UL, 2UL, false)
  assert_eq(
    receiver.decrypt_frame(frame[:], "主播", "audio", 1UL, 2UL, false),
    b"voice",
  )
  assert_true(
    frame_error(() => ignore(sender.encrypt_frame(b"voice"[:], 1UL, 3UL, false)))
    is CounterExhausted,
  )
}

///|
test "invalid room arguments and exhausted epochs leave current and grace epochs unchanged" {
  let secret = Bytes::make(32, 1)
  assert_true(
    frame_error(() => ignore(RoomSFrameKeyring::from_passphrase("room", "")))
    is InvalidKeyUsage(_),
  )
  assert_true(
    frame_error(() => ignore(RoomSFrameKeyring::from_raw_secret("", secret[:])))
    is InvalidKeyUsage(_),
  )
  assert_true(
    frame_error(() => {
      ignore(RoomSFrameKeyring::from_raw_secret("room", secret[:31]))
    })
    is InvalidKeyUsage(_),
  )
  let room = RoomSFrameKeyring::from_raw_secret(
    "room",
    secret[:],
    epoch=0xfffffffeU,
  )
  assert_true(
    frame_error(() => ignore(room.create_stream_encryptor("", "video", 1UL)))
    is InvalidKeyUsage(_),
  )
  assert_eq(
    room.rotate_ratchet(now_ms=0xfffffffffffffffeUL, grace_ms=5UL),
    0xffffffffU,
  )
  assert_true(room.prev is Some((_, 0xffffffffffffffffUL)))
  assert_true(
    frame_error(() => ignore(room.rotate_raw_secret(secret[:])))
    is InvalidKeyUsage(_),
  )
  assert_true(
    frame_error(() => ignore(room.rotate_ratchet())) is InvalidKeyUsage(_),
  )
  assert_true(
    frame_error(() => ignore(room.rotate_passphrase("next")))
    is InvalidKeyUsage(_),
  )
  assert_eq(room.current_epoch(), 0xffffffffU)
  assert_true(room.has_previous_epoch())
}

///|
test "secure object context validates the suite, salt size and object number range" {
  let key = Bytes::make(32, 7)
  let ns = b"\x01\x01n"[:]
  let name = b"v"[:]
  let suite = CipherSuite::Aes256GcmSha512_128
  let ctx = SecureObjectsContext::new(suite, key[:], ns, name, 4UL)
  assert_eq(ctx.kid(), 4UL)
  assert_eq(ctx.suite(), suite)
  assert_true(
    frame_error(() => {
      ignore(
        derive_secure_object_keys(Aes256CtrHmacSha512_32, key[:], ns, name, 1UL),
      )
    })
    is UnsupportedCipherSuite(_),
  )
  assert_true(
    frame_error(() => ignore(form_secure_object_nonce(key[:11], 0UL, 0UL)))
    is InvalidKeyUsage(_),
  )
  assert_true(
    frame_error(() => {
      ignore(form_secure_object_nonce(key[:12], 0UL, 0x100000000UL))
    })
    is InvalidKeyUsage(_),
  )
  assert_eq(form_secure_object_nonce(key[:12], 0UL, 0xffffffffUL).length(), 12)
}
