///|
/// Deterministic RFC 9605 + RFC 10079 SFrame conformance, anti-replay boundary &
/// multi-publisher bucket isolation tests (runs identically on Native and Wasm-GC).

///|
test "sframe_all_eight_cipher_suites_roundtrip_and_aad_binding" {
  let suites : Array[@sframe.CipherSuite] = [
    @sframe.Aes128CtrHmacSha256_80,
    @sframe.Aes128CtrHmacSha256_64,
    @sframe.Aes128CtrHmacSha256_32,
    @sframe.Aes128GcmSha256_128,
    @sframe.Aes256GcmSha512_128,
    @sframe.Aes256CtrHmacSha512_80,
    @sframe.Aes256CtrHmacSha512_64,
    @sframe.Aes256CtrHmacSha512_32,
  ]
  for i = 0; i < suites.length(); i = i + 1 {
    let suite = suites[i]
    let id = suite.to_id()
    assert_eq(try! @sframe.CipherSuite::from_id(id), suite)
    assert_true(!suite.iana_name().is_empty())

    let base_key = Bytes::make(suite.nk(), (i + 17).to_byte())
    let tx = @sframe.SFrameContext::new(suite)
    let rx = @sframe.SFrameContext::new(suite)
    let kid = (i + 1).to_uint64()
    try! tx.add_send_key(kid, base_key[:])
    try! rx.add_recv_key(kid, base_key[:])

    let aad = @sframe.build_frame_metadata(
      "suite-room", "alice", "video", 10UL, 0UL, true,
    )
    let pt = b"rfc9605-rfc10079-conformance-payload"
    let wire = try! tx.protect(kid, pt[:], metadata=aad[:])
    let (rkid, rctr, dec) = try! rx.unprotect(wire[:], metadata=aad[:])
    assert_eq(rkid, kid)
    assert_eq(rctr, 0UL)
    assert_eq(dec, pt)

    // Mismatched AAD metadata MUST fail authentication cleanly.
    let bad_aad = @sframe.build_frame_metadata(
      "suite-room", "alice", "video", 10UL, 0UL, false,
    )
    let wire2 = try! tx.protect(kid, pt[:], metadata=aad[:])
    assert_true(
      (Some(rx.unprotect(wire2[:], metadata=bad_aad[:])) catch { _ => None })
      is None,
    )
  }
}

///|
test "sframe_anti_replay_128_window_boundaries_and_forged_ctr_isolation" {
  let suite = @sframe.Aes128GcmSha256_128
  let key = Bytes::make(suite.nk(), b'\x42')
  let tx = @sframe.SFrameContext::new(suite, anti_replay=true)
  let rx = @sframe.SFrameContext::new(suite, anti_replay=true)
  try! tx.add_send_key(3UL, key[:])
  try! rx.add_recv_key(3UL, key[:])

  let aad = b"replay-aad"[:]
  let f0 = try! tx.protect_with_ctr(3UL, 0UL, b"frame-0"[:], metadata=aad)
  let f127 = try! tx.protect_with_ctr(3UL, 127UL, b"frame-127"[:], metadata=aad)
  let f128 = try! tx.protect_with_ctr(3UL, 128UL, b"frame-128"[:], metadata=aad)

  // Forged huge counter frame (bad auth tag) MUST NOT advance the anti-replay window!
  let forged_src = try! tx.protect_with_ctr(
    3UL,
    1_000_000UL,
    b"forged"[:],
    metadata=aad,
  )
  let forged_arr : FixedArray[Byte] = FixedArray::make(
    forged_src.length(),
    b'\x00',
  )
  for i = 0; i < forged_src.length(); i = i + 1 {
    forged_arr[i] = forged_src[i]
  }
  forged_arr[forged_src.length() - 1] = forged_arr[forged_src.length() - 1] ^
    b'\xFF'
  let forged = Bytes::from_array(forged_arr)
  assert_true(
    (Some(rx.unprotect(forged[:], metadata=aad)) catch { _ => None }) is None,
  )

  // Out-of-order `127 -> 0` is inside the 128-frame window -> MUST succeed.
  let (_, c127, p127) = try! rx.unprotect(f127[:], metadata=aad)
  assert_eq(c127, 127UL)
  assert_eq(p127, b"frame-127")
  let (_, c0, p0) = try! rx.unprotect(f0[:], metadata=aad)
  assert_eq(c0, 0UL)
  assert_eq(p0, b"frame-0")

  // Duplicate `ctr = 0` MUST be rejected with ReplayDetected.
  assert_true(
    (Some(rx.unprotect(f0[:], metadata=aad)) catch { _ => None }) is None,
  )

  // Advance to `ctr = 128`: `ctr = 0` is now outside the 128-frame window (`128 - 0 == 128`).
  let (_, c128, _) = try! rx.unprotect(f128[:], metadata=aad)
  assert_eq(c128, 128UL)

  // Fresh receiver receiving `128 -> 0` directly MUST reject `0` as too old (`diff == 128`).
  let rx2 = @sframe.SFrameContext::new(suite, anti_replay=true)
  try! rx2.add_recv_key(3UL, key[:])
  ignore(try! rx2.unprotect(f128[:], metadata=aad))
  assert_true(
    (Some(rx2.unprotect(f0[:], metadata=aad)) catch { _ => None }) is None,
  )
}

