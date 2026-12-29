///|
test "per-request migration and PUBLISH_SKIPPED stay on the accepted tracks lane" {
  let cli = @session.MoqtSession::new(Client)
  let srv = @session.MoqtSession::new(Server)
  handshake(cli, srv)
  ignore(cli.take_events())
  let prefix : @wire.TrackNamespace = { parts: [b"room"], }
  let req : @wire.ControlMsg = SubscribeTracks(request_id=0UL, prefix~, params=[])
  let skipped : @wire.ControlMsg = PublishSkipped(
    suffix={ parts: [b"cam"], },
    name=b"video",
  )
  assert_false(cli.send_request(0UL, skipped))
  assert_true(cli.send_request(0UL, req))
  assert_false(cli.send_request(0UL, req))
  assert_false(cli.send_namespace_msg(0UL, skipped))
  assert_false(cli.send_request_goaway(0UL))
  ignore(pump(cli, srv))
  assert_false(srv.send_namespace_msg(0UL, skipped))
  assert_false(srv.respond_subscribe_ok(0UL, 3UL))
  assert_true(srv.respond_ok(0UL))
  assert_false(srv.respond_error(0UL, 1UL))
  assert_false(srv.respond_ok(0UL))
  assert_false(srv.send_namespace_msg(0UL, Setup([])))
  assert_false(srv.send_namespace_msg(0UL, NamespaceDone(suffix=prefix)))
  assert_true(srv.send_namespace_msg(0UL, skipped))
  assert_false(
    srv.send_request_goaway(0UL, new_session_uri=Bytes::make(8193, 0)),
  )
  assert_true(
    srv.send_request_goaway(0UL, new_session_uri=b"/backup", timeout_ms=42UL),
  )
  assert_false(srv.send_request_goaway(0UL))
  ignore(pump(srv, cli))
  assert_eq(cli.take_events(), [
    ResponseReceived(
      stream_id=0UL,
      msg=RequestOk(params=[], track_properties=[]),
    ),
    StreamMessage(stream_id=0UL, msg=skipped),
    StreamMessage(
      stream_id=0UL,
      msg=Goaway(new_session_uri=b"/backup", timeout_ms=42UL),
    ),
  ])
  assert_false(cli.peer_goaway_received())
  assert_eq(cli.next_request_id(), 2UL)
  let again = @wire.encode_control_msg(
    Goaway(new_session_uri=b"", timeout_ms=0UL),
  )
  cli.on_bidi_stream_data(0UL, again[:], false)
  assert_eq(cli.state(), Closed(@wire.err_unexpected_message))
}

///|
test "subscription controls, fill updates and FIN guard each side of the request" {
  let cli = @session.MoqtSession::new(Client)
  let srv = @session.MoqtSession::new(Server)
  handshake(cli, srv)
  ignore(srv.take_events())
  subscribe(cli, srv, 0UL, 2UL)
  assert_false(cli.send_publish_state_notify(0UL, []))
  assert_true(srv.send_publish_state_notify(0UL, []))
  ignore(pump(srv, cli))
  assert_eq(cli.take_events(), [
    StreamMessage(stream_id=0UL, msg=PublishStateNotify(params=[])),
  ])
  assert_eq(srv.send_request_update(0UL, []), None)
  let fill : @wire.MessageParam = {
    ptype: @wire.param_fill_parameters,
    value: Nested([]),
  }
  assert_eq(cli.send_request_update(0UL, [fill]), Some(2UL))
  ignore(pump(cli, srv))
  assert_true(srv.respond_ok(0UL, fin=true))
  assert_false(srv.respond_ok(0UL))
  assert_false(srv.respond_error(0UL, 1UL))
  assert_true(cli.finish_stream(0UL))
  assert_eq(cli.send_request_update(0UL, []), None)
  ignore(pump(srv, cli))
  ignore(pump(cli, srv))
  assert_eq(srv.state(), Established)
  assert_eq(cli.state(), Established)
}
