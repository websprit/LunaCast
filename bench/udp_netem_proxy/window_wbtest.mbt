///|
test "periodic netem rejects incomplete, conflicting and unsafe profiles" {
  for
    args in [
      ["netem", "--cycle-ms=1000"],
      ["netem", "--burst-ms=10"],
      ["netem", "--cycle-ms=50", "--burst-ms=50"],
      ["netem", "--cycle-ms=100", "--dip-ms=10", "--dip-kbps=0"],
      [
        "netem", "--cycle-ms=100", "--dip-ms=10", "--dip-kbps=1", "--queue-bytes=262145",
      ],
      [
        "netem", "--cycle-ms=100", "--dip-ms=10", "--dip-kbps=1", "--burst-ms=10",
      ],
      ["netem", "--cycle-ms=100", "--burst-ms=bad"],
    ] {
    let ok = try {
      ignore(parse_args(args[:]))
      true
    } catch {
      BadWindow(_) => false
    }
    assert_false(ok)
  }
}

///|
test "periodic blackout starts at cycle minus burst and stops at the next cycle" {
  let cfg = parse_args(["netem", "--cycle-ms=5000", "--burst-ms=120"][:])
  let link = Link::new(
    cfg.window.unwrap(),
    @bench.monotonic_clock_start(),
    12UL,
  )
  assert_eq(link.serialize(4_879_999L, 20), Some(4_879_999L))
  assert_eq(link.serialize(4_880_000L, 20), None)
  assert_eq(link.serialize(4_999_999L, 20), None)
  assert_eq(link.serialize(5_000_000L, 20), Some(5_000_000L))
  assert_eq(link.serialize(9_880_000L, 20), None)
  assert_eq(link.serialize(10_000_000L, 20), Some(10_000_000L))
}

///|
test "a dip serializes actual bytes, tail drops and releases residual work on recovery" {
  let cfg = parse_args(
    [
      "netem", "--cycle-ms=1000", "--dip-ms=300", "--dip-kbps=80", "--queue-bytes=1600",
    ][:],
  )
  let link = Link::new(
    cfg.window.unwrap(),
    @bench.monotonic_clock_start(),
    12UL,
  )
  assert_eq(link.serialize(699_999L, 1400), Some(699_999L))
  assert_eq(link.serialize(700_000L, 1000), Some(800_000L))
  assert_eq(link.serialize(700_000L, 600), Some(860_000L))
  assert_eq(link.serialize(700_000L, 1), None)
  assert_eq(link.serialize(750_000L, 501), None)
  assert_eq(link.serialize(750_000L, 500), Some(910_000L))
  assert_eq(link.serialize(990_000L, 1300), Some(1_000_000L))
  assert_eq(link.serialize(990_000L, 301), None)
  assert_eq(link.serialize(1_000_000L, 1601), Some(1_000_000L))
  assert_eq(link.serialize(1_700_000L, 600), Some(1_760_000L))
}

///|
test "legacy profiles keep their original RNG sequence and READY fields" {
  let cfg = parse_args(
    [
      "netem", "--loss-pct=20", "--jitter-ms=8", "--rtt-ms=60", "--reorder-pct=2",
      "--seed=20261213",
    ][:],
  )
  let pool = LanePool::new(cfg, @socket.Addr::parse("127.0.0.1:9"))
  assert_eq(window_label(cfg.window), "")
  let rng = Ref(cfg.seed)
  for i in 0..<2048 {
    assert_eq(
      pool.offer(None, 512 + i),
      decide_impairment(cfg, rng).map(ms => ms.to_int64()),
    )
  }
  assert_eq(pool.rng.val, rng.val)
}

///|
test "the Chrome fault profiles confirm exact options and independent queue limits" {
  let a = parse_args(["netem", "--cycle-ms=5000", "--burst-ms=120"][:])
  assert_eq(window_label(a.window), " cycle_ms=5000 burst_ms=120")
  let b = parse_args(
    [
      "netem", "--cycle-ms=10000", "--dip-ms=3000", "--dip-kbps=384", "--queue-bytes=12288",
    ][:],
  )
  assert_eq(
    window_label(b.window),
    " cycle_ms=10000 dip_ms=3000 dip_kbps=384 queue_bytes=12288",
  )
  let origin = @bench.monotonic_clock_start()
  let up = Link::new(b.window.unwrap(), origin, 0UL)
  let down = Link::new(b.window.unwrap(), origin, 1UL)
  let other = Link::new(b.window.unwrap(), origin, 2UL)
  // The budget counts UDP payload bytes. A 1200-byte packet takes 25 ms.
  let start = 7_000_000L
  assert_eq(up.offer(b, 1200, start), Some(start + 25000L))
  assert_eq(up.offer(b, 11088, start), Some(start + 256000L))
  assert_eq(up.offer(b, 1, start), None)
  assert_eq(down.offer(b, 1200, start), Some(start + 25000L))
  assert_eq(other.offer(b, 1200, start), Some(start + 25000L))
  assert_eq(up.pending, 2)
  assert_eq(down.pending, 1)
  assert_eq(other.pending, 1)
}

