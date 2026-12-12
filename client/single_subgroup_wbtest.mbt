///|
async test "one-shot streams identify each same-group object in the subgroup header" {
  let client = MoqtClient::connect(
    MoqtClientConfig::new("127.0.0.1:1", insecure_dev_cert=true),
  )
  defer client.close()
  // Inspect the actual stream frames before encryption. Grant enough
  // sender credit for one packet per object without starting a handshake.
  let sender = client.quic.sender
  sender.sched.on_params(data=16_384UL, bidi=16_384UL, uni=16_384UL)
  let seen : Array[(UInt64, UInt64, Bytes)] = []
  for oid in [0UL, 1UL, 256UL] {
    client.send_subgroup_object(7UL, 3UL, oid, b""[:], b"A"[:])
    guard sender.poll_send(1_000L)
      is Some((_, [Stream(offset=0UL, fin=true, data~, ..)])) else {
      fail("expected a complete one-object stream")
    }
    guard @wire.parse_uni_stream_header(data[:]) is Some((Subgroup(hdr), used)) else {
      fail("missing subgroup header")
    }
    assert_true(hdr.first_object)
    assert_eq(hdr.track_alias, 7UL)
    assert_eq(hdr.group_id, 3UL)
    if oid == 0UL {
      assert_eq(data, b"\x58\x07\x03\x80\x00\x01A")
      assert_eq(hdr.subgroup_id_mode, Zero)
    } else {
      assert_eq(hdr.subgroup_id_mode, Explicit)
    }
    assert_eq(hdr.subgroup_id, oid)
    @wire.SubgroupReader::new(hdr).feed(data[used:], true, chunk => {
      seen.push((chunk.subgroup_id, chunk.object_id, chunk.data.to_owned()))
    })
  }
  assert_eq(seen, [(0UL, 0UL, b"A"), (1UL, 1UL, b"A"), (256UL, 256UL, b"A")])
}