///|
test "sframe_room_keyring_bucket_isolation_and_64_publisher_cap" {
  let alice_kr = try! @sframe.RoomSFrameKeyring::from_passphrase(
    "iso-room", "shared-pass-123",
  )
  let bob_kr = try! @sframe.RoomSFrameKeyring::from_passphrase(
    "iso-room", "shared-pass-123",
  )
  let mallory_kr = try! @sframe.RoomSFrameKeyring::from_passphrase(
    "iso-room", "shared-pass-123",
  )

  let alice_enc = try! alice_kr.create_stream_encryptor("alice", "video", 10UL)
  let alice_wire0 = try! alice_enc.encrypt_frame(b"alice-kf"[:], 1UL, 0UL, true)
  let dec0 = try! bob_kr.decrypt_frame(
    alice_wire0[:],
    "alice",
    "video",
    1UL,
    0UL,
    true,
  )
  assert_eq(dec0, b"alice-kf")

  // Mallory rotates 24 distinct valid KIDs (3x her 8-KID per-publisher cap):
  // Alice's verified bucket & anti-replay state MUST remain intact!
  for mkid = 100UL; mkid < 124UL; mkid = mkid + 1UL {
    let menc = try! mallory_kr.create_stream_encryptor("mallory", "video", mkid)
    let mwire = try! menc.encrypt_frame(b"m"[:], mkid, 0UL, true)
    ignore(
      try! bob_kr.decrypt_frame(mwire[:], "mallory", "video", mkid, 0UL, true),
    )
  }
  // Replaying Alice's frame 0 MUST STILL be rejected after Mallory's KID churn.
  assert_true(
    (Some(
      bob_kr.decrypt_frame(alice_wire0[:], "alice", "video", 1UL, 0UL, true),
    ) catch {
      _ => None
    })
    is None,
  )

  // Verify bounded 64-publisher bucket cap accepts 66 distinct publishers without panic.
  for pid = 0; pid < 66; pid = pid + 1 {
    let uid = "peer-\{pid}"
    let enc = try! alice_kr.create_stream_encryptor(uid, "audio", 1UL)
    let w = try! enc.encrypt_frame(b"pcm"[:], 1UL, 0UL, true)
    let pt = try! bob_kr.decrypt_frame(w[:], uid, "audio", 1UL, 0UL, true)
    assert_eq(pt, b"pcm")
  }
}