///|
test "fractional microsecond work carries across packets far from the origin" {
  let link = Link::new(
    Dip(1000, 500, 12000, 12),
    @bench.monotonic_clock_start(),
    42UL,
  )
  let start = 8_000_000_500_000L
  for i in 1..<=12 {
    assert_eq(
      link.serialize(start, 1),
      Some(start + (2L * i.to_int64() + 2L) / 3L),
    )
  }
  assert_eq(link.serialize(start, 1), None)
  assert_eq(link.serialize(start + 2L, 3), Some(start + 10L))
}

///|
async test "safety limits bound timers and bytes and release failed reply handoffs" {
  let cfg = parse_args(["netem", "--cycle-ms=5000", "--burst-ms=120"][:])
  let path = Link::new(cfg.window.unwrap(), @bench.monotonic_clock_start(), 1UL)
  for _ in 0..<512 {
    assert_eq(path.offer(cfg, 1, 0L), Some(0L))
  }
  assert_eq(path.offer(cfg, 1, 0L), None)
  for _ in 0..<512 {
    path.release(1)
  }
  for _ in 0..<4 {
    assert_eq(path.offer(cfg, 65536, 0L), Some(0L))
  }
  assert_eq(path.offer(cfg, 1, 0L), None)
  assert_eq(path.bytes, 262144)
  for _ in 0..<4 {
    path.release(65536)
  }
  @async.with_task_group(tasks => {
    let queue : @async.Queue[Int32] = @async.Queue(kind=Blocking(1))
    queue.put(1)
    let due = path.offer(cfg, 48, 0L).unwrap()
    enqueue_after(tasks, queue, 2, due, Some(path), 48)
    assert_eq(path.pending, 0)
    assert_eq(path.bytes, 0)
    assert_eq(queue.get(), 1)
  })
}

///|
async test "real UDP dip shapes both directions, isolates seeds and cancels evicted timers" {
  let upstream = @socket.UdpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer upstream.close()
  let cfg = parse_args(
    [
      "netem", "--cycle-ms=10000", "--dip-ms=9999", "--dip-kbps=8", "--queue-bytes=256",
      "--seed=42",
    ][:],
  )
  let pool = LanePool::new(cfg, upstream.addr, capacity=1)
  let a = @socket.Addr::parse("127.0.0.1:12000")
  let b = @socket.Addr::parse("127.0.0.1:12001")
  let expected = Ref(42UL)
  let buf = FixedArray::make(1024, b'\x00')
  @async.with_timeout(3000, () => {
    @async.with_task_group(group => {
      let old = pool.get_lane(group, a)
      let old_up = old.uplink.unwrap()
      assert_eq(old_up.rng.val, splitmix64(expected))
      ignore(splitmix64(expected))
      @async.sleep(5)
      let payload = Bytes::make(64, b'x')
      let due = pool.offer(old.uplink, payload.length()).unwrap()
      old.incoming.put((payload, due))
      // A busy first link must not affect the next source's seed.
      for _ in 0..<64 {
        ignore(splitmix64(old_up.rng))
      }
      @async.sleep(2)
      let fresh = pool.get_lane(group, b)
      let up = fresh.uplink.unwrap()
      assert_eq(up.rng.val, splitmix64(expected))
      assert_false(old.live.val)
      @async.sleep(5)
      let data = Bytes::make(96, b'a')
      let start = up.now_us()
      let due = pool.offer(fresh.uplink, data.length()).unwrap()
      fresh.incoming.put((data, due))
      let (n, addr) = upstream.recvfrom(buf)
      assert_eq(Bytes::from_array(buf[:n]), data)
      assert_true(up.now_us() - start >= 90_000L)
      assert_eq(up.pending, 0)
      let reply_start = up.now_us()
      upstream.sendto(payload, addr)
      let reply = pool.replies.get()
      assert_true(up.now_us() - reply_start >= 60_000L)
      let down = reply.link.unwrap()
      assert_eq(down.rng.val, splitmix64(expected))
      assert_true(@driver.addr_eq(reply.dst, b))
      assert_eq(reply.bytes, payload)
      down.release(reply.bytes.length())
      assert_eq(down.pending, 0)
    })
  })
  assert_false(pool.lanes[0].live.val)
}
