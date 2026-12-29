///|
test "a failed pause update cannot consume a pending alias deletion or reserve a new registration" {
  let c = connected_sdk(token=b"old")
  let sub = sdk_bind(c, 7UL)
  assert_true(c.auth_state is Confirmed(alias_id=1UL))
  c.rotate_auth_jwt(b"new")
  assert_false(c.update_subscription_pause(404UL, true))
  assert_true(c.auth_state is Unregistered)
  assert_eq(c.pending_delete_aliases, [1UL])
  assert_eq(c.take_actions(), [])
  assert_true(c.update_subscription_pause(sub, true))
  assert_true(c.auth_state is RegisterInFlight(stream_id=0UL, alias_id=2UL))
  assert_eq(c.pending_delete_aliases, [])
  c.on_bidi_data(
    sub,
    @wire.encode_control_msg(RequestOk(params=[], track_properties=[]))[:],
    false,
  )
  assert_true(c.auth_state is Confirmed(alias_id=2UL))
}

///|
test "an update error followed by PUBLISH_DONE and FIN always reclaims partial media" {
  let error = @wire.encode_control_msg(
    RequestError(
      error_code=@wire.req_err_unavailable,
      retry_interval_ms=0UL,
      reason=b"denied",
      details=[],
    ),
  )
  let done = @wire.encode_control_msg(
    PublishDone(
      status_code=@wire.pub_done_update_failed,
      stream_count=1UL,
      reason=b"denied",
    ),
  )
  for how in ["together", "split", "reset"] {
    let c = connected_sdk()
    let sid = sdk_bind(c, 7UL)
    let packet = LunaClient::new().publish_loc_frame(
      7UL,
      1UL,
      0UL,
      b"frame"[:],
      timestamp_us=1UL,
    )
    c.on_uni_data(7UL, packet[:packet.length() - 2], false)
    assert_eq(c.rx_partial_buffered_bytes(), 3)
    assert_true(c.update_subscription_pause(sid, true))
    ignore(c.take_actions())
    if how == "together" {
      c.on_bidi_data(sid, (error + done)[:], true)
    } else {
      c.on_bidi_data(sid, error[:], false)
      assert_true(c.request_repair(abi_track, 1UL, 1UL) is None)
      if how == "split" {
        c.on_bidi_data(sid, done[:], false)
        c.on_bidi_data(sid, b""[:], true)
      } else {
        c.on_stream_reset(sid)
      }
    }
    assert_eq(c.take_events(), [
      RequestRejected(
        stream_id=sid,
        code=@wire.req_err_unavailable,
        reason=b"denied",
      ),
    ])
    assert_eq(c.rx_partial_buffered_bytes(), 0, msg=how)
    assert_eq(c.active_data_streams(), 0)
    assert_true(c.closing_sub_alias.is_empty())
    assert_true(
      c
      .take_actions()
      .contains(StopSending(stream_id=7UL, code=@wire.reset_cancelled)),
    )
    ignore(sdk_bind(c, 7UL))
  }
}

///|
test "an update failure keeps an in-flight object alive for the second subscription to its alias" {
  let c = connected_sdk()
  let first = sdk_bind(c, 7UL)
  let other = sdk_bind(c, 7UL)
  let packet = LunaClient::new().publish_loc_frame(
    7UL,
    1UL,
    0UL,
    b"frame"[:],
    timestamp_us=1UL,
  )
  c.on_uni_data(7UL, packet[:packet.length() - 2], false)
  assert_true(c.update_subscription_pause(first, true))
  c.on_bidi_data(
    first,
    @wire.encode_control_msg(
      RequestError(
        error_code=@wire.req_err_unavailable,
        retry_interval_ms=0UL,
        reason=b"denied",
        details=[],
      ),
    )[:],
    false,
  )
  c.on_stream_reset(first)
  assert_true(c.closing_sub_alias.is_empty())
  assert_true(c.sub_sid_alias.get(other) == Some(7UL))
  assert_eq(c.rx_partial_buffered_bytes(), 3)
  assert_eq(c.active_data_streams(), 1)
  assert_true(c.unsubscribe_track(other))
  assert_eq(c.rx_partial_buffered_bytes(), 0)
  assert_eq(c.active_data_streams(), 0)
}

