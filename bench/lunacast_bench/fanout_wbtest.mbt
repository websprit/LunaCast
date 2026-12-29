///|
fn restore_bench_env(key : String, original : String?) -> Unit {
  match original {
    None => @env.unset_env_var(key)
    Some(value) => @env.set_env_var(key, value)
  }
}

///|
async test "fanout supervises a real publisher and two receiver processes and checks every receipt" {
  // The full coverage run supplies an uninstrumented CLI binary. Recursively
  // executing the current test executable would rerun the entire test suite.
  guard @env.get_env_var("LUNACAST_TEST_BENCH_BIN") is Some(exe) else { return }
  let tmp = @fs.tmpdir(prefix="lunacast-fanout-")
  defer @fs.rmdir(tmp, recursive=true)
  let old = @env.get_env_var("NETEM_WINDOW")
  defer restore_bench_env("NETEM_WINDOW", old)
  @env.set_env_var("NETEM_WINDOW", "1")
  with_bench_relay((addr, _) => {
    let dir = tmp + "/success"
    let cert = @server.encode_hex_bytes(bench_test_seed[:])
    run_benchmark([
      exe,
      "netem-fanout",
      "\{addr},\{addr},\{addr}",
      cert,
      dir,
      "2",
      "3",
      "2",
      "0",
      "5",
    ])
    let reports = []
    for p in 0..<=2 {
      reports.push(@fs.read_file("\{dir}/part-\{p}.csv").text())
    }
    assert_eq(failed_receipt_count(reports, 3, 5), Some(15))
    assert_true(@fs.exists(dir + "/complete"))
    assert_false(@fs.exists(dir + "/abort"))
    let failure = tmp + "/failure"
    // An invalid seed makes each child fail before it opens a socket.
    let error_log = tmp + "/children.log"
    let stderr = @process.redirect_to_file(error_log, shared=true)
    defer stderr.close()
    let error = try {
      run_fanout(
        [exe, "netem-fanout", addr, "00", failure, "1", "1", "1", "0", "1"],
        stderr~,
      )
      ""
    } catch {
      Failure::Failure(msg) => msg
      e => raise e
    }
    assert_true(error.contains("receipt count unavailable"), msg=error)
    assert_true(
      @fs.read_file(error_log).text().contains("64-char hex cert seed"),
    )
    assert_true(@fs.exists(failure + "/abort"))
    assert_false(@fs.exists(failure + "/complete"))
    assert_true(@fs.exists(failure + "/part-0.csv"))
    assert_true(@fs.exists(failure + "/part-1.csv"))
  })
}

///|
async test "a publisher waiting at a shard barrier distinguishes closure from expiration" {
  with_bench_relay((addr, cert) => {
    let peer = @testkit.MoqtNetClient::connect(addr, cert)
    defer peer.close()
    let dir = @fs.tmpdir(prefix="lunacast-barrier-")
    defer @fs.rmdir(dir, recursive=true)
    let shard = NetemShard::parse(["0", dir, "1", "1", "1", "0", "3"])
    for
      (connected, problem) in [
        (false, "publisher closed"),
        (true, "timeout waiting for ready"),
      ] {
      if connected {
        assert_true(peer.wait_established())
      }
      let reason = try {
        shard.barrier(peer, "ready", 0)
        ""
      } catch {
        Failure::Failure(msg) => msg
        e => raise e
      }
      assert_true(reason.contains(problem), msg=reason)
    }
    @fs.write_file(dir + "/ready1", b"ok")
    shard.barrier(peer, "ready", 0)
  })
}

///|
async test "shard mode refuses unknown congestion control and lossy deadlines before connecting" {
  let cc = @env.get_env_var("NETEM_CC")
  let deadline = @env.get_env_var("NETEM_DELIVERY_MS")
  defer restore_bench_env("NETEM_CC", cc)
  defer restore_bench_env("NETEM_DELIVERY_MS", deadline)
  let shard = NetemShard::parse(["1", "unused", "1", "1", "1", "0", "3"])
  @env.set_env_var("NETEM_DELIVERY_MS", "1")
  for (alg, expected) in [("invalid", "NETEM_CC"), ("bbr", "lossless")] {
    @env.set_env_var("NETEM_CC", alg)
    shard.run("", b"") catch {
      Failure::Failure(msg) => {
        assert_true(msg.contains(expected), msg~)
        continue
      }
      e => raise e
    }
    fail("unexpected shard configuration")
  }
}

///|
test "reject zero timestamps, early frames and impossible shard dimensions" {
  assert_eq(percentile_ms([], 95), 0.0)
  let rx = "rx,1,0,1,1000\nrx,1,0,2,1019"
  for
    (tx, reason) in [
      ("start,0,0,0,0", "missing shard timestamp"),
      (
        "start,0,0,0,1000\ntx,0,0,1,1000\ntx,0,0,2,1017\nend,0,0,0,1021", "write before",
      ),
      (
        "start,0,0,0,1000\ntx,0,0,1,1000\ntx,0,0,2,1019\nend,0,0,0,1021", "receipt before",
      ),
    ] {
    ignore(summarize_shards([tx, rx], 1, 1, 2, false, "newreno", "auto")) catch {
      Failure::Failure(msg) => {
        assert_true(msg.contains(reason), msg~)
        continue
      }
      e => raise e
    }
    fail("invalid timing was accepted")
  }
  assert_true(
    (Some(summarize_shards([], 1, 1, 2, false, "newreno", "auto")) catch {
      _ => None
    })
    is None,
  )
}

///|
async test "four-worker command waits for the harness marker and rejects a missing acknowledgement" {
  let old = @env.get_env_var("LUNACAST_4W_ACK")
  defer restore_bench_env("LUNACAST_4W_ACK", old)
  let dir = @fs.tmpdir(prefix="lunacast-worker-ack-")
  defer @fs.rmdir(dir, recursive=true)
  let path = dir + "/ack"
  let error = wait_for_worker_ack(path, attempts=1) catch {
    Failure::Failure(msg) => msg
    e => raise e
  }
  assert_true(error.contains("Missing mid-flight"))
  @env.set_env_var("LUNACAST_4W_ACK", path)
  @fs.write_file(path, b"loopback harness marker\n", create_mode=CreateNew)
  assert_eq(wait_for_worker_ack(path, attempts=0), "loopback harness marker\n")
  with_bench_relay((addr, _) => {
    let seed = @server.encode_hex_bytes(bench_test_seed[:])
    run_benchmark(["bench", "e2e-4w", addr, seed])
  })
}

///|
async test "window of one and large frames preserve the number of unique deliveries" {
  with_bench_relay((addr, cert) => {
    let report = run_netem_cell(addr, cert, 1, 30, false, 4, window="1")
    guard @json.parse(report[:]) is Object(row) else { fail("invalid report") }
    assert_eq(row["expected"], 4)
    assert_eq(row["received"], 4)
    assert_eq(row["window_mode"], "1")
  })
}