///|
test "sframe_room_keyring_epoch_ratchet_pcs_and_flat_grace_window" {
  let alice = try! @sframe.RoomSFrameKeyring::from_passphrase(
    "epoch-room", "pass-v0",
  )
  let bob = try! @sframe.RoomSFrameKeyring::from_passphrase(
    "epoch-room", "pass-v0",
  )
  assert_eq(alice.current_epoch(), 0U)
  assert_eq(alice.fingerprint_hex(), bob.fingerprint_hex())
  let fp0 = alice.fingerprint_hex()

  // Encrypt two frames under epoch 0.
  let enc0 = try! alice.create_stream_encryptor("alice", "video", 10UL)
  assert_eq(enc0.epoch(), 0U)
  let e0_f0 = try! enc0.encrypt_frame(b"epoch0-frame0"[:], 1UL, 0UL, true)
  let e0_f1 = try! enc0.encrypt_frame(b"epoch0-frame1"[:], 1UL, 1UL, false)

  // Bob receives e0_f0 before rotation.
  assert_eq(
    try! bob.decrypt_frame(
      e0_f0[:],
      "alice",
      "video",
      1UL,
      0UL,
      true,
      now_ms=1000UL,
    ),
    b"epoch0-frame0",
  )

  // Path A: Both sides ratchet 1 step (0 -> 1) with 5,000 ms grace window at t = 2,000 ms.
  assert_eq(
    try! alice.rotate_ratchet(steps=1U, now_ms=2000UL, grace_ms=5000UL),
    1U,
  )
  assert_eq(
    try! bob.rotate_ratchet(steps=1U, now_ms=2000UL, grace_ms=5000UL),
    1U,
  )
  assert_eq(alice.fingerprint_hex(), bob.fingerprint_hex())
  assert_true(alice.fingerprint_hex() != fp0)
  assert_true(bob.has_previous_epoch())

  // Delayed epoch-0 frame `e0_f1` MUST still decrypt inside grace window (`now_ms = 6,500 <= 7,000`).
  assert_eq(
    try! bob.decrypt_frame(
      e0_f1[:],
      "alice",
      "video",
      1UL,
      1UL,
      false,
      now_ms=6500UL,
    ),
    b"epoch0-frame1",
  )

  // New epoch-1 stream decrypts cleanly under active slot.
  let enc1 = try! alice.create_stream_encryptor("alice", "video", 20UL)
  assert_eq(enc1.epoch(), 1U)
  let e1_f0 = try! enc1.encrypt_frame(b"epoch1-frame0"[:], 2UL, 0UL, true)
  assert_eq(
    try! bob.decrypt_frame(
      e1_f0[:],
      "alice",
      "video",
      2UL,
      0UL,
      true,
      now_ms=6500UL,
    ),
    b"epoch1-frame0",
  )

  // After grace window expires (`now_ms = 7,001 > 7,000`), epoch-0 frame is rejected AND prev slot is erased!
  let e0_f2 = try! enc0.encrypt_frame(b"epoch0-late"[:], 1UL, 2UL, false)
  assert_true(
    (Some(
      bob.decrypt_frame(
        e0_f2[:],
        "alice",
        "video",
        1UL,
        2UL,
        false,
        now_ms=7001UL,
      ),
    ) catch {
      _ => None
    })
    is None,
  )
  assert_false(bob.has_previous_epoch())

  // Multi-step ratchet boundary: steps = 0 and steps = 65 MUST be rejected; steps = 3 works.
  assert_true(
    (Some(alice.rotate_ratchet(steps=0U, now_ms=8000UL)) catch { _ => None })
    is None,
  )
  assert_true(
    (Some(alice.rotate_ratchet(steps=65U, now_ms=8000UL)) catch { _ => None })
    is None,
  )
  assert_eq(
    try! alice.rotate_ratchet(steps=3U, now_ms=8000UL, grace_ms=0UL),
    4U,
  )
  // grace_ms == 0 MUST drop previous epoch immediately (no grace even at same millisecond).
  assert_false(alice.has_previous_epoch())
  assert_eq(try! bob.rotate_ratchet(steps=3U, now_ms=8000UL, grace_ms=0UL), 4U)
  assert_eq(alice.fingerprint_hex(), bob.fingerprint_hex())

  // Path B (Passphrase): Post-compromise rotation to epoch 5 matches a fresh joiner at epoch 5.
  assert_eq(
    try! alice.rotate_passphrase(
      "post-kick-pass",
      now_ms=9000UL,
      grace_ms=10_000UL,
    ),
    5U,
  )
  let fresh_e5 = try! @sframe.RoomSFrameKeyring::from_passphrase(
    "epoch-room",
    "post-kick-pass",
    epoch=5U,
  )
  assert_eq(alice.fingerprint_hex(), fresh_e5.fingerprint_hex())
  let enc5 = try! alice.create_stream_encryptor("alice", "audio", 50UL)
  let e5_w = try! enc5.encrypt_frame(b"pcs-audio"[:], 5UL, 0UL, true)
  assert_eq(
    try! fresh_e5.decrypt_frame(
      e5_w[:],
      "alice",
      "audio",
      5UL,
      0UL,
      true,
      now_ms=9100UL,
    ),
    b"pcs-audio",
  )
  // Kicked participant stuck at epoch 4 CANNOT decrypt epoch 5.
  assert_true(
    (Some(
      bob.decrypt_frame(
        e5_w[:],
        "alice",
        "audio",
        5UL,
        0UL,
        true,
        now_ms=9100UL,
      ),
    ) catch {
      _ => None
    })
    is None,
  )

  // Path B (Raw 32B secret): External MLS/KMS secret rotation to epoch 6 matches `from_raw_secret`.
  let raw_secret = Bytes::make(32, b'\xA7')
  assert_true(
    (Some(alice.rotate_raw_secret(b"short"[:], now_ms=10_000UL)) catch {
      _ => None
    })
    is None,
  )
  assert_eq(
    try! alice.rotate_raw_secret(
      raw_secret[:],
      now_ms=10_000UL,
      grace_ms=5000UL,
    ),
    6U,
  )
  let mls_peer = try! @sframe.RoomSFrameKeyring::from_raw_secret(
    "epoch-room",
    raw_secret[:],
    epoch=6U,
  )
  assert_eq(alice.fingerprint_hex(), mls_peer.fingerprint_hex())
  let enc6 = try! alice.create_stream_encryptor("alice", "video", 60UL)
  let e6_w = try! enc6.encrypt_frame(b"mls-frame"[:], 6UL, 0UL, true)
  assert_eq(
    try! mls_peer.decrypt_frame(
      e6_w[:],
      "alice",
      "video",
      6UL,
      0UL,
      true,
      now_ms=10_100UL,
    ),
    b"mls-frame",
  )

  // Explicit `drop_previous_epoch` clears prev slot immediately.
  assert_true(alice.has_previous_epoch())
  alice.drop_previous_epoch()
  assert_false(alice.has_previous_epoch())
}

