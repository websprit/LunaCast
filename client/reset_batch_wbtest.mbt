///|
async test "late payload after RESET_STREAM cannot become a new MOQT header" {
  let client = subscribed_test_client(true)
  defer client.close()
  let first = first_object_piece(1, 4)
  receive_test_bytes(client, 7UL, 0UL, first, false)
  assert_eq(client.partial_rx_bytes, 4)
  // A UDP burst can queue both events before the application is polled.
  // 0x16 is ordinary payload but a reserved mode in a subgroup header.
  let streams = client.quic.streams
  streams.accept(7UL, first.length().to_uint64(), b"\x16YZ", fin=true)
  streams.accept(11UL, 0UL, first_object_piece(2, 1), fin=true)
  client.quic.events.push(Reset(7UL, @wire.reset_delivery_timeout))
  client.quic.events.push(Readable(7UL))
  client.quic.events.push(Readable(11UL))
  client.pump_once(wait_ms=1)
  assert_eq(client.close_code(), None)
  assert_eq(client.moqt.state(), Established)
  assert_eq(client.partial_rx_bytes, 0)
  assert_eq(client.moqt.active_data_streams(), 0)
  let objects = client.take_received_objects()
  assert_eq(objects.length(), 1)
  assert_eq(objects[0].group_id, 2UL)
  assert_eq(objects[0].payload, b"\x02")
  assert_eq(streams.count(), 1)
  assert_eq(streams.connection.consumed(), streams.charged)
}

///|
async test "a reset before the header also retires out-of-order data" {
  let client = subscribed_test_client(true)
  defer client.close()
  let streams = client.quic.streams
  streams.accept(7UL, 9UL, b"YZ", fin=false)
  let charged = streams.charged
  client.quic.events.push(Reset(7UL, @wire.reset_delivery_timeout))
  client.pump_once(wait_ms=1)
  assert_eq(client.close_code(), None)
  assert_eq(streams.count(), 1)
  assert_eq(streams.connection.consumed(), charged)
  streams.accept(7UL, 0UL, first_object_piece(1, 1), fin=true)
  assert_eq(streams.count(), 1)
  assert_eq(streams.charged, charged)
}

///|
async test "a complete object before a reset is still delivered exactly once" {
  let client = subscribed_test_client(true)
  defer client.close()
  let streams = client.quic.streams
  streams.accept(7UL, 0UL, first_object_piece(3, 1), fin=false)
  client.quic.events.push(Readable(7UL))
  client.quic.events.push(Reset(7UL, @wire.reset_delivery_timeout))
  client.pump_once(wait_ms=1)
  let objects = client.take_received_objects()
  assert_eq(objects.length(), 1)
  assert_eq(objects[0].group_id, 3UL)
  assert_eq(client.close_code(), None)
  assert_eq(streams.count(), 1)
  assert_eq(streams.connection.consumed(), streams.charged)
}

///|
async test "a stale readable notification cannot requeue an early capture stream" {
  let client = pending_recording()
  defer client.close()
  client.quic.streams.accept(7UL, 0UL, first_object_piece(4, 1), fin=true)
  client.on_readable(7UL)
  assert_true(client.capture.unwrap().early.contains(7UL))
  client.quic.events.push(Reset(7UL, @wire.reset_delivery_timeout))
  client.quic.events.push(Readable(7UL))
  client.pump_once(wait_ms=1)
  assert_true(client.capture_interrupted())
  assert_true(client.capture.unwrap().early.is_empty())
  capture_response(client, 1UL)
  assert_true(client.take_received_objects().is_empty())
  assert_eq(client.close_code(), None)
}

///|
async test "resetting the control stream remains a fatal protocol error" {
  let client = subscribed_test_client(true)
  defer client.close()
  client.quic.events.push(Reset(3UL, @wire.reset_delivery_timeout))
  client.pump_once(wait_ms=1)
  assert_eq(client.close_code(), Some(@wire.err_closed_control_stream))
}
