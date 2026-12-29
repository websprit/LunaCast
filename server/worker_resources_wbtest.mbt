///|
async test "worker trust inputs merge local, CA, in-memory and on-disk peers in order" {
  let dir = @fs.tmpdir(prefix="lunacast-mesh-trust-")
  defer @fs.rmdir(dir, recursive=true)
  let path = dir + "/node.der"
  let peer = @driver.generate_ephemeral_mesh_cert(
    host="localhost",
    valid_days=5,
  )
  @fs.write_file(path, peer.cert_der())
  let cfg = LunaCastConfig::default().with_overrides(
    trusted_cert_ders=[b"memory", b""],
    trusted_cert_files=[path],
  )
  assert_eq(load_trusted_peer_certs(cfg, b"self", mesh_ca_cert_der=b"CA"), [
    b"self",
    b"CA",
    b"memory",
    peer.cert_der(),
  ])
  @fs.write_file(path, b"")
  assert_eq(load_trusted_peer_certs(cfg, b"self"), [b"self", b"memory"])
  @fs.write_file(path, b"\x30\x00")
  let failed = try {
    ignore(load_trusted_peer_certs(cfg, b"self"))
    false
  } catch {
    _ => true
  }
  assert_true(failed)
}

///|
async test "an operator drain with no redirect target handles an empty directory and retires readiness" {
  with_admin_fixture(f => {
    assert_false(f.worker.is_draining())
    ignore(f.request(Post, "/drain", 200, body=b"{}"))
    assert_true(f.worker.is_draining())
    assert_eq(f.worker.drain_target_uri, "")
    assert_true(f.request(Get, "/readyz", 503).contains("draining"))
    assert_true(f.request(Get, "/livez", 200).contains("alive"))
  })
}

///|
test "first-participant dispatch reclaims empty rooms without marking a failed enqueue as delivered" {
  let target = "https://notifications.example/dispatch"
  assert_true(
    validate_agent_dispatch_webhook_syntax("https://127.0.0.1/hook", false)
    is Err(_),
  )
  let rt = WorkerRuntime::new(
    LunaCastConfig::default().with_overrides(
      server_mode=Sfu,
      max_rooms_per_node=1,
      agent_dispatch_webhook=target,
      webhook_secret=b"test-only-dispatch-secret-12345678",
      allow_unauthenticated=true,
    ),
  )
  assert_false(
    rt.enqueue_agent_dispatch_event("", "r", "u", "default", "manual", 0UL),
  )
  let caps = @sfu.ParticipantCapabilities::standard()
  assert_true(
    rt.rooms.auto_register_published_track("first", "alice", "video", caps, 1UL)
    is Some(_),
  )
  rt.maybe_auto_dispatch_room_agent("first", "alice", false, false, 1UL)
  rt.maybe_auto_dispatch_room_agent("first", "alice", false, false, 2UL)
  rt.maybe_auto_dispatch_room_agent("second", "bob", false, false, 3UL)
  let (url, event) = rt.webhook_queue.try_get().unwrap()
  assert_eq(url, target)
  assert_eq(event.room_id, "first")
  assert_eq(event.participant_id, "alice")
  assert_true(rt.webhook_queue.try_get() is None)
  ignore(rt.rooms.remove_participant("first", "alice", 4UL))
  rt.maybe_auto_dispatch_room_agent("second", "bob", false, false, 5UL)
  assert_false(rt.agent_dispatched_rooms.contains("first"))
  assert_eq(rt.webhook_queue.try_get().unwrap().1.room_id, "second")
  rt.webhook_queue.close()
  rt.maybe_auto_dispatch_room_agent("next", "charlie", false, false, 6UL)
  assert_false(rt.agent_dispatched_rooms.contains("next"))
}
