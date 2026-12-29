///|
fn new_forward_fetch(
  cert : @driver.ServerCert,
) -> (@relay.RelayEngine, RepairTestPeer, RepairTestPeer, UpstreamFetchProxy) raise {
  let relay = @relay.RelayEngine::new()
  let up = RepairTestPeer::new(relay, cert)
  let down = RepairTestPeer::new(relay, cert)
  let track = repair_test_track
  ignore(
    relay.register_publisher(up.pc.peer_id, track, 3UL, kind=Video).unwrap(),
  )
  assert_true(
    down
    .exchange_control(
      relay,
      0UL,
      Fetch(request_id=0UL, track~, params=repair_test_params()),
      30000L,
      others=[up],
      fin=true,
    )
    .is_empty(),
  )
  assert_eq(up.pc.upstream_fetches.length(), 1)
  let fp = up.pc.upstream_fetches[0]
  assert_true(fp.repair is None)
  (relay, up, down, fp)
}

///|
test "FETCH proxy preserves group, track and range markers with the data stream on either side of REQUEST_OK" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for data_first in [false, true] {
    let (relay, up, down, fp) = new_forward_fetch(cert)
    let peers = [up, down]
    let find = p => repair_test_find(peers, p)
    if !data_first {
      up.accept(relay, peers, fp)
      assert_true(fp.responded)
    }
    let buf = Buffer()
    @wire.encode_fetch_header(buf, fp.up_req_id)
    let writer = @wire.FetchWriter::new()
    writer.write_object(buf, 17UL, Some(5UL), 5UL, b'\x80', b""[:], b"media"[:])
    writer.write_end(buf, false)
    for
      i, marker in [
        @wire.fetch_end_of_unknown_range, @wire.fetch_end_of_nonexistent_range, @wire.fetch_end_of_gone_range,
        @wire.fetch_end_of_timed_out_range,
      ] {
      writer.write_end_of_range(buf, marker, 18UL + i.to_uint64(), 0UL)
    }
    writer.write_object(buf, 22UL, Some(1UL), 1UL, b'\x80', b""[:], b"final"[:])
    writer.write_end(buf, true)
    let bytes = buf.to_bytes()
    up.pc.moqt.on_uni_stream_data(6UL, bytes[:], true, ch => {
      up.pc.forward_upstream_fetch_chunk(ch, find)
    })
    up.dispatch(relay, peers)
    if data_first {
      assert_true(fp.fetch_eof)
      assert_eq(down.sess.buffered(3UL), 0UL)
      up.accept(relay, peers, fp)
    }
    assert_true(down.control_replies(0UL, 120000L) is [RequestOk(..)])
    let raw = down.client.read(3UL)
    assert_true(down.client.finished(3UL))
    let (header, n) = @wire.parse_uni_stream_header(raw[:]).unwrap()
    assert_eq(header, FetchStream(0UL))
    let statuses = []
    let payloads = []
    @wire.FetchReader::new(0UL).feed(raw[n:], true, ch => {
      statuses.push(ch.status)
      if !ch.data.is_empty() {
        payloads.push(ch.data.to_owned())
      }
    })
    assert_eq(statuses, [
      @wire.obj_status_normal, @wire.fetch_end_of_group, @wire.fetch_end_of_unknown_range,
      @wire.fetch_end_of_nonexistent_range, @wire.fetch_end_of_gone_range, @wire.fetch_end_of_timed_out_range,
      @wire.obj_status_normal, @wire.fetch_end_of_track,
    ])
    assert_eq(payloads, [b"media", b"final"])
    assert_true(up.pc.upstream_fetches.is_empty())
  }
}

///|
test "FETCH before REQUEST_OK cannot truncate an oversized object or drop bytes on buffer exhaustion" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for fragmented in [true, false] {
    let (relay, up, down, fp) = new_forward_fetch(cert)
    let peers = [up, down]
    let find = p => repair_test_find(peers, p)
    let buffer = Buffer()
    @wire.encode_fetch_header(buffer, fp.up_req_id)
    let w = @wire.FetchWriter::new()
    let size = if fragmented { 2097153 } else { 1048576 }
    let data = Bytes::make(size, b'\x12')
    for i in 0..<(if fragmented { 1 } else { 4 }) {
      w.write_object(
        buffer,
        17UL,
        Some(0UL),
        i.to_uint64(),
        b'\x80',
        b""[:],
        data[:],
      )
    }
    let bytes = buffer.to_bytes()
    let ingest = ch => up.pc.forward_upstream_fetch_chunk(ch, find)
    if fragmented {
      up.pc.moqt.on_uni_stream_data(6UL, bytes[:500], false, ingest)
    } else {
      up.pc.moqt.on_uni_stream_data(6UL, bytes[:], true, ingest)
    }
    assert_true(fp.forwarding_failed)
    assert_true(fp.cur_buf is None)
    assert_true(fp.pending_wire.length() <= 4194304)
    up.dispatch(relay, peers)
    assert_true(up.pc.upstream_fetches.is_empty())
    let reply = down.control_replies(0UL, 100000L)
    assert_true(
      reply is [RequestError(error_code~, ..)] &&
      error_code == @wire.req_err_internal_error,
    )
    assert_eq(down.sess.buffered(3UL), 0UL)
    assert_eq(down.pc.moqt.open_request_streams(), 0)
  }
}

