///|
/// Drive the native QUIC receive table, MOQT decoder and application reassembly
/// directly, so all stream headers can arrive before a single FIN.
fn receive_test_bytes(
  client : MoqtClient,
  sid : UInt64,
  offset : UInt64,
  data : Bytes,
  fin : Bool,
) -> Unit raise {
  client.quic.streams.accept(sid, offset, data, fin~)
  let bytes = client.quic.read(sid)
  client.receive_uni(sid, bytes[:], client.quic.finished(sid))
}

///|
async fn subscribed_test_client(high_throughput : Bool) -> MoqtClient {
  let client = MoqtClient::connect(
    MoqtClientConfig::new(
      "127.0.0.1:1",
      insecure_dev_cert=true,
      high_throughput~,
    ),
  )
  let setup = @session.MoqtSession::new(Server).build_setup()
  receive_test_bytes(client, 3UL, 0UL, setup, false)
  assert_eq(client.moqt.state(), Established)
  let track : @wire.FullTrackName = {
    track_ns: { parts: [b"room"], },
    name: b"camera",
  }
  assert_true(
    client.moqt.send_request(0UL, Subscribe(request_id=0UL, track~, params=[])),
  )
  ignore(client.moqt.take_actions())
  let ok = @wire.encode_control_msg(
    SubscribeOk(track_alias=7UL, params=[], track_properties=[]),
  )
  client.moqt.on_bidi_stream_data(0UL, ok[:], false)
  assert_true(client.moqt.has_rx_track_alias(7UL))
  ignore(client.moqt.take_events())
  client
}

///|
fn first_object_piece(gid : Int32, size : Int32) -> Bytes raise {
  let w = @wire.SubgroupWriter::new({
    has_properties: true,
    subgroup_id_mode: Zero,
    end_of_group: true,
    default_priority: false,
    first_object: true,
    track_alias: 7UL,
    group_id: gid.to_uint64(),
    subgroup_id: 0UL,
    priority: b'\x80',
  })
  let b = Buffer()
  w.write_header(b)
  w.write_object_prefix(b, 0UL, b"\x01\x05props"[:], size)
  b.write_byte(gid.to_byte())
  b.to_bytes()
}

///|
async test "high throughput receives all 127 simultaneous subgroups and replenishes QUIC credit" {
  let client = subscribed_test_client(true)
  defer client.close()
  let streams = client.quic.streams
  let limit = streams.limit(bidi=false)
  assert_eq(limit, 128UL)
  // Server stream 3 carries control. Fill all remaining slots with partial frames.
  let n = limit.to_int() - 1
  let offsets : Array[UInt64] = []
  for i in 1..<=n {
    let data = first_object_piece(i, 25_000)
    receive_test_bytes(client, i.to_uint64() * 4UL + 3UL, 0UL, data, false)
    offsets.push(data.length().to_uint64())
  }
  assert_eq(client.moqt.active_data_streams(), n)
  assert_eq(client.partial_rx_bytes, n * 25_000)
  assert_eq(client.moqt.dropped_streams(), 0UL)
  let tail = Bytes::make(24_999, b'X')
  for j in 0..<n {
    let i = n - j
    receive_test_bytes(
      client,
      i.to_uint64() * 4UL + 3UL,
      offsets[i - 1],
      tail,
      true,
    )
  }
  client.flush_moqt()
  let objects = client.take_received_objects()
  assert_eq(objects.length(), n)
  for j, obj in objects {
    assert_eq(obj.group_id, (n - j).to_uint64())
    assert_eq(obj.properties, b"\x01\x05props")
    assert_eq(obj.payload.length(), 25_000)
    assert_eq(obj.payload[0], (n - j).to_byte())
    assert_eq(obj.payload[1:], tail[:])
  }
  assert_eq(client.moqt.active_data_streams(), 0)
  assert_eq(client.partial_rx_bytes, 0)
  assert_true(client.partial_rx.is_empty())
  assert_eq(streams.count(), 1)
  assert_true(streams.limit(bidi=false) > limit)
  // This stream exceeds the original QUIC credit.
  receive_test_bytes(
    client,
    limit * 4UL + 3UL,
    0UL,
    first_object_piece(128, 1),
    true,
  )
  client.flush_moqt()
  assert_eq(client.take_received_objects()[0].group_id, 128UL)
  assert_eq(streams.count(), 1)
}

