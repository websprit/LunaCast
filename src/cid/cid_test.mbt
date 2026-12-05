///|
test "two-level 8B CID round-trip, obfuscation, and 12-bit MAC authentication" {
  let secret = @cid.CidSecret::new(
    0x0123_4567_89AB_CDEFUL,
    config_rotation=b'\x02',
  )
  let cid1 = @cid.encode_cid(
    42000U.to_uint16(),
    b'\x07',
    secret,
    b"\x11\x22\x33"[:],
  )
  let cid2 = @cid.encode_cid(
    42000U.to_uint16(),
    b'\x07',
    secret,
    b"\xaa\xbb\xcc"[:],
  )

  assert_eq(cid1.length(), 8)
  assert_eq(cid2.length(), 8)
  assert_true(cid1[1] != cid2[1] || cid1[2] != cid2[2] || cid1[3] != cid2[3])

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

  // Flipping a single bit in byte 1 (route) or byte 7 (tag) MUST fail 12-bit authentication!
  let forged = Bytes::from_array([
    cid1[0],
    (cid1[1].to_int() ^ 0x01).to_byte(),
    cid1[2],
    cid1[3],
    cid1[4],
    cid1[5],
    cid1[6],
    cid1[7],
  ])
  assert_eq(@cid.decode_cid(forged[:], secret), None)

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
  let old_cid = @cid.encode_cid(
    1024U.to_uint16(),
    b'\x03',
    old_sec,
    b"\x01\x02\x03"[:],
  )
  let new_cid = @cid.encode_cid(
    1024U.to_uint16(),
    b'\x05',
    new_sec,
    b"\x01\x02\x03"[:],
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
test "route_udp_packet QUIC v1/v2 long headers, random 8B Initial immunity, and non-Initial rejection" {
  let sec = @cid.CidSecret::new(
    0x1357_9BDF_2468_ACE0UL,
    config_rotation=b'\x00',
  )
  let srv_cid = @cid.encode_cid(
    7U.to_uint16(),
    b'\x0f',
    sec,
    b"\xaa\xbb\xcc"[:],
  )

  // Client Initial whose random 8B DCID happens to start with 0x01 (samerot+ver byte!)
  // MUST still classify as `Initial` (0% misrouting when Retry is off, and rejected by Tag12 when Retry is on)
  let colliding_dcid = b"\x01\xde\xad\xbe\xef\x12\x34\x56"
  let v1_init = b"\xc0\x00\x00\x00\x01\x08" + colliding_dcid + b"\x00"
  assert_eq(@cid.route_udp_packet(v1_init[:], sec), Initial)
  assert_eq(
    @cid.route_udp_packet(v1_init[:], sec, allow_routed_initial=true),
    Initial,
  )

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

  // QUIC v2 client Initial
  let v2_init = b"\xd0\x6b\x33\x43\xcf\x08\x83\x94\xc8\xf0\x3e\x51\x57\x08\x00"
  assert_eq(@cid.route_udp_packet(v2_init[:], sec), Initial)

  // QUIC v1 & v2 Handshake carrying valid server-issued 8B CID -> Routed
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

  // Non-Initial Long Header (Handshake) with unknown/random 8B DCID MUST be rejected as Invalid (NOT Initial!)
  let bad_hs = b"\xe0\x00\x00\x00\x01\x08\x83\x94\xc8\xf0\x3e\x51\x57\x08\x00"
  assert_eq(@cid.route_udp_packet(bad_hs[:], sec), Invalid)

  // Unknown QUIC version (e.g. grease version 0xfaceb002) returns Initial for Version Negotiation
  let unknown_ver = b"\xf0\xfa\xce\xb0\x02\x08\x83\x94\xc8\xf0\x3e\x51\x57\x08\x00"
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
  assert_eq(
    @cid.route_udp_packet(b"\xc0\x00\x00\x00\x01\x14\x00\x01"[:], sec),
    Invalid,
  )
}

///|
test "CidGenerator produces unique valid 8B server CIDs even if rand returns short bytes" {
  let sec = @cid.CidSecret::new(
    0x9988_7766_5544_3322UL,
    config_rotation=b'\x07', // clamped safely to 6
  )
  let gen = @cid.CidGenerator::new(
    node_id=65535U.to_uint16(),
    worker_slot=b'\xff',
    secret=sec,
  )
  // Broken RNG returning empty bytes: fallback counter still yields distinct authenticated CIDs!
  let c1 = gen.generate(_ => b"")
  let c2 = gen.generate(_ => b"")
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