///|
test "FETCH timeout after OK resets the open stream in the selected transport error space" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for wt in [true, false] {
    let (relay, up, down, fp) = new_forward_fetch(cert)
    let peers = [up, down]
    down.pc.is_wt = wt
    if wt {
      down.pc.wt_session_id = Some(0UL)
    }
    up.accept(relay, peers, fp)
    assert_true(down.control_replies(0UL, 100000L) is [RequestOk(..)])
    let find = p => repair_test_find(peers, p)
    let at = (fp.deadline_ms * 1000UL).reinterpret_as_int64()
    up.pc.tick_upstream_pulls(up.sess, relay, at - 1L, find)
    assert_eq(up.pc.upstream_fetches.length(), 1)
    up.pc.tick_upstream_pulls(up.sess, relay, at, find)
    assert_true(up.pc.upstream_fetches.is_empty())
    assert_true(down.control_replies(0UL, at + 3000L).is_empty())
    let expected = if wt {
      @webtransport_h3.wt_app_code_to_h3(@wire.reset_internal_error.to_uint())
    } else {
      @wire.reset_internal_error
    }
    assert_true(down.client.take_events().contains(Reset(3UL, expected)))
  }
}

///|
test "failed FETCH admission consumes neither a proxy nor another bidirectional stream" {
  let relay = @relay.RelayEngine::new()
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let down = relay.add_peer().unwrap()
  let open = fn(up : RepairTestPeer) {
    open_upstream_fetch_proxy(
      down,
      0UL,
      0UL,
      repair_test_track,
      repair_test_params(),
      false,
      false,
      up.pc,
      up.sess,
      30000L,
      30UL,
      None,
    )
  }
  let no_credit = RepairTestPeer::new(relay, cert, credit=0UL)
  assert_false(open(no_credit))
  assert_true(no_credit.pc.upstream_fetches.is_empty())
  for limit in [32, 128] {
    let up = RepairTestPeer::new(relay, cert, credit=128UL, bind_setup=false)
    up.pc.moqt = @session.MoqtSession::new(Server, max_request_streams=limit)
    ignore(up.pc.moqt.build_setup())
    let setup = @session.MoqtSession::new(Client).build_setup()
    up.pc.moqt.on_uni_stream_data(2UL, setup[:], false, _ => ())
    ignore(up.pc.moqt.take_events())
    let admitted = limit.min(max_upstream_fetches_per_conn)
    for _ in 0..<admitted {
      assert_true(open(up))
    }
    assert_false(open(up))
    assert_eq(up.pc.upstream_fetches.length(), admitted)
    up.pc.fail_all_upstream_pulls(relay, 50000L, _ => None)
    assert_true(up.pc.upstream_fetches.is_empty())
  }
}

///|
test "fill streams apply location and order overrides and skip paused or future-only requests" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let relay = @relay.RelayEngine::new()
  let track = repair_test_track
  let owner = relay.add_peer().unwrap()
  ignore(
    relay.register_publisher(owner, track, 3UL, cache_mode=Windowed).unwrap(),
  )
  for group_id in [0UL, 1UL] {
    let obj = {
      ..repair_test_chunk(),
      group_id,
      object_id: 0UL,
      subgroup_id: 0UL,
    }
    ignore(relay.on_object_chunk(owner, obj, 10UL + group_id))
    relay.on_subgroup_finished(owner, 3UL, group_id, true)
  }
  let location = fn(filter_type, start_group) -> @wire.MessageParam {
    {
      ptype: @wire.param_location_filter,
      value: LocFilter({
        filter_type,
        start_group,
        start_object: 0UL,
        end_group_delta: 0UL,
        end_object: 0UL,
      }),
    }
  }
  let desc : @wire.MessageParam = {
    ptype: @wire.param_group_order,
    value: U8(b'\x02'),
  }
  let asc : @wire.MessageParam = {
    ptype: @wire.param_group_order,
    value: U8(b'\x01'),
  }
  let pause : @wire.MessageParam = {
    ptype: @wire.param_paused,
    value: U8(b'\x01'),
  }
  let any = location(@wire.loc_filter_none, 0UL)
  let next = location(@wire.loc_filter_next_object, 0UL)
  let now = location(@wire.loc_filter_relative_start, 1UL)
  let future = location(@wire.loc_filter_relative_start, 0UL)
  for
    i, (sub, fill, expected) in [
      ([], [], [0UL, 1UL]),
      ([desc], [any], [1UL, 0UL]),
      ([desc, any], [asc], [0UL, 1UL]),
      ([asc], [desc], [1UL, 0UL]),
      ([now], [], [1UL]),
      ([any], [next], []),
      ([pause], [any], []),
      ([future], [], []),
    ] {
    let viewer = RepairTestPeer::new(relay, cert)
    assert_true(
      relay.subscribe(viewer.pc.peer_id, 2UL, track, params=sub) is Ok(..),
    )
    viewer.pc.emit_fill_fetch_stream(
      viewer.sess,
      relay,
      2UL,
      4UL,
      track,
      fill,
      25UL,
    )
    while viewer.endpoint.poll_out(100000L) is Some((pkt, _)) {
      viewer.client.recv(pkt, 100000L)
    }
    let data = viewer.client.read(3UL)
    if expected.is_empty() {
      assert_true(data.is_empty(), msg="unexpected FILL for case \{i}")
    } else {
      guard @wire.parse_uni_stream_header(data[:])
        is Some((FetchStream(4UL), n)) else {
        fail("missing FILL for case \{i}")
      }
      let ids = []
      @wire.FetchReader::new(4UL, descending=expected[0] == 1UL).feed(
        data[n:],
        true,
        ch => if ch.status == @wire.obj_status_normal { ids.push(ch.group_id) },
      )
      assert_eq(ids, expected)
      assert_true(viewer.client.finished(3UL))
    }
  }
  let (_, descending, properties, invalid) = parse_fetch_params([
    desc,
    { ptype: @wire.param_track_property_filter, value: VarInt(0UL), },
  ])
  assert_true(descending && properties && invalid)
}
