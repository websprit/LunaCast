///|
let bench_test_seed : Bytes = Bytes::make(32, b'\x28')

///|
/// Each workload already drives its own concurrent clients. Starting five
/// relays on the test runner's shared event loop can starve a different
/// workload's handshake before it gets to poll its socket.
let bench_relay_slot : @async.Semaphore = @async.Semaphore(1)

///|
/// Keep the real QUIC endpoints and protocol negotiation but use a small,
/// local workload. CI checks counts and integrity, never a machine's speed.
async fn with_bench_relay(check : async (String, Bytes) -> Unit) -> Unit {
  bench_relay_slot.acquire()
  defer bench_relay_slot.release()
  let worker = @server.WorkerRuntime::new(
    @server.LunaCastConfig::default().with_overrides(
      listen_udp="127.0.0.1:0",
      cert_seed=bench_test_seed,
      server_mode=Relay,
      allow_unauthenticated=true,
    ),
  )
  @async.with_timeout(30000, () => {
    @async.with_task_group(group => {
      let mut ready : @server.WorkerReadyInfo? = None
      group.spawn_bg(no_wait=true, () => {
        worker.run(on_ready=i => ready = Some(i))
      })
      while ready is None {
        @async.sleep(1)
      }
      let info = ready.unwrap()
      check(info.quic_addr.to_string(), info.cert_der)
    })
  })
}

///|
async test "benchmark rejects invalid topologies and oversized counts before spawning any processes" {
  assert_eq(parse_int_arg("2147483647", 0), 2147483647)
  assert_eq(parse_int_arg("4294967297", -1), -1)
  assert_eq(parse_int_arg("", -1), -1)
  for
    args in [
      [],
      [
        "bench", "netem-fanout", "a,,b", "cert", "unused", "2", "3", "1", "0", "1",
      ],
      [
        "bench", "netem-fanout", "a,b", "cert", "unused", "2", "3", "1", "0", "1",
      ],
    ] {
    let rejected = try {
      run_fanout(args)
      false
    } catch {
      Failure::Failure(_) => true
      e => raise e
    }
    assert_true(rejected)
  }
  for
    (subs, mbps, frames) in [
      (0, 1, 1),
      (256, 1, 1),
      (1, 101, 1),
      (1, 1, 100001),
    ] {
    assert_true(
      (Some(run_netem_cell("", b"", subs, mbps, false, frames)) catch {
        _ => None
      })
      is None,
    )
  }
  assert_true(
    (Some(run_rss_clients("", b"", 0, 0)) catch { _ => None }) is None,
  )
}

///|
async test "RSS probes and plaintext and SFrame cells reach every subscriber through a real relay" {
  with_bench_relay((addr, cert) => {
    assert_eq(run_rss_clients(addr, cert, 3, 1), 3)
    for encrypted in [false, true] {
      let report = @json.parse(
        run_netem_cell(addr, cert, 2, 1, encrypted, 6)[:],
      )
      guard report is Object(row) && row["transport"] is Object(t) else {
        fail("missing transport report")
      }
      assert_eq(row["sframe"], Json::boolean(encrypted))
      assert_eq(row["received"], 12)
      assert_eq(row["expected"], 12)
      assert_eq(row["auth_errors"], 0)
      assert_eq(row["closed_early"], 0)
      assert_eq(row["delivery_pct"], 100)
      assert_eq(t["samples"], 6)
    }
  })
}

///|
async test "loopback exercises the migration workload without an external worker fault injector" {
  with_bench_relay((addr, cert) => {
    let report = run_e2e_4w(addr, cert)
    assert_true(
      report.contains("subs=8 surviving_subs=8 groups=30"),
      msg=report,
    )
    assert_true(report.contains("port_migrations=18"), msg=report)
    for i in 0..<8 {
      assert_true(report.contains("s\{i}:ok=1/rx="), msg=report)
    }
  })
}

