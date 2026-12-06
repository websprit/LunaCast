///|
test "8B two-level routing CID round-trip, 32-bit nonce obfuscation, and check5 filter" {
  let secret = @cid.CidSecret::new(
    0x0123_4567_89AB_CDEFUL,
    config_rotation=b'\x02',
  )
  let cid1 = @cid.try_encode_cid(
    42000U.to_uint16(),
    b'\x07',
    secret,
    b"\x11\x22\x33\x44"[:],
  )
  let cid2 = @cid.try_encode_cid(
    42000U.to_uint16(),
    b'\x07',
    secret,
    b"\xaa\xbb\xcc\xdd"[:],
  )

  assert_eq(cid1.length(), 8)
  assert_eq(cid2.length(), 8)
  assert_true(cid1[1] != cid2[1] || cid1[2] != cid2[2] || cid1[3] != cid2[3])
  // Bytes 4..7 hold the full 32-bit nonce verbatim
  assert_eq(cid1[4:8].to_owned(), b"\x11\x22\x33\x44")
  assert_eq(cid2[4:8].to_owned(), b"\xaa\xbb\xcc\xdd")

  let dec1 = @cid.decode_cid(cid1[:], secret)
  let dec2 = @cid.decode_cid(cid2[:], secret)
  assert_eq(
    dec1,
    Some({
      node_id: 42000U.to_uint16(),
      worker_slot: b'\x07',
      config_rotation: b'\x02',
    }),
  )
  assert_eq(dec1, dec2)

  // Short entropy (<4B) MUST fail instead of zero-padding
  let short_err = try {
    ignore(
      @cid.try_encode_cid(1U.to_uint16(), b'\x00', secret, b"\x11\x22\x33"[:]),
    )
    false
  } catch {
    @cid.CidError::InsufficientEntropy => true
    _ => false
  }
  assert_true(short_err)

  // Flipping byte 0 check5 bit MUST fail decoding
  let forged_b0 = Bytes::from_array([
    (cid1[0].to_int() ^ 0x01).to_byte(),
    cid1[1],
    cid1[2],
    cid1[3],
    cid1[4],
    cid1[5],
    cid1[6],
    cid1[7],
  ])
  assert_eq(@cid.decode_cid(forged_b0[:], secret), None)

  let wrong_rot = @cid.CidSecret::new(
    0x0123_4567_89AB_CDEFUL,
    config_rotation=b'\x03',
  )
  assert_eq(@cid.decode_cid(cid1[:], wrong_rot), None)
}

///|
test "route_udp_packet short header and key rotation" {
  let old_sec = @cid.CidSecret::new(
    0xCAFE_BABE_1234_5678UL,
    config_rotation=b'\x01',
  )
  let new_sec = @cid.CidSecret::new(
    0xDEAD_BEEF_8765_4321UL,
    config_rotation=b'\x02',
  )
  let old_cid = @cid.try_encode_cid(
    1024U.to_uint16(),
    b'\x03',
    old_sec,
    b"\x01\x02\x03\x04"[:],
  )
  let new_cid = @cid.try_encode_cid(
    1024U.to_uint16(),
    b'\x05',
    new_sec,
    b"\x01\x02\x03\x04"[:],
  )

  let short_old = b"\x43" + old_cid + b"\x00\x01\x02\x03"
  let short_new = b"\x43" + new_cid + b"\x00\x01\x02\x03"

  assert_eq(
    @cid.route_udp_packet(short_new[:], new_sec, prev_secret=old_sec),
    Routed({
      node_id: 1024U.to_uint16(),
      worker_slot: b'\x05',
      config_rotation: b'\x02',
    }),
  )
  assert_eq(
    @cid.route_udp_packet(short_old[:], new_sec, prev_secret=old_sec),
    Routed({
      node_id: 1024U.to_uint16(),
      worker_slot: b'\x03',
      config_rotation: b'\x01',
    }),
  )
  assert_eq(@cid.route_udp_packet(short_old[:], new_sec), Invalid)
}

