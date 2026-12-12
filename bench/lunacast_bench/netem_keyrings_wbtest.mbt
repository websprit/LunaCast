///|
test "netem receivers share the test epoch but verify and reject replays independently" {
  let (sender, receivers) = netem_keyrings(100, true)
  guard sender is Some(tx) else { fail("missing publisher keyring") }
  let encoder = tx.create_stream_encryptor("pub", "video", 101UL)
  let frame = encoder.encrypt_frame(b"payload"[:], 1UL, 0UL, true)
  assert_eq(receivers.length(), 100)
  for receiver in receivers {
    guard receiver is Some(rx) else { fail("missing subscriber keyring") }
    assert_eq(rx.fingerprint_hex(), tx.fingerprint_hex())
    let wrong = Ok(rx.decrypt_frame(frame[:], "pub", "video", 2UL, 0UL, true)) catch {
      err => Err(err)
    }
    assert_true(wrong is Err(@sframe.AuthenticationFailed))
    let plain = rx.decrypt_frame(frame[:], "pub", "video", 1UL, 0UL, true)
    assert_eq(plain, b"payload")
    let replay = Ok(rx.decrypt_frame(frame[:], "pub", "video", 1UL, 0UL, true)) catch {
      err => Err(err)
    }
    assert_true(replay is Err(@sframe.ReplayDetected(0UL)))
  }
}

///|
test "netem plaintext mode does not provision keys" {
  let (sender, receivers) = netem_keyrings(2, false)
  assert_true(sender is None)
  assert_true(receivers is [None, None])
}