///|
async test "uneven receiver shards verify all frames before releasing the completion barrier" {
  with_bench_relay((addr, _) => {
    let seed = @server.encode_hex_bytes(bench_test_seed[:])
    for encrypted in ["0", "1"] {
      let dir = @fs.tmpdir(prefix="lunacast-shards-")
      defer @fs.rmdir(dir, recursive=true)
      @async.with_task_group(group => {
        for part in ["1", "2", "0"] {
          let args = [
            "bench", "netem-shard", addr, seed, part, dir, "2", "3", "1", encrypted,
            "5",
          ]
          group.spawn_bg(() => run_benchmark(args))
        }
      })
      for flag in ["ready1", "ready2", "done1", "done2", "complete"] {
        assert_eq(@fs.read_file(dir + "/" + flag).binary(), b"ok")
      }
      assert_false(@fs.exists(dir + "/abort"))
      assert_false(@fs.exists(dir + "/pub.tmp"))
      guard @json.parse(@fs.read_file(dir + "/publisher.json").text())
        is Object(stats) else {
        fail("invalid publisher report")
      }
      assert_eq(stats["samples"], 5)
    }
  })
}

///|
async test "benchmark command dispatch validates the seed and runs short RSS and netem workloads" {
  let seed = @server.encode_hex_bytes(bench_test_seed[:])
  run_benchmark(["bench"])
  for
    args in [
      ["bench", "rss-clients", "", "xx"],
      ["bench", "netem-cell", "", "00"],
      ["bench", "other", "", seed],
      ["bench", "netem-fanout", "", seed],
    ] {
    assert_true((Some(run_benchmark(args)) catch { _ => None }) is None)
  }
  with_bench_relay((addr, _) => {
    run_benchmark(["bench", "rss-clients", addr, seed, "1", "1"])
    run_benchmark(["bench", "netem-cell", addr, seed, "2", "1", "true", "4"])
    run_benchmark(["bench", "netem-cell", addr, seed])
  })
}

///|
async test "fixed, span and byte gates report the requested policy and delivery timeout" {
  for
    (quic_cc, window, deadline) in [
      ("unsupported", "auto", "0"),
      ("bbr", "auto", "60001"),
      ("bbr", "bytes", "00"),
      ("newreno", "25", "0"),
      ("newreno", "01", "0"),
      ("newreno", "bad", "0"),
    ] {
    let problem = try {
      ignore(
        run_netem_cell("", b"", 1, 1, false, 1, quic_cc~, window~, deadline~),
      )
      ""
    } catch {
      Failure::Failure(msg) => msg
      e => raise e
    }
    assert_true(problem.contains("NETEM_"), msg=problem)
  }
  with_bench_relay((addr, cert) => {
    for window in ["1", "span", "bytes"] {
      let row = run_netem_cell(
        addr,
        cert,
        1,
        1,
        false,
        4,
        window~,
        deadline="3000",
        quic_cc="bbr",
      )
      guard @json.parse(row[:]) is Object(m) && m["transport"] is Object(t) else {
        fail("missing transport statistics")
      }
      assert_eq(m["received"], 4)
      assert_eq(m["delivery_timeout_ms"], 3000)
      assert_eq(m["window_mode"], Json::string(window))
      assert_eq(m["quic_cc"], "bbr")
      if window == "1" {
        assert_eq(t["window_min"], 1)
        assert_eq(t["window_max"], 1)
      }
    }
  })
}

///|
async test "a failed shard cancels a receiver waiting for the publisher" {
  let dir = @fs.tmpdir(prefix="lunacast-abort-")
  defer @fs.rmdir(dir, recursive=true)
  @fs.write_file(dir + "/abort", b"failed")
  let receiver = NetemShard::parse(["1", dir, "1", "1", "1", "0", "5"])
  let problem = try {
    @async.with_timeout(3000, () => receiver.run("", b""))
    ""
  } catch {
    Failure::Failure(msg) => msg
    e => raise e
  }
  assert_true(problem.contains("sibling failure"), msg=problem)
  assert_false(@fs.exists(dir + "/ready1"))
  assert_false(@fs.exists(dir + "/complete"))
}