///|
async test "default client retains its 64 reader limit" {
  let client = subscribed_test_client(false)
  defer client.close()
  for i in 1..<=65 {
    receive_test_bytes(
      client,
      i.to_uint64() * 4UL + 3UL,
      0UL,
      first_object_piece(i, 2),
      false,
    )
  }
  assert_eq(client.moqt.active_data_streams(), 64)
  assert_eq(client.moqt.dropped_streams(), 1UL)
  assert_eq(client.moqt.take_actions(), [
    StopSending(263UL, @wire.reset_excessive_load),
  ])
  assert_eq(client.partial_rx_bytes, 128)
  client.close()
  assert_eq(client.partial_rx_bytes, 0)
}

///|
async test "large declarations defer allocation and fragmented frames finish at exact length" {
  let client = subscribed_test_client(true)
  defer client.close()
  for i in 1..<=126 {
    let bytes = first_object_piece(i, max_client_reassembly_bytes)
    receive_test_bytes(client, i.to_uint64() * 4UL + 3UL, 0UL, bytes, false)
  }
  assert_eq(client.partial_rx_bytes, 126 * 4096)
  let sid = 511UL
  let prefix = first_object_piece(127, 70_001)
  receive_test_bytes(client, sid, 0UL, prefix, false)
  let offset = prefix.length().to_uint64()
  receive_test_bytes(client, sid, offset, Bytes::make(39_999, b'A'), false)
  assert_eq(client.partial_rx_bytes, 126 * 4096 + 40_000)
  receive_test_bytes(
    client,
    sid,
    offset + 39_999UL,
    Bytes::make(30_001, b'B'),
    true,
  )
  let obj = client.take_received_objects()[0]
  assert_eq(obj.payload.length(), 70_001)
  assert_eq(obj.payload[0], b'\x7f')
  assert_eq(obj.payload[39_999], b'A')
  assert_eq(obj.payload[40_000], b'B')
  assert_eq(obj.payload[70_000], b'B')
  assert_eq(client.partial_rx_bytes, 126 * 4096)
}

///|
async test "shared reassembly ceiling stops only the offending stream after reader callbacks" {
  let client = subscribed_test_client(true)
  defer client.close()
  assert_eq(max_partial_rx_bytes, 256 * 1024 * 1024)
  // Represent other allocations without constructing a 256 MiB fixture.
  client.partial_rx_bytes = max_partial_rx_bytes - 4096
  let data = first_object_piece(1, 70_000)
  receive_test_bytes(client, 7UL, 0UL, data, false)
  assert_eq(client.partial_rx_bytes, max_partial_rx_bytes)
  // Reject another first fragment without disturbing the existing stream.
  receive_test_bytes(client, 15UL, 0UL, first_object_piece(3, 2), false)
  assert_eq(client.moqt.take_actions(), [
    StopSending(15UL, @wire.reset_excessive_load),
  ])
  assert_eq(client.moqt.active_data_streams(), 1)
  // The first object's tail is over budget. A second complete object in the
  // same reader invocation must not be delivered after the refusal.
  let tail = Buffer()
  tail.write_bytesview(Bytes::make(69_999, b'x')[:])
  tail.write_bytesview(b"\x00\x00\x01Y"[:])
  receive_test_bytes(
    client,
    7UL,
    data.length().to_uint64(),
    tail.to_bytes(),
    false,
  )
  assert_true(client.take_received_objects().is_empty())
  assert_eq(client.moqt.take_actions(), [
    StopSending(7UL, @wire.reset_excessive_load),
  ])
  assert_eq(client.partial_rx_bytes, max_partial_rx_bytes - 4096)
  assert_eq(client.moqt.active_data_streams(), 0)
  receive_test_bytes(client, 11UL, 0UL, first_object_piece(2, 1), true)
  assert_eq(client.take_received_objects()[0].group_id, 2UL)
  assert_eq(client.moqt.state(), Established)
}

///|
async test "peer close followed by local teardown releases the UDP port" {
  for graceful in [false, true] {
    let client = subscribed_test_client(true)
    defer client.close()
    let addr = client.udp.addr
    // Both QUIC Closed and MOQT CloseSession set the protocol flag.
    client.closed = true
    if graceful {
      client.close_graceful()
    } else {
      client.close()
    }
    let next = @socket.UdpServer(addr)
    next.close()
  }
}
