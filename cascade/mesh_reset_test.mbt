///|
async test "mesh reset retires late data and keeps the adjacent setup stream" {
  let cert = @driver.generate_mesh_mtls_cert(
    Bytes::make(32, b'\x23')[:],
    host="localhost",
  )
  let mesh = @cascade.MeshQuicClient::connect(
    local_node=2,
    remote_endpoint="127.0.0.1:4434",
    local_cert=cert,
    trusted_peer_certs=[cert.cert_der()][:],
  )
  let relay = @relay.RelayEngine::new()
  let peer = relay.add_peer().unwrap()
  let setup = @session.MoqtSession::new(Server).build_setup(
    extra_options=@cascade.build_mesh_setup_options(1, b'\x00'),
  )
  let q = mesh.quic_cli
  q.streams.accept(3UL, 0UL, setup, fin=false)
  q.streams.accept(7UL, 0UL, b"\x16", fin=false)
  q.events.push(Reset(7UL, @wire.reset_delivery_timeout))
  q.events.push(Readable(7UL))
  q.events.push(Readable(3UL))
  mesh.step(relay, peer, 1000L)
  assert_true(mesh.is_established())
  assert_false(mesh.is_closed())
  assert_eq(mesh.peer_node_id(), 1)
  assert_eq(q.streams.count(), 1)
  q.streams.accept(7UL, 1UL, b"late", fin=true)
  assert_eq(q.streams.count(), 1)
}