///|
test "route_udp_packet QUIC v1/v2 Initial, 0-RTT preservation, and Handshake rejection" {
  let sec = @cid.CidSecret::new(
    0x1357_9BDF_2468_ACE0UL,
    config_rotation=b'\x00',
  )
  let srv_cid = @cid.try_encode_cid(
    7U.to_uint16(),
    b'\x0f',
    sec,
    b"\xaa\xbb\xcc\xdd"[:],
  )

  // QUIC v1 Initial (type=0) & 0-RTT (type=1) with random client DCID MUST return Initial (NOT Invalid!)
  let rand_dcid = b"\x83\x94\xc8\xf0\x3e\x51\x57\x08"
  let v1_init = b"\xc0\x00\x00\x00\x01\x08" + rand_dcid + b"\x00"
  let v1_0rtt = b"\xd0\x00\x00\x00\x01\x08" + rand_dcid + b"\x00"
  assert_eq(@cid.route_udp_packet(v1_init[:], sec), Initial)
  assert_eq(@cid.route_udp_packet(v1_0rtt[:], sec), Initial)

  // QUIC v2 Initial (type=1 -> 0xd0) & 0-RTT (type=2 -> 0xe0) with random client DCID -> Initial
  let v2_init = b"\xd0\x6b\x33\x43\xcf\x08" + rand_dcid + b"\x00"
  let v2_0rtt = b"\xe0\x6b\x33\x43\xcf\x08" + rand_dcid + b"\x00"
  assert_eq(@cid.route_udp_packet(v2_init[:], sec), Initial)
  assert_eq(@cid.route_udp_packet(v2_0rtt[:], sec), Initial)

  // Post-Retry client Initial carrying a genuine server-issued CID routes when `allow_routed_initial=true`
  let retry_init = b"\xc0\x00\x00\x00\x01\x08" + srv_cid + b"\x00"
  assert_eq(@cid.route_udp_packet(retry_init[:], sec), Initial)
  assert_eq(
    @cid.route_udp_packet(retry_init[:], sec, allow_routed_initial=true),
    Routed({
      node_id: 7U.to_uint16(),
      worker_slot: b'\x0f',
      config_rotation: b'\x00',
    }),
  )

  // QUIC v1 (type=2 -> 0xe0) & v2 (type=3 -> 0xf0) Handshake carrying valid server CID -> Routed
  let v1_hs = b"\xe0\x00\x00\x00\x01\x08" + srv_cid + b"\x00"
  let v2_hs = b"\xf0\x6b\x33\x43\xcf\x08" + srv_cid + b"\x00"
  assert_eq(
    @cid.route_udp_packet(v1_hs[:], sec),
    Routed({
      node_id: 7U.to_uint16(),
      worker_slot: b'\x0f',
      config_rotation: b'\x00',
    }),
  )
  assert_eq(
    @cid.route_udp_packet(v2_hs[:], sec),
    Routed({
      node_id: 7U.to_uint16(),
      worker_slot: b'\x0f',
      config_rotation: b'\x00',
    }),
  )

  // Handshake with random/unknown DCID MUST be rejected as Invalid
  let bad_hs = b"\xe0\x00\x00\x00\x01\x08" + rand_dcid + b"\x00"
  assert_eq(@cid.route_udp_packet(bad_hs[:], sec), Invalid)

  // Unknown QUIC version returns Initial for Version Negotiation
  let unknown_ver = b"\xf0\xfa\xce\xb0\x02\x08" + rand_dcid + b"\x00"
  assert_eq(@cid.route_udp_packet(unknown_ver[:], sec), Initial)

  // Truncated / malformed / Version-0 packets must never panic and return Invalid
  assert_eq(@cid.route_udp_packet(b""[:], sec), Invalid)
  assert_eq(@cid.route_udp_packet(b"\x43\x01\x02"[:], sec), Invalid)
  assert_eq(@cid.route_udp_packet(b"\xc0\x00\x00"[:], sec), Invalid)
  assert_eq(
    @cid.route_udp_packet(
      b"\xc0\x00\x00\x00\x00\x08\x01\x02\x03\x04\x05\x06\x07\x08"[:],
      sec,
    ),
    Invalid,
  )
}

