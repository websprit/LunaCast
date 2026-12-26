///|
let abi_track : @wire.FullTrackName = {
  track_ns: { parts: [b"room", b"sample", b"alice"], },
  name: b"video",
}

///|
fn stage_abi_track() -> Unit {
  lunacast_in_reset()
  let buf = Buffer()
  encode_track_name_le(buf, abi_track)
  for b in buf.to_bytes() {
    lunacast_in_push_byte(b.to_int())
  }
}

///|
fn setup_abi_client(handle : Int32, publisher : Bool) -> LunaClient raise {
  let cli = get_client(handle).unwrap()
  cli.on_uni_data(3UL, @wire.encode_control_msg(Setup([]))[:], false)
  let reply : @wire.ControlMsg = if publisher {
    assert_eq(cli.publish_track(abi_track, 7UL), Some(0UL))
    RequestOk(params=[], track_properties=[])
  } else {
    assert_eq(cli.subscribe_track(abi_track), Some(0UL))
    SubscribeOk(track_alias=0UL, params=[], track_properties=[])
  }
  ignore(cli.take_actions())
  cli.on_bidi_data(0UL, @wire.encode_control_msg(reply)[:], false)
  ignore(cli.take_events())
  cli
}

///|
test "repair exports consume staged inputs, reject stale handles and cancel by FETCH ID" {
  lunacast_in_reset()
  let handle = lunacast_client_new(0, 60)
  defer ignore(lunacast_client_free(handle))
  let cli = setup_abi_client(handle, false)
  stage_abi_track()
  assert_eq(lunacast_client_request_repair(-1, 42L, 5L), -1L)
  assert_true(take_in_bytes().is_empty())
  lunacast_in_push_byte(3)
  assert_eq(lunacast_client_request_repair(handle, 42L, 5L), -1L)
  stage_abi_track()
  assert_eq(lunacast_client_request_repair(handle, 42L, 0L), -1L)
  stage_abi_track()
  let sid = lunacast_client_request_repair(handle, 42L, 5L)
  assert_eq(sid, 4L)
  let target = cli.repair_rx[4UL].target
  assert_eq(target.group_id, 42UL)
  assert_eq(target.object_id, 5UL)
  assert_eq(target.owner, 0UL)
  stage_abi_track()
  assert_eq(lunacast_client_request_repair(handle, 42L, 5L), -1L)
  assert_eq(lunacast_client_cancel_repair(-1, sid), 0)
  assert_eq(lunacast_client_cancel_repair(handle, 0L), 0)
  assert_eq(lunacast_client_cancel_repair(handle, sid), 1)
  assert_eq(lunacast_client_cancel_repair(handle, sid), 0)
  assert_eq(lunacast_client_request_group(-1, 0L, 43L), 0)
  assert_eq(lunacast_client_request_group(handle, sid, 43L), 0)
  assert_eq(lunacast_client_request_group(handle, 0L, 43L), 1)
}

///|
test "publisher repair export sends one response and consumes bytes on every exit" {
  lunacast_in_reset()
  let handle = lunacast_client_new(1, 60)
  defer ignore(lunacast_client_free(handle))
  let cli = setup_abi_client(handle, true)
  lunacast_in_push_byte(7)
  assert_eq(lunacast_client_respond_repair(-1, 1L, 123L), 0)
  assert_true(take_in_bytes().is_empty())
  let request = @wire.encode_control_msg(
    Fetch(request_id=1UL, track=abi_track, params=[
      {
        ptype: @wire.param_location_filter,
        value: LocFilter({
          filter_type: @wire.loc_filter_absolute_range,
          start_group: 42UL,
          start_object: 5UL,
          end_group_delta: 0UL,
          end_object: 5UL,
        }),
      },
    ]),
  )
  cli.on_bidi_data(1UL, request[:], true)
  assert_true(
    cli.take_events() is [RepairRequested(group_id=42UL, object_id=5UL, ..)],
  )
  lunacast_in_push_u32(0x04030201U, 4)
  assert_eq(lunacast_client_respond_repair(handle, 1L, 123L), 1)
  assert_true(take_in_bytes().is_empty())
  assert_true(
    cli.take_actions()
    is [
      WriteStream(stream_id=1UL, fin=true, ..),
      OpenUniDataStream(fin=true, ..),
    ],
  )
  assert_eq(lunacast_client_respond_repair(handle, 1L, 123L), 0)
}
