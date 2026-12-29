///|
fn exact_fetch_filter(
  ptype : UInt64,
  x : UInt64,
  property_type? : UInt64,
  set_id~ : Byte = 0,
) -> @wire.MessageParam raise @wire.WireError {
  let raw = @wire.encode_range_filter({
    param_type: ptype,
    set_id,
    property_type,
    ranges: [{ start: x, end_inclusive: x, }],
    is_remove: false,
  })
  { ptype, value: LenBytes(raw), }
}

///|
test "FETCH combines predicates inside a filter set and accepts alternatives from another set" {
  let item : FetchObject = {
    group_id: 2UL,
    subgroup_id: 0UL,
    object_id: 1UL,
    properties: b"\x02\x01",
    payload: b"x",
  }
  let oid = exact_fetch_filter(@wire.param_objectid_filter, 1UL)
  let priority = exact_fetch_filter(@wire.param_priority_filter, 128UL)
  let prop = exact_fetch_filter(
    @wire.param_object_property_filter,
    1UL,
    property_type=2UL,
  )
  let other = exact_fetch_filter(@wire.param_objectid_filter, 2UL, set_id=1)
  let selection = FetchSelection::parse([oid, priority, prop, other])
  assert_true(selection.matches(item))
  assert_false(selection.matches({ ..item, properties: b"\x02\x02", }))
  assert_true(selection.matches({ ..item, properties: b"", object_id: 2UL, }))
  assert_false(selection.matches({ ..item, object_id: 3UL, }))
  let low = exact_fetch_filter(@wire.param_priority_filter, 0UL)
  assert_false(FetchSelection::parse([low]).matches(item))
}

///|
test "FETCH distinguishes invalid locations from invalid filters before publishing any media" {
  let duplicate = exact_fetch_filter(@wire.param_objectid_filter, 1UL)
  let relative : @wire.MessageParam = {
    ptype: @wire.param_location_filter,
    value: LocFilter({
      filter_type: @wire.loc_filter_relative_start,
      start_group: 0UL,
      start_object: 0UL,
      end_group_delta: 0UL,
      end_object: 0UL,
    }),
  }
  let bad : Array[(Array[@wire.MessageParam], UInt64)] = [
    ([relative], @wire.req_err_invalid_range),
    ([{ ..relative, value: VarInt(1UL), }], @wire.req_err_invalid_range),
    (
      [{ ptype: @wire.param_track_property_filter, value: LenBytes(b""), }],
      @wire.req_err_invalid_filter,
    ),
    ([duplicate, duplicate], @wire.req_err_invalid_filter),
  ]
  for (params, code) in bad {
    ignore(FetchSelection::parse(params)) catch {
      e => {
        assert_eq(e.code(), code)
        continue
      }
    }
    fail("unexpected valid filter")
  }
}

///|
async test "a live-only publisher and a cache miss return distinct FETCH errors with FIN" {
  let c = subscribed_test_client(false)
  defer c.close()
  let track : @wire.FullTrackName = {
    track_ns: { parts: [b"room"], },
    name: b"camera",
  }
  for i, expected in [@wire.req_err_not_supported, @wire.req_err_invalid_range] {
    if i == 1 {
      c.set_fetch_object_responder((_, _, _) => [])
    }
    let sid = (4 * i + 1).to_uint64()
    let req = @wire.encode_control_msg(
      Fetch(request_id=(i * 2 + 1).to_uint64(), track~, params=[]),
    )
    c.moqt.on_bidi_stream_data(sid, req[:], true)
    c.consume_session_batch()
    let actions = c.moqt.take_actions()
    guard actions is [WriteStream(sent, raw, true), ReleaseStream(released)] else {
      fail("expected a final FETCH response and stream release")
    }
    assert_eq(released, sid)
    assert_eq(sent, sid)
    guard @wire.decode_control_msg(raw[:])
      is Some((RequestError(error_code~, ..), used)) else {
      fail("expected REQUEST_ERROR")
    }
    assert_eq(used, raw.length())
    assert_eq(error_code, expected)
  }
}

///|
async test "an overflowing receive queue releases incomplete reassembly state" {
  let c = subscribed_test_client(false)
  defer c.close()
  let part : @wire.ObjectChunk = {
    delivery: Subgroup,
    track_alias: 7UL,
    request_id: 0UL,
    group_id: 2UL,
    subgroup_id: 0UL,
    object_id: 1UL,
    priority: 128,
    default_priority: false,
    end_of_group: false,
    status: @wire.obj_status_normal,
    properties: b""[:],
    payload_len: 2,
    offset: 0,
    data: b"a"[:],
  }
  assert_true(
    c.ingest_chunk(7UL, {
      ..part,
      payload_len: max_client_reassembly_bytes + 1,
    }),
  )
  assert_eq(c.partial_rx_bytes, 0)
  assert_true(c.ingest_chunk(7UL, part))
  assert_eq(c.partial_rx_bytes, 2)
  let single = { ..part, payload_len: 1, }
  assert_true(c.ingest_chunk(11UL, single))
  let first = c.received_objects[0]
  for _ in 1..<max_client_received_objects {
    c.received_objects.push(first)
  }
  assert_true(c.ingest_chunk(7UL, { ..part, offset: 1, }))
  assert_eq(c.partial_rx_bytes, 0)
  assert_true(c.partial_rx.is_empty())
  assert_eq(c.take_received_objects().length(), max_client_received_objects)
  assert_true(c.ingest_chunk(15UL, single))
  assert_eq(c.take_received_objects().length(), 1)
}
