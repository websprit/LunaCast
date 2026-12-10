///|
test "range filter codec: encode/decode round-trip for 0x25..0x29 and open-ended ranges" {
  let sg : @wire.RangeFilterSpec = {
    param_type: @wire.param_subgroup_filter,
    set_id: b'\x01',
    property_type: None,
    ranges: [
      { start: 0UL, end_inclusive: 2UL, },
      { start: 5UL, end_inclusive: 5UL, },
      { start: 10UL, end_inclusive: 0xFFFF_FFFF_FFFF_FFFFUL, },
    ],
    is_remove: false,
  }
  let raw_sg = @wire.encode_range_filter(sg)
  let dec_sg = @wire.decode_range_filter(@wire.param_subgroup_filter, raw_sg[:])
  assert_eq(dec_sg, sg)

  // Literal IETF draft-23 §range-filter-structure wire example: ranges 3-5 and 10-15 -> [SetID=0, 3, 2, 5, 5].
  let ietf_ex : @wire.RangeFilterSpec = {
    param_type: @wire.param_subgroup_filter,
    set_id: b'\x00',
    property_type: None,
    ranges: [
      { start: 3UL, end_inclusive: 5UL, },
      { start: 10UL, end_inclusive: 15UL, },
    ],
    is_remove: false,
  }
  assert_eq(@wire.encode_range_filter(ietf_ex), b"\x00\x03\x02\x05\x05")
  assert_eq(
    @wire.decode_range_filter(
      @wire.param_subgroup_filter,
      b"\x00\x03\x02\x05\x05"[:],
    ),
    ietf_ex,
  )

  // Priority open-ended resolves end_inclusive to 255.
  let pr : @wire.RangeFilterSpec = {
    param_type: @wire.param_priority_filter,
    set_id: b'\x02',
    property_type: None,
    ranges: [{ start: 64UL, end_inclusive: 0xFFFF_FFFF_FFFF_FFFFUL, }],
    is_remove: false,
  }
  let raw_pr = @wire.encode_range_filter(pr)
  let dec_pr = @wire.decode_range_filter(@wire.param_priority_filter, raw_pr[:])
  assert_eq(dec_pr.ranges.length(), 1)
  assert_eq(dec_pr.ranges[0].start, 64UL)
  assert_eq(dec_pr.ranges[0].end_inclusive, 255UL)

  // Object property filter with even PropertyType (0x02).
  let op : @wire.RangeFilterSpec = {
    param_type: @wire.param_object_property_filter,
    set_id: b'\x00',
    property_type: Some(0x02UL),
    ranges: [{ start: 100UL, end_inclusive: 200UL, }],
    is_remove: false,
  }
  let raw_op = @wire.encode_range_filter(op)
  assert_eq(
    @wire.decode_range_filter(@wire.param_object_property_filter, raw_op[:]),
    op,
  )

  // Empty LenBytes encodes/decodes as REQUEST_UPDATE remove.
  let rm : @wire.RangeFilterSpec = {
    param_type: @wire.param_subgroup_filter,
    set_id: b'\x00',
    property_type: None,
    ranges: [],
    is_remove: true,
  }
  let raw_rm = @wire.encode_range_filter(rm)
  assert_eq(raw_rm.length(), 0)
  let dec_rm = @wire.decode_range_filter(@wire.param_subgroup_filter, raw_rm[:])
  assert_true(dec_rm.is_remove)
  assert_true(dec_rm.ranges.is_empty())
}

