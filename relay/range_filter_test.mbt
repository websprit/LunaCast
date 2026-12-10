///|
fn rf_make_param(
  ptype : UInt64,
  set_id : Byte,
  ranges : Array[@wire.FilterRange],
  property_type~ : UInt64? = None,
  is_remove~ : Bool = false,
) -> @wire.MessageParam {
  let raw = @wire.encode_range_filter({
    param_type: ptype,
    set_id,
    property_type,
    ranges,
    is_remove,
  }) catch {
    _ => b""
  }
  { ptype, value: @wire.LenBytes(raw), }
}

///|
fn rf_encode_int_prop(key : UInt64, val : UInt64) -> Bytes {
  let b = Buffer()
  @wire.encode_kvps(b, [IntPair(key, val)]) catch {
    _ => ()
  }
  b.to_bytes()
}

///|
test "relay range filters: MAX_FILTER_RANGES=0 rejects valid filter, default=16 enforces budget" {
  let disabled = @relay.RelayEngine::new(config={
    ..@relay.RelayConfig::default(),
    max_filter_ranges: 0,
  })
  let pub_p = disabled.add_peer().unwrap()
  let sub_p = disabled.add_peer().unwrap()
  let tr : @wire.FullTrackName = {
    track_ns: { parts: [b"rf"], },
    name: b"video",
  }
  ignore(disabled.register_publisher(pub_p, tr, 1UL, kind=Video))
  let valid_sg = rf_make_param(@wire.param_subgroup_filter, b'\x00', [
    { start: 0UL, end_inclusive: 0UL, },
  ])
  assert_true(
    disabled.subscribe(sub_p, 10UL, tr, params=[valid_sg])
    is Rejected(code~, ..) &&
    code == @wire.req_err_invalid_filter,
  )

  // Budget enforcement (> max_filter_ranges rejected; > 8 active SetIDs rejected).
  let small = @relay.RelayEngine::new(config={
    ..@relay.RelayConfig::default(),
    max_filter_ranges: 2,
  })
  let spub = small.add_peer().unwrap()
  let ssub = small.add_peer().unwrap()
  ignore(small.register_publisher(spub, tr, 1UL, kind=Video))
  let too_many = rf_make_param(@wire.param_subgroup_filter, b'\x00', [
    { start: 0UL, end_inclusive: 0UL, },
    { start: 2UL, end_inclusive: 2UL, },
    { start: 4UL, end_inclusive: 4UL, },
  ])
  assert_true(
    small.subscribe(ssub, 11UL, tr, params=[too_many]) is Rejected(code~, ..) &&
    code == @wire.req_err_invalid_filter,
  )

  // > 8 distinct SetIDs rejected even when max_filter_ranges is large.
  let eng = @relay.RelayEngine::new()
  let p1 = eng.add_peer().unwrap()
  let s1 = eng.add_peer().unwrap()
  ignore(eng.register_publisher(p1, tr, 1UL, kind=Video))
  let nine_sets : Array[@wire.MessageParam] = []
  for i = 0; i < 9; i = i + 1 {
    nine_sets.push(
      rf_make_param(@wire.param_subgroup_filter, i.to_byte(), [
        { start: i.to_uint64(), end_inclusive: i.to_uint64(), },
      ]),
    )
  }
  assert_true(
    eng.subscribe(s1, 12UL, tr, params=nine_sets) is Rejected(code~, ..) &&
    code == @wire.req_err_invalid_filter,
  )
}