///|
fn bytes_to_hex_test(b : BytesView) -> String {
  let digits = b"0123456789abcdef"
  let sb = StringBuilder(capacity=b.length() * 2)
  for i = 0; i < b.length(); i = i + 1 {
    let v = b[i].to_int()
    sb.write_char(Int32::unsafe_to_char(digits[(v >> 4) & 0x0F].to_int()))
    sb.write_char(Int32::unsafe_to_char(digits[v & 0x0F].to_int()))
  }
  sb.to_string()
}

///|
test "sframe_cross_language_moonbit_webcrypto_epoch_vectors" {
  // Golden vectors independently verified by `scripts/test_sframe_webcrypto.mjs` (WebCrypto).
  let kr = try! @sframe.RoomSFrameKeyring::from_passphrase(
    "standup", "correct-horse-battery-staple",
  )
  assert_eq(kr.fingerprint_hex(), "57e629d0")

  // Epoch 1 via 1-step forward-secrecy ratchet.
  assert_eq(
    try! kr.rotate_ratchet(steps=1U, now_ms=1000UL, grace_ms=5000UL),
    1U,
  )
  assert_eq(kr.fingerprint_hex(), "d4a5c411")
  let enc1 = try! kr.create_stream_encryptor("alice", "video", 0x11223344UL)
  let w1 = try! enc1.encrypt_frame(b"ratchet-e1-frame"[:], 20UL, 0UL, true)
  assert_eq(
    bytes_to_hex_test(w1[:]),
    "b01122334461590c399bb883205fca73f01e8bfc7592fbad15d23d5dc4464a423127e802b0",
  )

  // Epoch 3 via 2-step ratchet with grace_ms = 0.
  assert_eq(try! kr.rotate_ratchet(steps=2U, now_ms=2000UL, grace_ms=0UL), 3U)
  assert_false(kr.has_previous_epoch())
  assert_eq(kr.fingerprint_hex(), "b4008e4a")
  let enc3 = try! kr.create_stream_encryptor("alice", "audio", 0x22334455UL)
  let w3 = try! enc3.encrypt_frame(b"ratchet-e3-audio"[:], 30UL, 0UL, true)
  assert_eq(
    bytes_to_hex_test(w3[:]),
    "b022334455f8b13692db5d1612324b180bd8089caaf0d8046df98322ed66ae6571fbe7de7b",
  )

  // Epoch 4 via post-compromise new passphrase.
  assert_eq(
    try! kr.rotate_passphrase(
      "post-kick-pass-2026",
      now_ms=3000UL,
      grace_ms=5000UL,
    ),
    4U,
  )
  assert_eq(kr.fingerprint_hex(), "30e30ece")
  let enc4 = try! kr.create_stream_encryptor("alice", "video", 0x33445566UL)
  let w4 = try! enc4.encrypt_frame(b"pcs-e4-frame"[:], 40UL, 0UL, true)
  assert_eq(
    bytes_to_hex_test(w4[:]),
    "b033445566f6d49f3517f7e33086cfb9181e6fa30fda64f46c1d2e7ad554af1c9c",
  )

  // Epoch 5 via external 32-byte raw secret.
  let raw = Bytes::make(32, b'\xA7')
  assert_eq(
    try! kr.rotate_raw_secret(raw[:], now_ms=4000UL, grace_ms=5000UL),
    5U,
  )
  assert_eq(kr.fingerprint_hex(), "8051afd2")
  let enc5 = try! kr.create_stream_encryptor("alice", "video", 0x44556677UL)
  let w5 = try! enc5.encrypt_frame(b"raw-e5-frame"[:], 50UL, 0UL, true)
  assert_eq(
    bytes_to_hex_test(w5[:]),
    "b0445566776f02bd8854af213d0a65a67be99498d49642736f01e7bf4549514b4c",
  )
}
