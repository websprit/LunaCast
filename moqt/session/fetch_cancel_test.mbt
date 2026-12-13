///|
test "cancel one colliding FETCH after request FIN without disturbing the other stream" {
  let cli = @session.MoqtSession::new(Client)
  let srv = @session.MoqtSession::new(Server)
  handshake(cli, srv)
  for i in 0..<3 {
    let sid = (i * 4).to_uint64()
    let msg : @wire.ControlMsg = Fetch(
      request_id=cli.next_request_id(),
      track=track(b"repair"),
      params=[],
    )
    assert_true(cli.send_request(sid, msg, fin=true))
    ignore(pump(cli, srv))
    assert_true(srv.respond_ok(sid, fin=true))
    ignore(pump(srv, cli))
  }
  ignore(cli.take_events())
  ignore(cli.take_actions())
  assert_eq(cli.open_request_streams(), 0)
  assert_true(cli.stop_fetch_data(4UL))
  assert_false(cli.stop_fetch_data(4UL))
  let header = fn(rid) {
    let b = Buffer()
    @wire.encode_fetch_header(b, rid)
    b.to_bytes()
  }
  // IDs 7 and 1031 share a fast slot. The latter lives in overflow.
  cli.on_uni_stream_data(7UL, header(0UL)[:], false, noop)
  cli.on_uni_stream_data(1031UL, header(2UL)[:], false, noop)
  cli.on_uni_stream_data(11UL, header(4UL)[:], false, noop)
  assert_eq(cli.active_data_streams(), 2)
  assert_true(cli.stop_fetch_data(2UL))
  assert_false(cli.stop_fetch_data(2UL))
  assert_eq(cli.active_data_streams(), 1)
  let actions = cli.take_actions()
  assert_true(actions.contains(StopSending(1031UL, @wire.reset_cancelled)))
  assert_false(actions.contains(StopSending(7UL, @wire.reset_cancelled)))
  assert_true(actions.contains(StopSending(11UL, @wire.reset_cancelled)))
  cli.on_stream_reset(7UL, code=123UL)
  assert_eq(cli.take_events(), [
    FetchReset(stream_id=7UL, request_id=0UL, code=123UL),
  ])
  assert_eq(cli.active_data_streams(), 0)
  assert_eq(cli.state(), Established)
}
