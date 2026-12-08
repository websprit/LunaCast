///|
/// RFC 9605 (SFrame 1.0) & RFC 10079 Official Test Vectors & Adversarial Unit Tests (`sframe_test.mbt`).

///|
fn hex_nibble(ch : Int32) -> Int32 {
  if ch >= '0'.to_int() && ch <= '9'.to_int() {
    ch - '0'.to_int()
  } else if ch >= 'a'.to_int() && ch <= 'f'.to_int() {
    ch - 'a'.to_int() + 10
  } else if ch >= 'A'.to_int() && ch <= 'F'.to_int() {
    ch - 'A'.to_int() + 10
  } else {
    -1
  }
}

///|
fn unhex(s : String) -> Bytes {
  let clean : Array[Int32] = []
  for ch in s {
    let v = hex_nibble(ch.to_int())
    if v >= 0 {
      clean.push(v)
    }
  }
  let n = clean.length() / 2
  let buf = Buffer(capacity=n)
  for i = 0; i < n; i = i + 1 {
    buf.write_byte(((clean[i * 2] << 4) | clean[i * 2 + 1]).to_byte())
  }
  buf.to_bytes()
}

///|
fn to_hex(b : BytesView) -> String {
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
test "RFC 9605 Appendix C.1: all 289 official header encoding/decoding vectors" {
  let boundary_vals : Array[UInt64] = [
    0x0000000000000000UL, 0x0000000000000001UL, 0x00000000000000ffUL, 0x0000000000000100UL,
    0x000000000000ffffUL, 0x0000000000010000UL, 0x0000000000ffffffUL, 0x0000000001000000UL,
    0x00000000ffffffffUL, 0x0000000100000000UL, 0x000000ffffffffffUL, 0x0000010000000000UL,
    0x0000ffffffffffffUL, 0x0001000000000000UL, 0x00ffffffffffffffUL, 0x0100000000000000UL,
    0xffffffffffffffffUL,
  ]
  let expected_headers : Array[String] = [
    "00", "01", "08ff", "090100", "09ffff", "0a010000", "0affffff", "0b01000000",
    "0bffffffff", "0c0100000000", "0cffffffffff", "0d010000000000", "0dffffffffffff",
    "0e01000000000000", "0effffffffffffff", "0f0100000000000000", "0fffffffffffffffff",
    "10", "11", "18ff", "190100", "19ffff", "1a010000", "1affffff", "1b01000000",
    "1bffffffff", "1c0100000000", "1cffffffffff", "1d010000000000", "1dffffffffffff",
    "1e01000000000000", "1effffffffffffff", "1f0100000000000000", "1fffffffffffffffff",
    "80ff", "81ff", "88ffff", "89ff0100", "89ffffff", "8aff010000", "8affffffff",
    "8bff01000000", "8bffffffffff", "8cff0100000000", "8cffffffffffff", "8dff010000000000",
    "8dffffffffffffff", "8eff01000000000000", "8effffffffffffffff", "8fff0100000000000000",
    "8fffffffffffffffffff", "900100", "910100", "980100ff", "9901000100", "990100ffff",
    "9a0100010000", "9a0100ffffff", "9b010001000000", "9b0100ffffffff", "9c01000100000000",
    "9c0100ffffffffff", "9d0100010000000000", "9d0100ffffffffffff", "9e010001000000000000",
    "9e0100ffffffffffffff", "9f01000100000000000000", "9f0100ffffffffffffffff", "90ffff",
    "91ffff", "98ffffff", "99ffff0100", "99ffffffff", "9affff010000", "9affffffffff",
    "9bffff01000000", "9bffffffffffff", "9cffff0100000000", "9cffffffffffffff", "9dffff010000000000",
    "9dffffffffffffffff", "9effff01000000000000", "9effffffffffffffffff", "9fffff0100000000000000",
    "9fffffffffffffffffffff", "a0010000", "a1010000", "a8010000ff", "a90100000100",
    "a9010000ffff", "aa010000010000", "aa010000ffffff", "ab01000001000000", "ab010000ffffffff",
    "ac0100000100000000", "ac010000ffffffffff", "ad010000010000000000", "ad010000ffffffffffff",
    "ae01000001000000000000", "ae010000ffffffffffffff", "af0100000100000000000000",
    "af010000ffffffffffffffff", "a0ffffff", "a1ffffff", "a8ffffffff", "a9ffffff0100",
    "a9ffffffffff", "aaffffff010000", "aaffffffffffff", "abffffff01000000", "abffffffffffffff",
    "acffffff0100000000", "acffffffffffffffff", "adffffff010000000000", "adffffffffffffffffff",
    "aeffffff01000000000000", "aeffffffffffffffffffff", "afffffff0100000000000000",
    "afffffffffffffffffffffff", "b001000000", "b101000000", "b801000000ff", "b9010000000100",
    "b901000000ffff", "ba01000000010000", "ba01000000ffffff", "bb0100000001000000",
    "bb01000000ffffffff", "bc010000000100000000", "bc01000000ffffffffff", "bd01000000010000000000",
    "bd01000000ffffffffffff", "be0100000001000000000000", "be01000000ffffffffffffff",
    "bf010000000100000000000000", "bf01000000ffffffffffffffff", "b0ffffffff", "b1ffffffff",
    "b8ffffffffff", "b9ffffffff0100", "b9ffffffffffff", "baffffffff010000", "baffffffffffffff",
    "bbffffffff01000000", "bbffffffffffffffff", "bcffffffff0100000000", "bcffffffffffffffffff",
    "bdffffffff010000000000", "bdffffffffffffffffffff", "beffffffff01000000000000",
    "beffffffffffffffffffffff", "bfffffffff0100000000000000", "bfffffffffffffffffffffffff",
    "c00100000000", "c10100000000", "c80100000000ff", "c901000000000100", "c90100000000ffff",
    "ca0100000000010000", "ca0100000000ffffff", "cb010000000001000000", "cb0100000000ffffffff",
    "cc01000000000100000000", "cc0100000000ffffffffff", "cd0100000000010000000000",
    "cd0100000000ffffffffffff", "ce010000000001000000000000", "ce0100000000ffffffffffffff",
    "cf01000000000100000000000000", "cf0100000000ffffffffffffffff", "c0ffffffffff",
    "c1ffffffffff", "c8ffffffffffff", "c9ffffffffff0100", "c9ffffffffffffff", "caffffffffff010000",
    "caffffffffffffffff", "cbffffffffff01000000", "cbffffffffffffffffff", "ccffffffffff0100000000",
    "ccffffffffffffffffffff", "cdffffffffff010000000000", "cdffffffffffffffffffffff",
    "ceffffffffff01000000000000", "ceffffffffffffffffffffffff", "cfffffffffff0100000000000000",
    "cfffffffffffffffffffffffffff", "d0010000000000", "d1010000000000", "d8010000000000ff",
    "d90100000000000100", "d9010000000000ffff", "da010000000000010000", "da010000000000ffffff",
    "db01000000000001000000", "db010000000000ffffffff", "dc0100000000000100000000",
    "dc010000000000ffffffffff", "dd010000000000010000000000", "dd010000000000ffffffffffff",
    "de01000000000001000000000000", "de010000000000ffffffffffffff", "df0100000000000100000000000000",
    "df010000000000ffffffffffffffff", "d0ffffffffffff", "d1ffffffffffff", "d8ffffffffffffff",
    "d9ffffffffffff0100", "d9ffffffffffffffff", "daffffffffffff010000", "daffffffffffffffffff",
    "dbffffffffffff01000000", "dbffffffffffffffffffff", "dcffffffffffff0100000000",
    "dcffffffffffffffffffffff", "ddffffffffffff010000000000", "ddffffffffffffffffffffffff",
    "deffffffffffff01000000000000", "deffffffffffffffffffffffffff", "dfffffffffffff0100000000000000",
    "dfffffffffffffffffffffffffffff", "e001000000000000", "e101000000000000", "e801000000000000ff",
    "e9010000000000000100", "e901000000000000ffff", "ea01000000000000010000", "ea01000000000000ffffff",
    "eb0100000000000001000000", "eb01000000000000ffffffff", "ec010000000000000100000000",
    "ec01000000000000ffffffffff", "ed01000000000000010000000000", "ed01000000000000ffffffffffff",
    "ee0100000000000001000000000000", "ee01000000000000ffffffffffffff", "ef010000000000000100000000000000",
    "ef01000000000000ffffffffffffffff", "e0ffffffffffffff", "e1ffffffffffffff", "e8ffffffffffffffff",
    "e9ffffffffffffff0100", "e9ffffffffffffffffff", "eaffffffffffffff010000", "eaffffffffffffffffffff",
    "ebffffffffffffff01000000", "ebffffffffffffffffffffff", "ecffffffffffffff0100000000",
    "ecffffffffffffffffffffffff", "edffffffffffffff010000000000", "edffffffffffffffffffffffffff",
    "eeffffffffffffff01000000000000", "eeffffffffffffffffffffffffffff", "efffffffffffffff0100000000000000",
    "efffffffffffffffffffffffffffffff", "f00100000000000000", "f10100000000000000",
    "f80100000000000000ff", "f901000000000000000100", "f90100000000000000ffff", "fa0100000000000000010000",
    "fa0100000000000000ffffff", "fb010000000000000001000000", "fb0100000000000000ffffffff",
    "fc01000000000000000100000000", "fc0100000000000000ffffffffff", "fd0100000000000000010000000000",
    "fd0100000000000000ffffffffffff", "fe010000000000000001000000000000", "fe0100000000000000ffffffffffffff",
    "ff01000000000000000100000000000000", "ff0100000000000000ffffffffffffffff", "f0ffffffffffffffff",
    "f1ffffffffffffffff", "f8ffffffffffffffffff", "f9ffffffffffffffff0100", "f9ffffffffffffffffffff",
    "faffffffffffffffff010000", "faffffffffffffffffffffff", "fbffffffffffffffff01000000",
    "fbffffffffffffffffffffffff", "fcffffffffffffffff0100000000", "fcffffffffffffffffffffffffff",
    "fdffffffffffffffff010000000000", "fdffffffffffffffffffffffffffff", "feffffffffffffffff01000000000000",
    "feffffffffffffffffffffffffffffff", "ffffffffffffffffff0100000000000000", "ffffffffffffffffffffffffffffffffff",
  ]
  assert_eq(expected_headers.length(), 289)
  let mut idx = 0
  for kid in boundary_vals {
    for ctr in boundary_vals {
      let want_hex = expected_headers[idx]
      let enc = @sframe.encode_header(kid~, ctr~)
      assert_eq(to_hex(enc[:]), want_hex)
      // Decode with trailing payload byte to prove exact consumed byte count.
      let pkt = unhex(want_hex + "aa")
      let (dec, used) = @sframe.decode_header(pkt[:], strict_canonical=true)
      assert_eq(used, enc.length())
      assert_eq(dec.kid, kid)
      assert_eq(dec.ctr, ctr)
      assert_true(dec.is_canonical)
      assert_eq(dec.raw, enc)
      idx = idx + 1
    }
  }
}

///|
test "RFC 9605 Appendix C.2: all 3 official AES-128-CTR + HMAC-SHA256 AEAD vectors" {
  let key = unhex(
    "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f",
  )
  let nonce = unhex("101112131415161718191a1b")
  let aad = unhex("4945544620534672616d65205747")
  let pt = unhex("64726166742d696574662d736672616d652d656e63")
  let vectors : Array[(UInt16, String)] = [
    (0x0001, "6339af04ada1d064688a442b8dc69d5b6bfa40f4bef0583e8081069cc60705"),
    (0x0002, "6339af04ada1d064688a442b8dc69d5b6bfa40f4be6e93b7da076927bb"),
    (0x0003, "6339af04ada1d064688a442b8dc69d5b6bfa40f4be09480509"),
  ]
  for vec in vectors {
    let (suite_id, want_ct_hex) = vec
    let suite = @sframe.CipherSuite::from_id(suite_id)
    let ct = @sframe.aead_seal(suite, key[:], nonce[:], aad[:], pt[:])
    assert_eq(to_hex(ct[:]), want_ct_hex)
    let opened = @sframe.aead_open(suite, key[:], nonce[:], aad[:], ct[:])
    assert_eq(opened, pt)
    // Flip last tag bit -> MUST raise AuthenticationFailed
    let tampered = unhex(want_ct_hex)
    let arr : Array[Byte] = []
    for b in tampered {
      arr.push(b)
    }
    arr[arr.length() - 1] = arr[arr.length() - 1] ^ b'\x01'
    let bad = Bytes::from_array(arr)
    let mut rejected = false
    let _ = @sframe.aead_open(suite, key[:], nonce[:], aad[:], bad[:]) catch {
      @sframe.AuthenticationFailed => {
        rejected = true
        b""
      }
      _ => fail("unexpected error")
    }
    assert_true(rejected)
  }
}

///|
test "RFC 9605 Appendix C.3: all 5 official SFrame end-to-end key derivation & encryption vectors" {
  let kid = 0x0123UL
  let ctr = 0x4567UL
  let base_key = unhex("000102030405060708090a0b0c0d0e0f")
  let metadata = unhex("4945544620534672616d65205747")
  let pt = unhex("64726166742d696574662d736672616d652d656e63")
  let cases : Array[
    (UInt16, String, String, String, String, String, String, String),
  ] = [
    (
      0x0001, "534672616d6520312e3020536563726574206b65792000000000000001230001",
      "534672616d6520312e30205365637265742073616c742000000000000001230001", "d926952ca8b7ec4a95941d1ada3a5203ceff8cceee34f574d23909eb314c40c0",
      "3f7d9a7c83ae8e1c8a11ae695ab59314b367e359fadac7b9c46b2bc6f81f46e16b96f0811868d59402b7e870102720b3",
      "50b29329a04dc0f184ac3168", "50b29329a04dc0f184ac740f", "9901234567449408b6f490086165b9d6f62b24ae1a59a56486b4ae8ed036b88912e24f11",
    ),
    (
      0x0002, "534672616d6520312e3020536563726574206b65792000000000000001230002",
      "534672616d6520312e30205365637265742073616c742000000000000001230002", "d926952ca8b7ec4a95941d1ada3a5203ceff8cceee34f574d23909eb314c40c0",
      "e2ec5c797540310483b16bf6e7a570d2a27d192fe869c7ccd8584a8d9dab91549fbe553f5113461ec6aa83bf3865553e",
      "e68ac8dd3d02fbcd368c5577", "e68ac8dd3d02fbcd368c1010", "99012345673f31438db4d09434e43afa0f8a2f00867a2be085046a9f5cb4f101d607",
    ),
    (
      0x0003, "534672616d6520312e3020536563726574206b65792000000000000001230003",
      "534672616d6520312e30205365637265742073616c742000000000000001230003", "d926952ca8b7ec4a95941d1ada3a5203ceff8cceee34f574d23909eb314c40c0",
      "2c5703089cbb8c583475e4fc461d97d18809df79b6d550f78eb6d50ffa80d89211d57909934f46f5405e38cd583c69fe",
      "38c16e4f5159700c00c7f350", "38c16e4f5159700c00c7b637", "990123456717fc8af28a5a695afcfc6c8df6358a17e26b2fcb3bae32e443",
    ),
    (
      0x0004, "534672616d6520312e3020536563726574206b65792000000000000001230004",
      "534672616d6520312e30205365637265742073616c742000000000000001230004", "d926952ca8b7ec4a95941d1ada3a5203ceff8cceee34f574d23909eb314c40c0",
      "d34f547f4ca4f9a7447006fe7fcbf768", "75234edefe07819026751816", "75234edefe07819026755d71",
      "9901234567b7412c2513a1b66dbb48841bbaf17f598751176ad847681a69c6d0b091c07018ce4adb34eb",
    ),
    (
      0x0005, "534672616d6520312e3020536563726574206b65792000000000000001230005",
      "534672616d6520312e30205365637265742073616c742000000000000001230005", "0fc3ea6de6aac97a35f194cf9bed94d4b5230f1cb45a785c9fe5dce9c188938ab6ba005bc4c0a19181599e9d1bcf7b74aca48b60bf5e254e546d809313e083a3",
      "d3e27b0d4a5ae9e55df01a70e6d4d28d969b246e2936f4b7a5d9b494da6b9633", "84991c167b8cd23c93708ec7",
      "84991c167b8cd23c9370cba0", "990123456794f509d36e9beacb0e261d99c7d1e972f1fed787d4049f17ca21353c1cc24d56ceabced279",
    ),
  ]

  for c in cases {
    let (
      suite_id,
      want_key_lbl,
      want_salt_lbl,
      want_secret,
      want_key,
      want_salt,
      want_nonce,
      want_ct,
    ) = c
    let suite = @sframe.CipherSuite::from_id(suite_id)
    let d = @sframe.derive_key_salt(suite, kid, base_key[:])
    assert_eq(to_hex(d.sframe_key_label[:]), want_key_lbl)
    assert_eq(to_hex(d.sframe_salt_label[:]), want_salt_lbl)
    assert_eq(to_hex(d.sframe_secret[:]), want_secret)
    assert_eq(to_hex(d.sframe_key[:]), want_key)
    assert_eq(to_hex(d.sframe_salt[:]), want_salt)
    let nonce = @sframe.form_nonce(d.sframe_salt[:], ctr)
    assert_eq(to_hex(nonce[:]), want_nonce)

    let tx_ctx = @sframe.SFrameContext::new(suite)
    tx_ctx.add_send_key(kid, base_key[:])
    let ct = tx_ctx.protect_with_ctr(kid, ctr, pt[:], metadata=metadata[:])
    assert_eq(to_hex(ct[:]), want_ct)

    let rx_ctx = @sframe.SFrameContext::new(suite)
    rx_ctx.add_recv_key(kid, base_key[:])
    let (got_kid, got_ctr, got_pt) = rx_ctx.unprotect(
      ct[:],
      metadata=metadata[:],
    )
    assert_eq(got_kid, kid)
    assert_eq(got_ctr, ctr)
    assert_eq(got_pt, pt)
  }
}

///|
test "RFC 10079 256-bit CTR-HMAC suites (0x0006..0x0008), §4.4.1 key separation, §5.1 ratchet & 128-frame anti-replay" {
  let base0 = unhex(
    "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f",
  )
  let rfc10079_vecs : Array[(UInt16, String)] = [
    (
      0x0006, "9901234567703032b7b4e8c1f8131442dc5769468dfe3035b7fc7ee4117876a05f2952c5",
    ),
    (
      0x0007, "990123456770d0b2283f2a69fdffb33e789ce3c194301263ed0474af41a81a228f61",
    ),
    (0x0008, "9901234567db93e53bc9872676bfc90ef3804463d2700fb8078e149677f0"),
  ]
  let meta_wg = unhex("4945544620534672616d65205747")
  let pt_wg = unhex("64726166742d696574662d736672616d652d656e63")
  for vec in rfc10079_vecs {
    let (sid, want_ct_hex) = vec
    let suite = @sframe.CipherSuite::from_id(sid)
    let vtx = @sframe.SFrameContext::new(suite)
    vtx.add_send_key(0x0123UL, base0[:])
    // Re-adding an active send key without `remove_key` MUST fail to prevent CTR reset!
    let mut dup_send_rejected = false
    vtx.add_send_key(0x0123UL, base0[:]) catch {
      @sframe.InvalidKeyUsage(_) => dup_send_rejected = true
      _ => fail("expected InvalidKeyUsage on duplicate add_send_key")
    }
    assert_true(dup_send_rejected)
    let vct = vtx.protect_with_ctr(
      0x0123UL,
      0x4567UL,
      pt_wg[:],
      metadata=meta_wg[:],
    )
    assert_eq(to_hex(vct[:]), want_ct_hex)
    let vrx = @sframe.SFrameContext::new(suite)
    vrx.add_recv_key(0x0123UL, base0[:])
    let (_, _, vpt) = vrx.unprotect(vct[:], metadata=meta_wg[:])
    assert_eq(vpt, pt_wg)
  }

  // `form_nonce` MUST reject non-12-byte salts.
  let mut bad_salt_rejected = false
  let _ = @sframe.form_nonce(b"short"[:], 1UL) catch {
    @sframe.InvalidKeyUsage(_) => {
      bad_salt_rejected = true
      b""
    }
    _ => fail("expected InvalidKeyUsage on short salt")
  }
  assert_true(bad_salt_rejected)
  for sid in ([0x0006, 0x0007, 0x0008] : Array[UInt16]) {
    let suite = @sframe.CipherSuite::from_id(sid)
    assert_eq(suite.nh(), 64)
    assert_eq(suite.nka(), 32)
    assert_eq(suite.nk(), 96)
    let ratcheted = @sframe.ratchet_base_key(suite, base0[:])
    assert_eq(ratcheted.length(), 64)
    assert_not_eq(ratcheted[0:32].to_owned(), base0)

    let tx = @sframe.SFrameContext::new(suite)
    tx.add_send_key(7UL, ratcheted[:])
    // §4.4.1: registering the same KID for receive MUST fail.
    let mut dual_rejected = false
    tx.add_recv_key(7UL, ratcheted[:]) catch {
      @sframe.InvalidKeyUsage(_) => dual_rejected = true
      _ => fail("unexpected error")
    }
    assert_true(dual_rejected)

    let rx = @sframe.SFrameContext::new(suite)
    rx.add_recv_key(7UL, ratcheted[:])

    // Produce frames 0..135 to exercise out-of-order delivery, duplicate replay, and window eviction.
    let pkts : Array[Bytes] = []
    for i = 0; i < 136; i = i + 1 {
      pkts.push(tx.protect(7UL, b"opus-frame"[:], metadata=b"meta"[:]))
    }

    // Receive frame 130 first, then out-of-order frame 3 (delta = 127, inside 128-frame window) -> OK!
    let (_, c130, p130) = rx.unprotect(pkts[130][:], metadata=b"meta"[:])
    assert_eq(c130, 130UL)
    assert_eq(p130, b"opus-frame")

    // Forged high-CTR packet (CTR=5000 with bad tag) MUST NOT advance anti-replay window!
    let forged_hdr = @sframe.encode_header(kid=7UL, ctr=5000UL)
    let forged_buf = Buffer(capacity=forged_hdr.length() + 20)
    forged_buf.write_bytesview(forged_hdr[:])
    forged_buf.write_bytesview(b"01234567890123456789"[:])
    let mut forged_failed = false
    let _ = rx.unprotect(forged_buf.to_bytes()[:], metadata=b"meta"[:]) catch {
      @sframe.AuthenticationFailed => {
        forged_failed = true
        (0UL, 0UL, b"")
      }
      _ => fail("expected AuthenticationFailed")
    }
    assert_true(forged_failed)

    // Frame 3 (`130 - 3 == 127 < 128`) still succeeds because forged CTR=5000 did not poison window!
    let (_, c3, _) = rx.unprotect(pkts[3][:], metadata=b"meta"[:])
    assert_eq(c3, 3UL)

    // Replaying frame 3 again MUST raise ReplayDetected(3)!
    let mut dup_rejected = false
    let _ = rx.unprotect(pkts[3][:], metadata=b"meta"[:]) catch {
      @sframe.ReplayDetected(rc) => {
        assert_eq(rc, 3UL)
        dup_rejected = true
        (0UL, 0UL, b"")
      }
      _ => fail("expected ReplayDetected")
    }
    assert_true(dup_rejected)

    // Frame 2 (`130 - 2 == 128 >= 128`) is outside the 128-frame window -> ReplayDetected(2)!
    let mut old_rejected = false
    let _ = rx.unprotect(pkts[2][:], metadata=b"meta"[:]) catch {
      @sframe.ReplayDetected(rc) => {
        assert_eq(rc, 2UL)
        old_rejected = true
        (0UL, 0UL, b"")
      }
      _ => fail("expected ReplayDetected")
    }
    assert_true(old_rejected)
  }
}

///|
test "Non-canonical and truncated SFrame headers are rejected in strict mode" {
  // KID=1 encoded with X=1, KLEN=1 (`0x80 0x01`) is non-canonical (`1 < 8`).
  let non_canon = unhex("8001")
  let (loose, _) = @sframe.decode_header(non_canon[:], strict_canonical=false)
  assert_eq(loose.kid, 1UL)
  assert_false(loose.is_canonical)
  // Default `decode_header` (`strict_canonical=true`) MUST reject non-canonical headers!
  let mut strict_failed = false
  let _ = @sframe.decode_header(non_canon[:]) catch {
    @sframe.NonCanonicalHeader(_) => {
      strict_failed = true
      (loose, 0)
    }
    _ => fail("unexpected header error")
  }
  assert_true(strict_failed)

  // Leading zero in multi-byte CTR (`0x09 0x00 0xff`) is also non-canonical.
  let non_canon_ctr = unhex("0900ff")
  let mut ctr_failed = false
  let _ = @sframe.decode_header(non_canon_ctr[:], strict_canonical=true) catch {
    @sframe.NonCanonicalHeader(_) => {
      ctr_failed = true
      (loose, 0)
    }
    _ => fail("unexpected header error")
  }
  assert_true(ctr_failed)
}

///|
test "RoomSFrameKeyring: deterministic cross-language vector, domain isolation, and DoS-resistant LRU" {
  let alice_kr = @sframe.RoomSFrameKeyring::from_passphrase(
    "standup", "correct-horse-battery-staple",
  )
  let bob_kr = @sframe.RoomSFrameKeyring::from_passphrase(
    "standup", "correct-horse-battery-staple",
  )
  let other_room_kr = @sframe.RoomSFrameKeyring::from_passphrase(
    "other-room", "correct-horse-battery-staple",
  )
  assert_eq(alice_kr.fingerprint_hex(), "57e629d0")
  assert_eq(alice_kr.fingerprint_hex(), bob_kr.fingerprint_hex())
  assert_not_eq(alice_kr.fingerprint_hex(), other_room_kr.fingerprint_hex())

  let enc = alice_kr.create_stream_encryptor("alice", "video", 0x01020304UL)
  // Duplicate `(publisher_uid, media_kind, kid)` encryptor allocation MUST fail!
  let mut dup_stream_rejected = false
  let _ = alice_kr.create_stream_encryptor("alice", "video", 0x01020304UL) catch {
    @sframe.InvalidKeyUsage(_) => {
      dup_stream_rejected = true
      enc
    }
    _ => fail("expected InvalidKeyUsage on duplicate stream KID")
  }
  assert_true(dup_stream_rejected)

  let wire0 = enc.encrypt_frame(b"annexb-idr-nalu"[:], 10UL, 0UL, true)
  assert_eq(
    to_hex(wire0[:]),
    "b001020304a46eb67379b53eb8a24bc3da5f1353d4993d703bb06c779f4f1c61cb0dad8d",
  )
  let dec0 = bob_kr.decrypt_frame(wire0[:], "alice", "video", 10UL, 0UL, true)
  assert_eq(dec0, b"annexb-idr-nalu")

  // Cross-speaker spoofing ("mallory" forwarding Alice's frame) MUST fail contextual metadata AAD!
  let mut spoof_rejected = false
  let _ = bob_kr.decrypt_frame(wire0[:], "mallory", "video", 10UL, 0UL, true) catch {
    @sframe.AuthenticationFailed => {
      spoof_rejected = true
      b""
    }
    _ => fail("expected AuthenticationFailed on speaker spoof")
  }
  assert_true(spoof_rejected)

  // Keyframe bit tampering (`is_keyframe=true` vs `false`) on fresh frame `wire1` MUST fail AAD
  // AND MUST NOT mark `CTR=1` as consumed in the anti-replay window!
  let wire1 = enc.encrypt_frame(b"annexb-p-nalu"[:], 10UL, 1UL, false)
  assert_eq(
    to_hex(wire1[:]),
    "b1010203045ea58a265cd409debed3326d93722a5e5b35ee7a3bf067d5c1e9dcb4f6",
  )
  let mut kf_tamper_rejected = false
  let _ = bob_kr.decrypt_frame(wire1[:], "alice", "video", 10UL, 1UL, true) catch {
    @sframe.AuthenticationFailed => {
      kf_tamper_rejected = true
      b""
    }
    _ => fail("expected AuthenticationFailed on keyframe tamper")
  }
  assert_true(kf_tamper_rejected)
  // Valid `wire1` still decrypts cleanly after the tampered attempt was rejected!
  let dec1 = bob_kr.decrypt_frame(wire1[:], "alice", "video", 10UL, 1UL, false)
  assert_eq(dec1, b"annexb-p-nalu")

  // Authenticated insider "mallory" rotating 32 distinct valid KIDs MUST only evict Mallory's own
  // per-publisher bucket and MUST NEVER evict Alice's anti-replay window!
  let mallory_kr = @sframe.RoomSFrameKeyring::from_passphrase(
    "standup", "correct-horse-battery-staple",
  )
  for mkid = 500UL; mkid < 532UL; mkid = mkid + 1UL {
    let menc = mallory_kr.create_stream_encryptor("mallory", "audio", mkid)
    let mwire = menc.encrypt_frame(b"m"[:], mkid, 0UL, true)
    let mdec = bob_kr.decrypt_frame(
      mwire[:],
      "mallory",
      "audio",
      mkid,
      0UL,
      true,
    )
    assert_eq(mdec, b"m")
  }

  // Flood 200 forged packets with distinct random KIDs -> MUST NOT evict Alice's verified LRU stream
  // or allow replaying `wire0`!
  for fake_kid = 1000UL; fake_kid < 1200UL; fake_kid = fake_kid + 1UL {
    let fake_hdr = @sframe.encode_header(kid=fake_kid, ctr=0UL)
    let fake_pkt = Buffer(capacity=fake_hdr.length() + 24)
    fake_pkt.write_bytesview(fake_hdr[:])
    fake_pkt.write_bytesview(b"0123456789abcdef01234567"[:])
    let _ = bob_kr.decrypt_frame(
      fake_pkt.to_bytes()[:],
      "attacker",
      "video",
      1UL,
      0UL,
      true,
    ) catch {
      @sframe.AuthenticationFailed => b""
      _ => fail("expected AuthenticationFailed")
    }
  }

  // Replaying `wire0` is STILL caught as ReplayDetected(0), proving Alice's verified LRU entry survived!
  let mut replay_caught = false
  let _ = bob_kr.decrypt_frame(wire0[:], "alice", "video", 10UL, 0UL, true) catch {
    @sframe.ReplayDetected(0UL) => {
      replay_caught = true
      b""
    }
    _ => fail("expected ReplayDetected(0) after forged KID flood")
  }
  assert_true(replay_caught)
}
