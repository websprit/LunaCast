///|
async test "a real unpumped subgroup gates the next frame and contributes exactly one wait bucket" {
  with_bench_relay((addr, cert) => {
    let peer = @testkit.MoqtNetClient::connect(addr, cert, high_throughput=true)
    defer peer.close()
    assert_true(peer.wait_established())
    let track : @wire.FullTrackName = {
      track_ns: { parts: [b"bench", b"admission"], },
      name: b"video",
    }
    assert_true(peer.publish_track(track, 0UL))
    while peer.pub_ok_count() == 0 && peer.is_established() {
      peer.pump_once(wait_ms=4)
    }
    assert_eq(peer.pub_ok_count(), 1)
    let stats = NetemFeedback::new()
    let stalls = ShardStalls::new()
    let window = NetemWindow::Fixed(1UL)
    let size = 32768
    let props = mk_kf_props(1800UL)
    let payload = Bytes::make(size, b'\x6b')
    peer.send_subgroup_object(0UL, 1UL, 0UL, props[:], payload[:])
    // No I/O between enqueue and measurement, even on a fast loopback link.
    let credit = window.credit(peer, size)
    assert_false(window.ready(credit))
    assert_eq(credit.active, 1UL)
    assert_true(credit.pending_bytes >= size.to_uint64())
    assert_eq(credit.pending_bytes, credit.queued_bytes)
    let blocked = try {
      ignore(window.admit(peer, size, 2, stats, stalls~, timeout_us=0.0))
      ""
    } catch {
      Failure::Failure(msg) => msg
      e => raise e
    }
    assert_true(
      blocked.contains("publisher stalled before frame 2"),
      msg=blocked,
    )
    assert_eq(stats.count, 0)
    let two = NetemWindow::Fixed(2UL)
    assert_eq(two.admit(peer, size, 2, stats, stalls~), 0.0)
    let waited = window.admit(peer, size, 3, stats, stalls~)
    assert_true(stalls.span > 0.0 && waited >= stalls.span)
    assert_eq(stalls.queued + stalls.bytes + stalls.streams, 0.0)
    assert_eq(stats.count, 2)
    assert_eq(stats.max_pending, credit.span)
    assert_eq(stats.max_active, credit.active)
    assert_eq(stats.max_pending_bytes, credit.pending_bytes)
    assert_eq(stats.max_queued_bytes, credit.queued_bytes)
    assert_eq(peer.pending_uni_span(), 0UL)
  })
}

///|
async test "a relay requiring tokens rejects anonymous netem publishers and shard subscriptions" {
  with_bench_relay(
    (addr, cert) => {
      let msg = try {
        ignore(run_netem_cell(addr, cert, 1, 1, false, 1))
        ""
      } catch {
        Failure::Failure(s) => s
        e => raise e
      }
      assert_true(msg.contains("publisher rejected with code"), msg~)
      let dir = @fs.tmpdir(prefix="lunacast-reject-")
      defer @fs.rmdir(dir, recursive=true)
      @fs.write_file(dir + "/pub", b"12345")
      let shard = NetemShard::parse(["1", dir, "1", "1", "1", "0", "1"])
      let problem = try {
        shard.run(addr, cert)
        ""
      } catch {
        Failure::Failure(s) => s
        e => raise e
      }
      assert_true(
        problem.contains("subscriber 0 not acknowledged"),
        msg=problem,
      )
      assert_false(@fs.exists(dir + "/ready1"))
    },
    require_token=true,
  )
}

///|
async test "a certificate mismatch exhausts the single allowed retry before subscription" {
  with_bench_relay((addr, _) => {
    let seed = Bytes::make(32, b'\x29')
    let cfg = @server.LunaCastConfig::default().with_overrides(cert_seed=seed)
    let other = @server.derive_public_cert(cfg).cert_der()
    let retries = Ref(0)
    let problem = try {
      let peer = connect_subscriber(
        addr,
        other,
        retries,
        Ref(0),
        quic_cc="newreno",
      )
      peer.close()
      ""
    } catch {
      Failure::Failure(msg) => msg
      e => raise e
    }
    assert_true(
      problem.contains("subscriber handshake failed twice"),
      msg=problem,
    )
    assert_eq(retries.val, 1)
    let error = try {
      ignore(run_netem_cell(addr, other, 1, 1, false, 1))
      ""
    } catch {
      Failure::Failure(msg) => msg
      e => raise e
    }
    assert_true(error.contains("publisher failed handshake"), msg=error)
    let rss = try {
      run_benchmark([
        "bench",
        "rss-clients",
        addr,
        @server.encode_hex_bytes(seed[:]),
      ])
      ""
    } catch {
      Failure::Failure(msg) => msg
      e => raise e
    }
    assert_true(rss.contains("rss publisher failed"), msg=rss)
  })
}
