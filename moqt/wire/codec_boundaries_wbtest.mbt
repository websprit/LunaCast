///|
fn rejects_wire(
  code : UInt64,
  action : () -> Unit raise WireError,
) -> Unit raise {
  action() catch {
    WireError(actual, message) => {
      assert_eq(actual, code, msg=message)
      return
    }
  }
  fail("accepted malformed input")
}

///|
test "vi64 direct writer preserves sentinels and canonical bytes at every width" {
  for
    value in [
      0UL, 127UL, 128UL, 16383UL, 16384UL, 0x1fffffUL, 0x200000UL, 0xfffffffUL, 0x10000000UL,
      0x07ffffffffUL, 0x0800000000UL, 0x03ffffffffffUL, 0x040000000000UL, 0x01ffffffffffffUL,
      0x02000000000000UL, 0xffffffffffffffUL, 0x0100000000000000UL, 0xffffffffffffffffUL,
    ] {
    let output = FixedArray::make(11, b'\xaa')
    let end = put_varint_into(output, 1, value)
    assert_eq(end, varint_size(value) + 1)
    assert_eq((output[0], output[end]), (b'\xaa', b'\xaa'))
    let expected = Buffer()
    write_varint(expected, value)
    let encoded = Bytes::makei(end - 1, i => output[i + 1])
    assert_eq(encoded, expected.to_bytes())
    assert_eq(decode_varint(encoded), Some((value, end - 1)))
  }
}

///|
test "range filters reject invalid scope, ordering, truncation and overflow" {
  let range : FilterRange = { start: 1UL, end_inclusive: 2UL, }
  let top : FilterRange = { start: 1UL, end_inclusive: 0xffffffffffffffffUL, }
  let base : RangeFilterSpec = {
    param_type: param_objectid_filter,
    set_id: b'\x01',
    property_type: None,
    ranges: [range],
    is_remove: false,
  }
  for
    bad in [
      { ..base, param_type: 0UL, },
      { ..base, param_type: param_object_property_filter, },
      {
        ..base,
        param_type: param_track_property_filter,
        property_type: Some(3UL),
      },
      { ..base, property_type: Some(2UL), },
      { ..base, ranges: [], },
      { ..base, ranges: [range, range], },
      { ..base, ranges: [top, range], },
      {
        ..base,
        param_type: param_priority_filter,
        ranges: [{ ..range, end_inclusive: 256UL, }],
      },
    ] {
    rejects_wire(req_err_invalid_filter, () => ignore(encode_range_filter(bad)))
  }
  let overflow = Buffer()
  overflow.write_byte(b'\x01')
  write_varint(overflow, 1UL)
  write_varint(overflow, 0xffffffffffffffffUL)
  for
    pair in [
      (0UL, b""),
      (param_object_property_filter, b"\x00"),
      (param_track_property_filter, b"\x00\x80"),
      (param_objectid_filter, b"\x00\x80"),
      (param_objectid_filter, b"\x00\x00\x80"),
      (param_objectid_filter, overflow.to_bytes()),
      (param_priority_filter, b"\x00\x80\xff\x01"),
    ] {
    rejects_wire(req_err_invalid_filter, () => {
      ignore(decode_range_filter(pair.0, pair.1))
    })
  }
  rejects_wire(req_err_invalid_filter, () => {
    ignore(decode_range_filter(base.param_type, b"\x00\x01", max_ranges=0))
  })
  // A malformed suffix invalidates an earlier match.
  assert_false(property_in_ranges(b"\x02\x01\xff", 2UL, [range]))
}

///|
test "token aliases, KVP types and control length budgets" {
  for op in [auth_alias_delete, auth_alias_use_alias, auth_alias_use_value] {
    let raw = Buffer()
    write_varint(raw, op)
    raw.write_byte(b'\x80')
    rejects_wire(err_malformed_auth_token, () => {
      ignore(decode_auth_token(raw.to_bytes()))
    })
  }
  let invalid : Array[KeyValuePair] = [
    IntPair(1UL, 2UL),
    BytesPair(2UL, b""),
    BytesPair(3UL, Bytes::make(65536, 0)),
  ]
  for kvp in invalid {
    rejects_wire(err_malformed_key_value, () => encode_kvps(Buffer(), [kvp]))
  }
  rejects_wire(err_invalid_track_namespace, () => {
    ignore(
      encode_control_msg(PublishSkipped(suffix={ parts: [b""], }, name=b"v")),
    )
  })
  rejects_wire(err_field_length_exceeded, () => {
    ignore(
      encode_control_msg(
        PublishSkipped(suffix={ parts: [Bytes::make(4096, 0)], }, name=b"v"),
      ),
    )
  })
  rejects_wire(err_field_length_exceeded, () => {
    ignore(
      encode_control_msg(
        Goaway(new_session_uri=Bytes::make(8193, 0), timeout_ms=0UL),
      ),
    )
  })
  rejects_wire(err_field_length_exceeded, () => {
    ignore(
      encode_control_msg(RequestUpdate(request_id=0UL, params=[]), max_body=1),
    )
  })
  let ns = Buffer()
  write_varint(ns, 2UL)
  write_len_bytes(ns, Bytes::make(4096, 0))
  write_len_bytes(ns, b"x")
  rejects_wire(err_field_length_exceeded, () => {
    ignore(Cursor::new(ns.to_bytes(), err_malformed_message).track_ns())
  })
}

///|
test "control codecs preserve namespace updates and reject invalid parameter types" {
  let prefix : TrackNamespace = { parts: [b"room", b"a"], }
  let none : LocationFilter = {
    filter_type: 5UL,
    start_group: 0UL,
    start_object: 0UL,
    end_group_delta: 0UL,
    end_object: 0UL,
  }
  let msgs : Array[ControlMsg] = [
    SubscribeTracks(request_id=2UL, prefix~, params=[]),
    RequestUpdate(request_id=4UL, params=[
      { ptype: param_track_namespace_prefix, value: Namespace(prefix), },
    ]),
    PublishSkipped(suffix=prefix, name=b"audio"),
    PublishStateNotify(params=[
      { ptype: param_location_filter, value: LocFilter(none), },
    ]),
  ]
  for msg in msgs {
    let raw = encode_control_msg(msg)
    assert_eq(decode_control_msg(raw), Some((msg, raw.length())))
    if msg is PublishSkipped(..) {
      assert_eq(msg.request_id(), None)
    }
  }
  let invalid : Array[MessageParam] = [
    { ptype: param_group_order, value: U8(b'\x00'), },
    { ptype: param_group_order, value: VarInt(1UL), },
    {
      ptype: param_location_filter,
      value: LocFilter({ ..none, filter_type: 91UL, }),
    },
    { ptype: 0xffffUL, value: VarInt(1UL), },
  ]
  for p in invalid {
    rejects_wire(err_invalid_parameter, () => {
      write_param_value(Buffer(), msg_subscribe, p)
    })
  }
  rejects_wire(err_invalid_parameter, () => {
    write_param_value(Buffer(), param_fill_parameters, {
      ptype: param_fill_parameters,
      value: Nested([]),
    })
  })
  let group : MessageParam = { ptype: param_group_order, value: U8(b'\x01'), }
  rejects_wire(err_invalid_parameter, () => {
    encode_params(Buffer(), msg_subscribe, [group, group])
  })
}