///|
test "range filter codec: multiple SetIDs round-trip in SUBSCRIBE control message" {
  let f0 = @wire.encode_range_filter({
    param_type: @wire.param_subgroup_filter,
    set_id: b'\x00',
    property_type: None,
    ranges: [{ start: 0UL, end_inclusive: 0UL, }],
    is_remove: false,
  })
  let f1 = @wire.encode_range_filter({
    param_type: @wire.param_subgroup_filter,
    set_id: b'\x01',
    property_type: None,
    ranges: [{ start: 2UL, end_inclusive: 3UL, }],
    is_remove: false,
  })
  let msg = @wire.ControlMsg::Subscribe(
    request_id=0UL,
    track={ track_ns: { parts: [b"room"], }, name: b"video", },
    params=[
      { ptype: @wire.param_subgroup_filter, value: @wire.LenBytes(f0), },
      { ptype: @wire.param_subgroup_filter, value: @wire.LenBytes(f1), },
    ],
  )
  let wire = @wire.encode_control_msg(msg)
  let cr = @wire.ControlReader::new()
  let mut decoded_params : Array[@wire.MessageParam] = []
  cr.feed(wire[:], true, fn(m) {
    match m {
      @wire.ControlMsg::Subscribe(params~, ..) => decoded_params = params
      _ => ()
    }
  })
  assert_eq(decoded_params.length(), 2)
}

///|
test "range filter codec: rejects odd property type, priority > 255, missing range, overflow" {
  // Odd PropertyType (0x03) MUST fail with INVALID_FILTER.
  let odd_res : Result[@wire.RangeFilterSpec, @wire.WireError] = Ok(
    @wire.decode_range_filter(
      @wire.param_object_property_filter,
      b"\x00\x03\x01"[:],
    ),
  ) catch {
    e => Err(e)
  }
  assert_true(
    odd_res is Err(@wire.WireError(code, _)) &&
    code == @wire.req_err_invalid_filter,
  )

  // PRIORITY_FILTER value 256 MUST fail.
  let prio_buf = Buffer()
  prio_buf.write_byte(b'\x00')
  @wire.write_varint(prio_buf, 256UL)
  let prio_res : Result[@wire.RangeFilterSpec, @wire.WireError] = Ok(
    @wire.decode_range_filter(
      @wire.param_priority_filter,
      prio_buf.to_bytes()[:],
    ),
  ) catch {
    e => Err(e)
  }
  assert_true(
    prio_res is Err(@wire.WireError(code, _)) &&
    code == @wire.req_err_invalid_filter,
  )

  // SetID only with no Range MUST fail.
  let empty_range : Result[@wire.RangeFilterSpec, @wire.WireError] = Ok(
    @wire.decode_range_filter(@wire.param_subgroup_filter, b"\x00"[:]),
  ) catch {
    e => Err(e)
  }
  assert_true(
    empty_range is Err(@wire.WireError(code, _)) &&
    code == @wire.req_err_invalid_filter,
  )

  // Delta overflow on Range End MUST fail.
  let ovf = Buffer()
  ovf.write_byte(b'\x00')
  @wire.write_varint(ovf, 0x3FFF_FFFF_FFFF_FFFFUL)
  @wire.write_varint(ovf, 0x3FFF_FFFF_FFFF_FFFFUL)
  @wire.write_varint(ovf, 0x3FFF_FFFF_FFFF_FFFFUL)
  @wire.write_varint(ovf, 0x3FFF_FFFF_FFFF_FFFFUL)
  @wire.write_varint(ovf, 0x3FFF_FFFF_FFFF_FFFFUL)
  let ovf_res : Result[@wire.RangeFilterSpec, @wire.WireError] = Ok(
    @wire.decode_range_filter(@wire.param_objectid_filter, ovf.to_bytes()[:]),
  ) catch {
    e => Err(e)
  }
  assert_true(
    ovf_res is Err(@wire.WireError(code, _)) &&
    code == @wire.req_err_invalid_filter,
  )

  // `max_ranges` cap aborts O(1) before allocating excess FilterRange elements.
  let many = Buffer()
  many.write_byte(b'\x00')
  for _i = 0; _i < 10; _i = _i + 1 {
    @wire.write_varint(many, 1UL)
    @wire.write_varint(many, 0UL)
  }
  let many_res : Result[@wire.RangeFilterSpec, @wire.WireError] = Ok(
    @wire.decode_range_filter(
      @wire.param_subgroup_filter,
      many.to_bytes()[:],
      max_ranges=4,
    ),
  ) catch {
    e => Err(e)
  }
  assert_true(
    many_res is Err(@wire.WireError(code, _)) &&
    code == @wire.req_err_invalid_filter,
  )
}
