///|
async test "phase 2 echo and unidirectional downlink preserve a partial final chunk" {
  @async.with_timeout(15000, () => {
    run_udp_bench(["phase2_udp_bench"], echo_bytes=32769, downlink_bytes=32771)
  })
}

///|
async fn dedicated_download(sent : Int32, expected : Int32) -> Unit {
  @async.with_timeout(15000, () => {
    @async.with_task_group(group => {
      let mut port : Int32? = None
      group.spawn_bg(no_wait=true, () => {
        run_udp_bench(
          ["phase2_udp_bench", "server", "0"],
          dedicated_bytes=sent,
          on_ready=addr => port = Some(addr.port()),
        )
      })
      while port is None {
        @async.pause()
      }
      assert_true(port.unwrap() > 0)
      run_udp_bench(
        ["phase2_udp_bench", "client", port.unwrap().to_string()],
        dedicated_bytes=expected,
      )
    })
  })
}

///|
async test "phase 2 standalone client downloads from a dedicated server with its pinned certificate" {
  dedicated_download(49157, 49157)
}

///|
async test "phase 2 dedicated client rejects short FIN and an extra byte without waiting for the UDP timeout" {
  for
    (expected, error) in [
      (513, "ended after 512 of 513"),
      (511, "exceeded the expected length"),
    ] {
    let msg = try {
      dedicated_download(512, expected)
      ""
    } catch {
      Failure::Failure(s) => s
      e => raise e
    }
    assert_true(msg.contains(error), msg~)
  }
}

///|
test "phase 2 a reset or close during a transfer terminates the sample" {
  let client = make_client(
    bench_shared_p256_cert().cert_der(),
    client_quic_cfg_from(@driver.QuicServerConfig::high_throughput()),
  )
  let download = BenchDownload::new(100)
  download.on_event(client, Connected)
  let events : Array[@conn.Event] = [
    Reset(3UL, 7UL),
    Stopped(3UL, 7UL),
    Closed(7UL),
  ]
  for event in events {
    let msg = try {
      download.on_event(client, event)
      ""
    } catch {
      Failure::Failure(s) => s
      e => raise e
    }
    assert_true(msg.contains("interrupted with code 7"), msg~)
    assert_false(download.finished)
  }
}
