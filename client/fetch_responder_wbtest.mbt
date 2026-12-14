///|
test "upstream FETCH retains archived metadata and applies both endpoints and group order" {
  let params : Array[@wire.MessageParam] = [
    {
      ptype: @wire.param_location_filter,
      value: @wire.LocFilter({
        filter_type: @wire.loc_filter_absolute_range,
        start_group: 2UL,
        start_object: 1UL,
        end_group_delta: 1UL,
        end_object: 1UL,
      }),
    },
    { ptype: @wire.param_group_order, value: @wire.U8(b'\x02'), },
  ]
  let item : FetchObject = {
    group_id: 2UL,
    subgroup_id: 7UL,
    object_id: 1UL,
    properties: b"\x02\x01",
    payload: b"media",
  }
  let rows : Array[FetchObject] = [
    { ..item, object_id: 0UL, },
    item,
    item,
    { ..item, group_id: 3UL, },
    { ..item, group_id: 3UL, object_id: 0UL, },
    { ..item, group_id: 3UL, object_id: 2UL, },
    { ..item, group_id: 4UL, },
  ]
  let raw = encode_fetch_response(6UL, params, rows)
  guard @wire.parse_uni_stream_header(raw[:]) is Some((FetchStream(6UL), off)) else {
    fail("missing FETCH stream header")
  }
  let got = []
  @wire.FetchReader::new(6UL, descending=true).feed(raw[off:], true, ch => {
    got.push(
      (
        ch.group_id,
        ch.subgroup_id,
        ch.object_id,
        ch.properties.to_owned(),
        ch.data.to_owned(),
      ),
    )
  })
  assert_eq(got, [
    (3UL, 7UL, 0UL, item.properties, item.payload),
    (3UL, 7UL, 1UL, item.properties, item.payload),
    (2UL, 7UL, 1UL, item.properties, item.payload),
  ])
}

///|
test "FETCH rejects empty results and invalid group ends before accepting a request" {
  let params : Array[@wire.MessageParam] = [
    {
      ptype: @wire.param_location_filter,
      value: @wire.LocFilter({
        filter_type: @wire.loc_filter_absolute_group_end,
        start_group: 0xFFFF_FFFF_FFFF_FFFFUL,
        start_object: 0UL,
        end_group_delta: 1UL,
        end_object: 0UL,
      }),
    },
  ]
  assert_true((Some(FetchSelection::parse(params)) catch { _ => None }) is None)
  assert_true(
    (Some(encode_fetch_response(0UL, [], [])) catch { _ => None }) is None,
  )
}

///|
test "upstream FETCH applies range filters to the original subgroup" {
  let filter = @wire.encode_range_filter({
    param_type: @wire.param_subgroup_filter,
    set_id: b'\x01',
    property_type: None,
    ranges: [{ start: 5UL, end_inclusive: 7UL, }],
    is_remove: false,
  })
  let selection = FetchSelection::parse([
    { ptype: @wire.param_subgroup_filter, value: @wire.LenBytes(filter), },
  ])
  let item : FetchObject = {
    group_id: 9UL,
    subgroup_id: 7UL,
    object_id: 1UL,
    properties: b"",
    payload: b"a",
  }
  assert_true(selection.matches(item))
  assert_false(selection.matches({ ..item, subgroup_id: 8UL, }))
}