///|
test "CidGenerator deduplicates colliding nonces and fails on broken RNG" {
  let sec = @cid.CidSecret::new(
    0x9988_7766_5544_3322UL,
    config_rotation=b'\x07', // clamped safely to 6
  )
  let gen = @cid.CidGenerator::new(
    node_id=65535U.to_uint16(),
    worker_slot=b'\xff',
    secret=sec,
  )
  // Broken RNG returning empty bytes MUST raise InsufficientEntropy (no silent counter fallback!)
  let broken = try {
    ignore(gen.try_generate(_ => b""))
    false
  } catch {
    @cid.CidError::InsufficientEntropy => true
    _ => false
  }
  assert_true(broken)

  // Colliding nonce on second draw MUST retry and draw a fresh nonce
  let seq : Array[Bytes] = [
    b"\x01\x02\x03\x04", b"\x01\x02\x03\x04", b"\x05\x06\x07\x08",
  ]
  let mut idx = 0
  let draw = fn(_n : Int32) -> Bytes {
    let r = seq[idx]
    idx += 1
    r
  }
  let c1 = gen.try_generate(draw)
  let c2 = gen.try_generate(draw)
  assert_eq(idx, 3)
  assert_true(c1 != c2)
  assert_eq(
    @cid.decode_cid(c1[:], sec),
    Some({
      node_id: 65535U.to_uint16(),
      worker_slot: b'\xff',
      config_rotation: b'\x06',
    }),
  )
  assert_eq(@cid.decode_cid(c2[:], sec), @cid.decode_cid(c1[:], sec))
}

///|
test "fuzz: 50,000 arbitrary UDP packets never panic in route_udp_packet" {
  let sec = @cid.CidSecret::new(
    0xA1B2_C3D4_E5F6_0718UL,
    config_rotation=b'\x01',
  )
  let mut st = 0x1234_5678_9ABC_DEF0UL
  let mut routed = 0
  let mut init = 0
  let mut inv = 0
  for _i = 0; _i < 50_000; _i = _i + 1 {
    st = st ^ (st << 13)
    st = st ^ (st >> 7)
    st = st ^ (st << 17)
    let len = (st % 32UL).to_int()
    let arr = FixedArray::make(len, b'\x00')
    for j = 0; j < len; j = j + 1 {
      st = st * 6364136223846793005UL + 1442695040888963407UL
      arr[j] = ((st >> 56) & 0xFFUL).to_byte()
    }
    let pkt = Bytes::from_array(arr[:])
    match @cid.route_udp_packet(pkt[:], sec) {
      Routed(_) => routed += 1
      Initial => init += 1
      Invalid => inv += 1
    }
  }
  assert_true(routed > 0 && init > 0 && inv > 0)
}

///|
test "route_udp_packet deterministically rejects forged inbound Retry packets" {
  let sec = @cid.CidSecret::new(
    0x1122_3344_5566_7788UL,
    config_rotation=b'\x00',
  )
  let srv_cid = try! @cid.try_encode_cid(
    3U.to_uint16(),
    b'\x02',
    sec,
    b"\xAA\xBB\xCC\xDD"[:],
  )
  // QUIC v1 Retry (long-header type = 3 -> 0xf0) and QUIC v2 Retry (type = 0 -> 0xc0)
  let v1_retry = b"\xf0\x00\x00\x00\x01\x08" + srv_cid + b"\x00\x11\x22"
  let v2_retry = b"\xc0\x6b\x33\x43\xcf\x08" + srv_cid + b"\x00\x11\x22"
  assert_eq(@cid.route_udp_packet(v1_retry[:], sec), Invalid)
  assert_eq(@cid.route_udp_packet(v2_retry[:], sec), Invalid)
}
