///|
fn mesh_node() -> MeshQuicClient raise {
  let cert = @driver.generate_mesh_mtls_cert(
    Bytes::make(32, 0x23)[:],
    host="localhost",
  )
  MeshQuicClient::connect(
    local_node=2,
    remote_endpoint="127.0.0.1:4434",
    local_cert=cert,
    trusted_peer_certs=[cert.cert_der()][:],
  )
}

///|
fn mesh_input(
  c : MeshQuicClient,
  sid : UInt64,
  data : Bytes,
  fin~ : Bool = false,
) -> Unit raise {
  c.quic_cli.streams.accept(sid, 0UL, data, fin~)
  c.quic_cli.events.push(Readable(sid))
}

///|
fn mesh_track(name : Bytes) -> @wire.FullTrackName {
  { track_ns: { parts: [b"room", b"session"], }, name, }
}

///|
fn setup_mesh(
  c : MeshQuicClient,
  node~ : UInt16 = 1,
  hops~ : Byte = 0,
) -> Unit raise {
  let setup = @session.MoqtSession::new(Server).build_setup(
    extra_options=build_mesh_setup_options(node, hops),
  )
  c.quic_cli.events.push(Connected)
  mesh_input(c, 3UL, setup)
}

///|
fn accept_mesh(c : MeshQuicClient, sid : UInt64, id : UInt64) -> Unit raise {
  mesh_input(
    c,
    sid,
    @wire.encode_control_msg(
      SubscribeOk(track_alias=id, params=[], track_properties=[]),
    ),
  )
}

///|
async test "mesh rejects loops and expired routes even with a complete setup" {
  let relay = @relay.RelayEngine::new()
  let peer = relay.add_peer().unwrap()
  for (node, hops) in [(2, 0), (1, 255)] {
    let c = mesh_node()
    let tr = mesh_track(b"video")
    assert_false(c.subscribe_track(1, tr))
    setup_mesh(c, node=node.to_uint16(), hops=hops.to_byte())
    c.step(relay, peer, 1_000L)
    assert_true(c.is_closed())
    c.step(relay, peer, 2_000L)
    assert_false(c.is_established())
    assert_false(c.subscribe_track(1, tr))
    assert_eq(c.pull_table.length(), 0)
  }
}

///|
async test "mesh errors and resets release all coalesced viewers while other pulls survive" {
  let relay = @relay.RelayEngine::new()
  let peer = relay.add_peer().unwrap()
  let c = mesh_node()
  setup_mesh(c)
  c.step(relay, peer, 1_000L)
  let camera = mesh_track(b"camera")
  let audio = mesh_track(b"audio")
  let screen = mesh_track(b"screen")
  for tr in [camera, audio, audio, screen] {
    assert_true(c.subscribe_track(1, tr))
  }
  assert_eq(c.pending_subs.length(), 3)
  let errors = []
  let done = []
  let poll = fn(at : Int64) {
    c.step(
      relay,
      peer,
      at,
      on_sub_error=(tr, code, msg) => errors.push((tr.name, code, msg)),
      on_pub_done=(tr, status) => done.push((tr.name, status)),
    )
  }
  poll(2_000L)
  let rejected = @wire.encode_control_msg(
    RequestError(
      error_code=@wire.req_err_unavailable,
      retry_interval_ms=0UL,
      reason=b"offline",
      details=[],
    ),
  )
  mesh_input(c, 4UL, rejected, fin=true)
  accept_mesh(c, 0UL, 5UL)
  poll(3_000L)
  assert_eq(errors, [(b"audio", @wire.req_err_unavailable, "offline")])
  assert_eq(c.pull_table.length(), 2)
  assert_true(relay.is_publisher_bound(camera))
  assert_true(c.subscribe_track(1, audio))
  poll(4_000L)
  c.quic_cli.events.push(Reset(12UL, @wire.reset_cancelled))
  c.quic_cli.events.push(Reset(0UL, @wire.reset_cancelled))
  poll(5_000L)
  assert_eq(errors.length(), 2)
  assert_eq(errors[1].0, b"audio")
  assert_eq(done, [(b"camera", @wire.pub_done_track_ended)])
  assert_false(relay.is_publisher_bound(camera))
  assert_eq(c.pull_table.length(), 1)
  c.fail_all_pulls(relay, peer, on_sub_error=(tr, code, msg) => {
    errors.push((tr.name, code, msg))
  })
  assert_eq(
    errors[2],
    (b"screen", @wire.req_err_internal_error, "mesh link disconnected"),
  )
  assert_eq(c.pull_table.length(), 0)
  assert_true(c.pending_subs.is_empty() && c.active_subs.is_empty())
}

///|
async test "only a registered mesh alias accepts datagrams, and GOAWAY ends open requests" {
  let relay = @relay.RelayEngine::new(config={
    ..@relay.RelayConfig::default(),
    max_published_tracks_per_peer: 1,
  })
  let peer = relay.add_peer().unwrap()
  let c = mesh_node()
  setup_mesh(c)
  c.step(relay, peer, 1_000L)
  let tr = mesh_track(b"audio")
  let video = mesh_track(b"video")
  assert_true(c.subscribe_track(1, tr))
  assert_true(c.subscribe_track(1, video))
  c.step(relay, peer, 2_000L)
  accept_mesh(c, 0UL, 6UL)
  accept_mesh(c, 4UL, 7UL)
  let errors = []
  c.step(relay, peer, 3_000L, on_sub_error=(t, code, _) => {
    errors.push((t.name, code))
  })
  assert_eq(errors, [(b"video", @wire.req_err_internal_error)])
  assert_eq(c.pull_table.length(), 1)
  assert_true(relay.is_publisher_bound(tr))
  assert_false(relay.is_publisher_bound(video))
  let dg = Buffer()
  @wire.encode_datagram_raw(
    dg,
    6UL,
    1UL,
    0UL,
    false,
    128,
    true,
    false,
    0UL,
    b""[:],
    b"voice"[:],
  )
  c.quic_cli.datagrams.push(dg.to_bytes())
  c.quic_cli.events.push(Datagram)
  let frames = []
  c.step(relay, peer, 4_000L, on_ingested=(track, obj) => {
    frames.push((track.name, obj.payload.to_owned()))
  })
  assert_eq(frames, [(b"audio", b"voice")])
  assert_true(c.moqt.send_goaway(now_ms=4UL, timeout_ms=5UL))
  c.step(relay, peer, 5_000L)
  assert_true(c.ctrl_sid is Some(_))
  c.step(relay, peer, 10_000L)
  assert_true(c.is_closed())
}

///|
async test "remote GOAWAY and cancelled pending requests cannot leak mesh pull slots" {
  let relay = @relay.RelayEngine::new()
  let peer = relay.add_peer().unwrap()
  let c = mesh_node()
  setup_mesh(c)
  c.step(relay, peer, 1_000L)
  let tr = mesh_track(b"camera")
  assert_true(c.subscribe_track(1, tr))
  c.step(relay, peer, 2_000L)
  assert_true(c.moqt.cancel_request(0UL))
  c.step(relay, peer, 3_000L)
  assert_eq(c.pull_table.length(), 0)
  let go = @wire.encode_control_msg(
    Goaway(new_session_uri=b"", timeout_ms=100UL),
  )
  c.moqt.on_uni_stream_data(3UL, go[:], false, _ => ())
  c.step(relay, peer, 4_000L)
  assert_false(c.subscribe_track(1, tr))
  assert_eq(c.pull_table.length(), 0)
}
