///|
fn so_bytes_to_hex(b : Bytes) -> String {
  let lut = "0123456789abcdef"
  let sb = StringBuilder()
  for i = 0; i < b.length(); i = i + 1 {
    let v = b[i].to_int()
    sb.write_char(lut[(v >> 4) & 0xF].unsafe_to_char())
    sb.write_char(lut[v & 0xF].unsafe_to_char())
  }
  sb.to_string()
}

///|
test "moq-secure-objects: all 3 MSF cipher suites round-trip and reject AAD/ciphertext tampering" {
  let base_key = Bytes::from_array(FixedArray::make(32, b'\x5A'))
  let ns_wire = b"\x01\x04room"
  let tr_name = b"video-hd"
  let imm = b"\x02\x2a"
  let pt = b"secure-object-media-payload"

  let suites : Array[(String, @sframe.CipherSuite)] = [
    ("aes-128-gcm-sha256", Aes128GcmSha256_128),
    ("aes-256-gcm-sha512", Aes256GcmSha512_128),
    ("aes-128-ctr-hmac-sha256-80", Aes128CtrHmacSha256_80),
  ]

  for pair in suites {
    let (name, suite) = pair
    assert_eq(@sframe.secure_objects_suite_from_name(name), Some(suite))
    assert_eq(@sframe.secure_objects_suite_name(suite), Some(name))

    let ctx = @sframe.SecureObjectsContext::new(
      suite,
      base_key[:],
      ns_wire[:],
      tr_name[:],
      42UL,
    )
    let ct = ctx.seal_object(7UL, 3UL, imm[:], pt[:])
    let dec = ctx.open_object(7UL, 3UL, imm[:], ct[:])
    assert_eq(dec, pt)

    // Tampered immutable properties (e.g., relay alters KID) MUST fail authentication.
    let bad_imm : Result[Bytes, @sframe.SFrameError] = Ok(
      ctx.open_object(7UL, 3UL, b"\x02\x2b"[:], ct[:]),
    ) catch {
      e => Err(e)
    }
    assert_true(bad_imm is Err(_))

    // Wrong group_id or object_id MUST fail authentication.
    let bad_grp : Result[Bytes, @sframe.SFrameError] = Ok(
      ctx.open_object(8UL, 3UL, imm[:], ct[:]),
    ) catch {
      e => Err(e)
    }
    assert_true(bad_grp is Err(_))

    // Cross-track replay MUST fail (track_name bound in KDF & AAD).
    let other_track = @sframe.SecureObjectsContext::new(
      suite,
      base_key[:],
      ns_wire[:],
      b"audio"[:],
      42UL,
    )
    let cross : Result[Bytes, @sframe.SFrameError] = Ok(
      other_track.open_object(7UL, 3UL, imm[:], ct[:]),
    ) catch {
      e => Err(e)
    }
    assert_true(cross is Err(_))
  }

  // Reject unsupported SFrame-only suites and short base keys (< 16 bytes).
  assert_eq(
    @sframe.secure_objects_suite_from_name("AES_128_GCM_SHA256_128"),
    None,
  )
  let short_key : Result[@sframe.SecureObjectsContext, @sframe.SFrameError] = Ok(
    @sframe.SecureObjectsContext::new(
      Aes128GcmSha256_128,
      b"short"[:],
      ns_wire[:],
      tr_name[:],
      1UL,
    ),
  ) catch {
    e => Err(e)
  }
  assert_true(short_key is Err(_))
}

///|
test "moq-secure-objects: deterministic cross-language MoonBit <-> WebCrypto golden vectors" {
  let base_key = Bytes::from_array(FixedArray::make(32, b'\x5A'))
  let ns_wire = b"\x01\x04room"
  let tr_name = b"video-hd"
  let imm = b"\x02\x2a"
  let pt = b"hello-secure-objects"

  let ctx128 = @sframe.SecureObjectsContext::new(
    Aes128GcmSha256_128,
    base_key[:],
    ns_wire[:],
    tr_name[:],
    42UL,
  )
  let ct128 = ctx128.seal_object(10UL, 2UL, imm[:], pt[:])
  assert_eq(
    so_bytes_to_hex(ct128),
    "f55fda8d95b48d2ff6514cd8b1f61ef9f32abf3ccb9c93f3a0dfcbcacfe44b895d3f50e8",
  )

  let ctx256 = @sframe.SecureObjectsContext::new(
    Aes256GcmSha512_128,
    base_key[:],
    ns_wire[:],
    tr_name[:],
    42UL,
  )
  let ct256 = ctx256.seal_object(10UL, 2UL, imm[:], pt[:])
  assert_eq(
    so_bytes_to_hex(ct256),
    "f43651f66fcf2ee4728a4726fad17d203b4ec8ed7dce86a69cf6feb753ed7e5320967594",
  )

  let ctx_ctr = @sframe.SecureObjectsContext::new(
    Aes128CtrHmacSha256_80,
    base_key[:],
    ns_wire[:],
    tr_name[:],
    42UL,
  )
  let ct_ctr = ctx_ctr.seal_object(10UL, 2UL, imm[:], pt[:])
  assert_eq(
    so_bytes_to_hex(ct_ctr),
    "600f171dc0e2288630ca1ca27515d9ebe918c58a6bf85c74d9b06af8100f",
  )

  // Duplicate or regressing (group_id, object_id) on the same sender context MUST fail-closed (no AEAD nonce reuse!).
  let dup_nonce : Result[Bytes, @sframe.SFrameError] = Ok(
    ctx128.seal_object(10UL, 2UL, imm[:], pt[:]),
  ) catch {
    e => Err(e)
  }
  assert_true(dup_nonce is Err(_))
  let reg_nonce : Result[Bytes, @sframe.SFrameError] = Ok(
    ctx128.seal_object(9UL, 99UL, imm[:], pt[:]),
  ) catch {
    e => Err(e)
  }
  assert_true(reg_nonce is Err(_))
  // Advancing object_id or group_id succeeds.
  assert_eq(
    ctx128.seal_object(10UL, 3UL, imm[:], pt[:]).length(),
    pt.length() + 16,
  )
}