///|
test "GOAWAY blocks new publications, subscriptions and repairs without consuming rotation state" {
  let c = connected_sdk(token=b"old")
  ignore(sdk_bind(c, 5UL))
  c.rotate_auth_jwt(b"next")
  let msg = @wire.encode_control_msg(
    Goaway(new_session_uri=b"/move", timeout_ms=250UL),
  )
  c.on_uni_data(3UL, msg[:], false)
  assert_eq(c.take_events(), [
    Goaway(new_session_uri=b"/move", timeout_ms=250UL),
  ])
  assert_eq(c.publish_track(abi_track, 1UL), None)
  assert_eq(c.subscribe_track(abi_track), None)
  assert_eq(c.request_repair(abi_track, 1UL, 2UL), None)
  assert_true(c.auth_state is Unregistered)
  assert_eq(c.pending_delete_aliases, [1UL])
  assert_eq(c.take_actions(), [])
  assert_true(c.moqt.send_goaway(now_ms=123UL))
  c.drain_moqt_actions()
  assert_true(c.take_actions() is [OpenControlStream(_)])
  c.on_uni_data(3UL, b""[:], true)
  assert_true(
    c.take_actions() is [CloseSession(code~, ..)] &&
    code == @wire.err_closed_control_stream,
  )
}

///|
test "denial, reset and stop during auth registration leave the next request usable" {
  let c = connected_sdk(token=b"token")
  assert_eq(c.subscribe_track(abi_track), Some(0UL))
  let reject = @wire.encode_control_msg(
    RequestError(error_code=1UL, retry_interval_ms=0UL, reason=b"denied", details=[]),
  )
  c.on_bidi_data(0UL, reject[:], true)
  assert_eq(c.pending_delete_aliases, [1UL])
  assert_true(c.auth_state is Unregistered)
  assert_eq(c.take_events(), [
    RequestRejected(stream_id=0UL, code=1UL, reason=b"denied"),
  ])
  assert_eq(
    c.publish_track(abi_track, 2UL, track_properties=[
      IntPair(@wire.prop_dynamic_groups, 0UL),
    ]),
    Some(4UL),
  )
  c.on_stream_reset(4UL)
  assert_true(c.auth_state is Unregistered)
  assert_true(c.take_events() is [RequestRejected(stream_id=4UL, ..)])
  assert_eq(c.subscribe_track(abi_track), Some(8UL))
  c.on_stop_sending(8UL)
  assert_eq(c.take_events(), [])
  c.on_bidi_data(8UL, b""[:], true)
  assert_true(c.take_events() is [RequestRejected(stream_id=8UL, ..)])
  assert_true(c.auth_state is Unregistered)
  assert_eq(sdk_bind(c, 3UL), 12UL)
}

///|
test "client rejects unsolicited subscriptions and repairs only valid exact ranges" {
  let c = connected_sdk()
  let msg = @wire.encode_control_msg(
    Subscribe(request_id=1UL, track=abi_track, params=[]),
  )
  c.on_bidi_data(1UL, msg[:], false)
  assert_true(c.take_actions() is [WriteStream(stream_id=1UL, fin=true, ..)])
  let location : @wire.MessageParam = {
    ptype: @wire.param_location_filter,
    value: LocFilter({
      filter_type: @wire.loc_filter_absolute_range,
      start_group: 2UL,
      start_object: 3UL,
      end_group_delta: 0UL,
      end_object: 3UL,
    }),
  }
  assert_eq(
    repair_location([
      location,
      { ptype: @wire.param_group_order, value: U8(1), },
    ]),
    Some((2UL, 3UL)),
  )
  assert_eq(
    repair_location([location, { ptype: @wire.param_paused, value: U8(0), }]),
    None,
  )
  ignore(sdk_bind(c, 2UL))
  guard c.request_repair(abi_track, 2UL, 3UL) is Some(sid) else {
    fail("missing repair")
  }
  let pending = c.repair_rx[sid]
  let frame = {
    ..sample_chunk(),
    delivery: Fetch,
    request_id: pending.target.request_id,
    group_id: 2UL,
    object_id: 3UL,
  }
  c.ingest_repair({ ..frame, status: @wire.fetch_end_of_group, })
  assert_true(c.repair_rx.contains(sid))
  c.ingest_repair({ ..frame, properties: b"\xff"[:], })
  assert_false(c.repair_rx.contains(sid))
  assert_true(c.take_events().is_empty())
}