///|
test "relay range filters: SetID AND/OR evaluation, REQUEST_UPDATE live update & remove" {
  let eng = @relay.RelayEngine::new()
  let pub_p = eng.add_peer().unwrap()
  let sub_p = eng.add_peer().unwrap()
  let tr : @wire.FullTrackName = {
    track_ns: { parts: [b"rf"], },
    name: b"svc",
  }
  let tid = eng
    .register_publisher(
      pub_p,
      tr,
      1UL,
      kind=Video,
      cache_mode=Windowed,
      cache_cap_bytes=65_536,
    )
    .unwrap()

  // Set 0: subgroup 0 AND priority <= 64
  // Set 1: subgroup 2 AND object property 0x20 == 7
  let params : Array[@wire.MessageParam] = [
    rf_make_param(@wire.param_subgroup_filter, b'\x00', [
      { start: 0UL, end_inclusive: 0UL, },
    ]),
    rf_make_param(@wire.param_priority_filter, b'\x00', [
      { start: 0UL, end_inclusive: 64UL, },
    ]),
    rf_make_param(@wire.param_subgroup_filter, b'\x01', [
      { start: 2UL, end_inclusive: 2UL, },
    ]),
    rf_make_param(
      @wire.param_object_property_filter,
      b'\x01',
      [{ start: 7UL, end_inclusive: 7UL, }],
      property_type=Some(0x20UL),
    ),
  ]
  assert_true(eng.subscribe(sub_p, 100UL, tr, params~, now_ms=10UL) is Ok(..))

  let mk_obj = fn(
    sg : UInt64,
    oid : UInt64,
    prio : Byte,
    props : Bytes,
  ) -> @relay.FastObjectRef {
    {
      track_id: tid,
      delivery: @wire.Subgroup,
      group_id: 1UL,
      subgroup_id: sg,
      object_id: oid,
      priority: prio,
      default_priority: false,
      status: @wire.obj_status_normal,
      subgroup_first_object: oid == 0UL,
      subgroup_end_of_group: false,
      meta: @loc.LocFastMeta::empty(),
      raw_props: props[:],
      payload_len: 3,
      offset: 0,
      payload: b"abc"[:],
      arrival_ms: 20UL,
    }
  }

  // Matches Set 0 (sg=0, oid=0, prio=32)
  assert_eq(eng.on_fast_object(mk_obj(0UL, 0UL, b'\x20', b""), 20UL), 1)
  // Fails Set 0 (sg=0, oid=1, prio=128) and fails Set 1 (sg!=2)
  assert_eq(eng.on_fast_object(mk_obj(0UL, 1UL, b'\x80', b""), 21UL), 0)
  // Fails Set 1 (sg=2, oid=2, missing prop 0x20)
  assert_eq(eng.on_fast_object(mk_obj(2UL, 2UL, b'\x80', b""), 22UL), 0)
  // Matches Set 1 (sg=2, oid=3, prop 0x20 == 7)
  let p7 = rf_encode_int_prop(0x20UL, 7UL)
  assert_eq(eng.on_fast_object(mk_obj(2UL, 3UL, b'\x80', p7), 23UL), 1)
  // Fails Set 1 (sg=2, oid=4, prop 0x20 == 8)
  let p8 = rf_encode_int_prop(0x20UL, 8UL)
  assert_eq(eng.on_fast_object(mk_obj(2UL, 4UL, b'\x80', p8), 24UL), 0)

  // REQUEST_UPDATE: remove PRIORITY_FILTER & OBJECT_PROPERTY_FILTER & SUBGROUP_FILTER (Length==0)
  assert_true(
    eng.update_subscription(sub_p, 100UL, [
      rf_make_param(@wire.param_priority_filter, b'\x00', [], is_remove=true),
      rf_make_param(
        @wire.param_object_property_filter,
        b'\x00',
        [],
        is_remove=true,
      ),
      rf_make_param(@wire.param_subgroup_filter, b'\x00', [], is_remove=true),
    ]),
  )
  // Now all objects pass again!
  assert_eq(eng.on_fast_object(mk_obj(9UL, 5UL, b'\xFF', b""), 30UL), 1)

  // FETCH with SUBGROUP_FILTER only returns cached subgroup 2 objects.
  let fbuf = Buffer()
  let flt : @wire.LocationFilter = {
    filter_type: @wire.loc_filter_absolute_start,
    start_group: 1UL,
    start_object: 0UL,
    end_group_delta: 0UL,
    end_object: 0UL,
  }
  let sg2 = rf_make_param(@wire.param_subgroup_filter, b'\x00', [
    { start: 2UL, end_inclusive: 2UL, },
  ])
  match
    eng.handle_fetch(sub_p, 200UL, tr, flt, now_ms=40UL, params=[sg2], fbuf) {
    ServedFromCache(objects_written~, ..) => assert_eq(objects_written, 3)
    _ => fail("expected ServedFromCache")
  }
}

///|
test "relay range filters: SUBSCRIBE_TRACKS filters live and future tracks by TRACK_PROPERTY_FILTER 0x29" {
  let eng = @relay.RelayEngine::new()
  let pub_p = eng.add_peer().unwrap()
  let sub_p = eng.add_peer().unwrap()
  let ns : @wire.TrackNamespace = { parts: [b"room1"], }
  let tr_hd : @wire.FullTrackName = { track_ns: ns, name: b"hd", }
  let tr_sd : @wire.FullTrackName = { track_ns: ns, name: b"sd", }
  let tr_4k : @wire.FullTrackName = { track_ns: ns, name: b"4k", }

  ignore(
    eng.register_publisher(pub_p, tr_hd, 1UL, track_properties=[
      IntPair(0x100UL, 720UL),
    ]),
  )
  ignore(
    eng.register_publisher(pub_p, tr_sd, 2UL, track_properties=[
      IntPair(0x100UL, 360UL),
    ]),
  )

  let matched : Array[Bytes] = []
  let tp_filter = rf_make_param(
    @wire.param_track_property_filter,
    b'\x00',
    [{ start: 720UL, end_inclusive: 2160UL, }],
    property_type=Some(0x100UL),
  )
  assert_true(
    eng.subscribe_tracks(sub_p, 50UL, ns, params=[tp_filter], on_downstream=fn(
      ev,
    ) {
      if ev is InitiatePublish(track~, ..) {
        matched.push(track.name)
      }
    })
    is Ok(..),
  )
  assert_eq(matched, [b"hd"])

  // Future published track matching 0x29 auto-binds; non-matching does not.
  ignore(
    eng.register_publisher(
      pub_p,
      tr_4k,
      3UL,
      track_properties=[IntPair(0x100UL, 2160UL)],
      on_downstream=fn(ev) {
        if ev is InitiatePublish(track~, ..) {
          matched.push(track.name)
        }
      },
    ),
  )
  assert_eq(matched, [b"hd", b"4k"])
}
