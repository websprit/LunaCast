///|
test "SFrame nonce uses exactly the salt view and leaves shared input untouched" {
  let wrapped = b"<abcdefghijkl>"
  assert_eq(
    @sframe.form_nonce(wrapped[1:13], 0x65666768696A6B6CUL),
    b"abcd\x00\x00\x00\x00\x00\x00\x00\x00",
  )
  assert_eq(@sframe.form_nonce(wrapped[1:13], 0UL), b"abcdefghijkl")
  for size in [11, 13] {
    let invalid = try {
      ignore(@sframe.form_nonce(wrapped[1:1 + size], 0UL))
      false
    } catch {
      @sframe.InvalidKeyUsage(_) => true
      e => raise e
    }
    assert_true(invalid)
  }
}

///|
test "room key schedules bind media and per-frame metadata across all suites" {
  let secret = Bytes::make(32, b'z')
  let uid = "user#一"
  let kid = 101UL
  for id in 1..<=8 {
    let suite = @sframe.CipherSuite::from_id(id.to_uint16())
    let tx = @sframe.RoomSFrameKeyring::from_raw_secret(
      "room",
      secret[:],
      suite~,
    )
    let rx = @sframe.RoomSFrameKeyring::from_raw_secret(
      "room",
      secret[:],
      suite~,
    )
    let video = tx.create_stream_encryptor(uid, "video", kid)
    let audio = tx.create_stream_encryptor(uid, "audio", kid)
    // Alternate independent streams using the same KID. Cross both compact
    // and extended counter encodings, including a failed open on a hot key.
    for i in 0..<10 {
      let gid = i.to_uint64()
      for pair in [("video", video), ("audio", audio)] {
        let (kind, enc) = pair
        let plain = Bytes::make(i * 17, i.to_byte())
        let wire = enc.encrypt_frame(plain[:], gid, 7UL, i == 0)
        let rejected = try {
          ignore(rx.decrypt_frame(wire[:], uid, kind, gid, 8UL, i == 0))
          false
        } catch {
          @sframe.AuthenticationFailed => true
          e => raise e
        }
        assert_true(rejected)
        assert_eq(rx.decrypt_frame(wire[:], uid, kind, gid, 7UL, i == 0), plain)
      }
    }
  }
}

///|
test "SFrame room receiver with authentication and replay checks" (
  it : @bench.T,
) {
  let secret = Bytes::make(32, b'z')
  for size in [80, 1200, 25_000] {
    let tx = @sframe.RoomSFrameKeyring::from_raw_secret(
      "bench-netem",
      secret[:],
    )
    let enc = tx.create_stream_encryptor("pub", "video", 101UL)
    let raw = Bytes::make(size, b'x')
    let frames = []
    for gid in 1..<=100 {
      frames.push(enc.encrypt_frame(raw[:], gid.to_uint64(), 0UL, true))
    }
    it.bench(name="100 frames × \{size} B", fn() {
      let rx = try! @sframe.RoomSFrameKeyring::from_raw_secret(
        "bench-netem",
        secret[:],
      )
      for i, frame in frames {
        let pt = try! rx.decrypt_frame(
          frame[:],
          "pub",
          "video",
          (i + 1).to_uint64(),
          0UL,
          true,
        )
        it.keep(pt)
      }
    })
  }
}
