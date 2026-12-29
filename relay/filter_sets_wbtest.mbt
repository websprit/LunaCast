///|
fn filter_param(
  ptype : UInt64,
  set : Byte,
  property~ : UInt64? = None,
) -> @wire.MessageParam raise {
  let raw = @wire.encode_range_filter({
    param_type: ptype,
    set_id: set,
    property_type: property,
    is_remove: false,
    ranges: [{ start: 2UL, end_inclusive: 4UL, }],
  })
  { ptype, value: LenBytes(raw), }
}

///|
test "filter compilation rejects repeated keys, remove conflicts and aggregate limits before updating state" {
  let obj = filter_param(@wire.param_objectid_filter, 1)
  let tr = filter_param(
    @wire.param_track_property_filter,
    1,
    property=Some(2UL),
  )
  let rm : @wire.MessageParam = { ptype: obj.ptype, value: LenBytes(b""), }
  for
    params in [
      [obj, obj],
      [rm, rm],
      [rm, obj],
      [obj, rm],
      [{ ..obj, value: U8(2), }],
      [tr],
    ] {
    assert_true(
      compile_or_update_range_filters(params, None, 8, allow_remove=true)
      is Err(code) &&
      code == @wire.req_err_invalid_filter,
    )
  }
  assert_true(compile_or_update_range_filters([rm], None, 8) is Err(_))
  assert_true(
    compile_or_update_range_filters([obj, tr], None, 1, allow_track_prop=true)
    is Err(_),
  )
  let many : Array[@wire.MessageParam] = []
  for i in 0..<=max_active_filter_sets {
    many.push(filter_param(obj.ptype, i.to_byte()))
  }
  assert_true(compile_or_update_range_filters(many, None, 16) is Err(_))
}

///|
test "incremental filters clone the base and remove just the requested predicates" {
  let obj = filter_param(@wire.param_objectid_filter, 1)
  let tr = filter_param(
    @wire.param_track_property_filter,
    1,
    property=Some(8UL),
  )
  let pause : @wire.MessageParam = { ptype: @wire.param_paused, value: U8(0), }
  let params = [obj, pause, tr]
  guard compile_or_update_range_filters(params, None, 4, allow_track_prop=true)
    is Ok((Some(base), true)) else {
    fail("initial filter")
  }
  let empty = b""[:]
  assert_false(base.matches_object(0UL, 1UL, 0, empty))
  assert_true(base.matches_object(0UL, 4UL, 0, empty))
  assert_false(
    base.matches_track_properties([
      BytesPair(@wire.prop_immutable_properties, b"\xff"),
    ]),
  )
  let props : Array[@wire.KeyValuePair] = [IntPair(8UL, 3UL)]
  assert_true(base.matches_track_properties(props))
  assert_eq(
    project_subscribe_tracks_params_for_track([obj, pause], Some(base), props),
    [obj, pause],
  )
  assert_eq(
    project_subscribe_tracks_params_for_track([obj, pause], Some(base), []),
    [pause],
  )
  let remove_obj = { ..obj, value: @wire.LenBytes(b""), }
  guard compile_or_update_range_filters(
      [remove_obj],
      Some(base),
      4,
      allow_remove=true,
    )
    is Ok((Some(track_only), true)) else {
    fail("object removal")
  }
  assert_true(track_only.matches_object(0UL, 1UL, 0, empty))
  assert_eq(
    project_subscribe_tracks_params_for_track(params, Some(track_only), props),
    [pause],
  )
  let remove_tr = { ..tr, value: @wire.LenBytes(b""), }
  guard compile_or_update_range_filters(
      [remove_tr],
      Some(base),
      4,
      allow_remove=true,
      allow_track_prop=true,
    )
    is Ok((Some(object_only), true)) else {
    fail("track removal")
  }
  assert_true(object_only.matches_track_properties([]))
  assert_false(object_only.matches_object(0UL, 1UL, 0, empty))
  assert_false(base.matches_track_properties([]))
  assert_false(base.matches_object(0UL, 1UL, 0, empty))
  let alternate = filter_param(
    @wire.param_track_property_filter,
    2,
    property=Some(8UL),
  )
  guard compile_or_update_range_filters(
      [obj, alternate],
      None,
      4,
      allow_track_prop=true,
    )
    is Ok((Some(either), true)) else {
    fail("OR sets")
  }
  assert_true(either.matches_object(0UL, 1UL, 0, empty))
}

///|
test "property updates replace a matching key without duplicating it or affecting other keys" {
  let props : Array[PropRangeFilter] = []
  for key in [2UL, 4UL, 2UL] {
    let start = props.length().to_uint64()
    upsert_prop_filter(props, key, [{ start, end_inclusive: start, }])
  }
  assert_eq(props.length(), 2)
  assert_eq(props[0].ranges[0].start, 2UL)
  assert_eq(props[1].ranges[0].start, 1UL)
}
