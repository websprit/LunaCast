///|
test "loop slot wrap preserves existing track bindings and skips reserved slot zero" {
  let table = LoopPullTable::new()
  let a = mesh_track(b"a")
  let b = mesh_track(b"b")
  let c = mesh_track(b"c")
  let d = mesh_track(b"d")
  assert_eq(table.acquire(a, 0), Some((1U, true)))
  assert_eq(table.acquire(b, 1), Some((2U, true)))
  table.next_slot = 0xffff_ffffU
  assert_eq(table.acquire(c, 1), Some((0xffff_ffffU, true)))
  assert_eq(table.acquire(d, 2), Some((3U, true)))
  assert_eq(table.find_track_by_slot(1U), Some(a))
  assert_eq(table.find_track_by_slot(2U), Some(b))
  assert_eq(table.find_track_by_slot(3U), Some(d))
  assert_eq(table.find_track_by_slot(0U), None)
}

///|
fn routed_packet(
  secret : @cid.CidSecret,
  node : UInt16,
  slot : Byte,
) -> Bytes raise {
  let bytes = @cid.try_encode_cid(node, slot, secret, b"\xaa\xbb\xcc\xdd"[:])
  b"\x40" + bytes + b"packet"
}

///|
test "router keeps previous-generation routes during drain and counts unavailable workers" {
  let worker = @socket.Addr::parse("127.0.0.1:20010")
  let sender = @socket.Addr::parse("127.0.0.1:20011")
  let first = @cid.CidSecret::new(42UL, config_rotation=1)
  let next = @cid.CidSecret::new(91UL, config_rotation=2)
  let router = PureCidRouter::new(local_node=2, secret=first, worker_addrs=[
    worker,
  ])
  let routed = routed_packet(first, 2, 0)
  router.rotate_secret(next)
  router.set_draining(true)
  assert_true(router.is_draining())
  for packet in [routed, routed_packet(next, 2, 0)] {
    guard router.classify_client_packet(packet[:], sender) is Some(target) else {
      fail("lost worker route")
    }
    assert_true(@driver.addr_eq(target, worker))
  }
  for invalid in [b"", routed_packet(next, 1, 0), routed_packet(next, 2, 1)] {
    assert_true(router.classify_client_packet(invalid[:], sender) is None)
  }
  assert_eq(router.stats().dropped_invalid, 3UL)
  router.set_draining(false)
  router.set_worker_alive(0, false)
  let initial = b"\xc0\x00\x00\x00\x01\x08abcdefgh\x00"
  assert_true(router.classify_client_packet(initial[:], sender) is None)
  assert_true(router.classify_client_packet(routed[:], sender) is None)
  assert_eq(router.stats().dropped_dead_worker, 2UL)
  assert_eq(router.pick_consistent_healthy_worker(9UL), -1)
  let empty = PureCidRouter::new(local_node=2, secret=next, worker_addrs=[])
  assert_true(empty.classify_client_packet(initial[:], sender) is None)
  assert_eq(empty.pick_healthy_worker(), -1)
}

///|
async test "router refuses a non-loopback return address before binding" {
  let router = PureCidRouter::new(
    local_node=2,
    secret=@cid.CidSecret::new(1UL),
    worker_addrs=[],
  )
  router.run(public_bind_addr="127.0.0.1:0", return_bind_addr="0.0.0.0:0", should_stop=() => {
    true
  }) catch {
    InvalidHeader(why) => {
      assert_true(why.contains("loopback"))
      return
    }
    e => raise e
  }
  fail("return address was accepted")
}
