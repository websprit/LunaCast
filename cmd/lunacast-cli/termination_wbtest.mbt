///|
async test "a mismatched trust anchor fails every CLI mode before reading input or writing output" {
  with_cli_relay((common, dir, _) => {
    let other = @server.LunaCastConfig::default().with_overrides(
      cert_seed=Bytes::make(32, b'\x76'),
    )
    @fs.write_file(
      dir + "/cert.der",
      @server.derive_public_cert(other).cert_der(),
    )
    let input = @io.MemoryReader(w => w.write(b"still here\n"))
    defer input.close()
    for mode in ["probe", "publish", "subscribe", "fetch", "agent-stdio"] {
      let (rc, out, why) = cli_result(
        [mode, ..common, "--track=data"],
        stdin=input,
      )
      assert_eq(rc, 1, msg=mode)
      assert_eq(out, b"")
      assert_true(why.contains("MOQT handshake failed"), msg="\{mode}: \{why}")
    }
    assert_eq(input.read_all().binary(), b"still here\n")
  })
}

///|
async test "authorization denials are terminal even when the publisher can wait for a busy track" {
  with_cli_relay(
    (common, _, _) => {
      let input = @io.MemoryReader(w => w.write(b"not published\n"))
      defer input.close()
      let (rc, out, why) = cli_result(
        ["publish", ..common, "--track=data", "--publish-wait-ms=30000"],
        stdin=input,
      )
      assert_eq(rc, 1)
      assert_eq(out, b"")
      assert_true(
        why.contains("PUBLISH rejected with MOQT error code"),
        msg=why,
      )
      assert_eq(input.read_all().binary(), b"not published\n")
    },
    require_token=true,
  )
}

///|
async test "a malformed publication is reported to both stream and file consumers, independently of idle timeout" {
  with_cli_relay((common, dir, rt) => {
    for
      (name, reason) in [
        ("file", "malformed publication"),
        ("stdout", "malformed publication after 0 objects"),
        ("idle", "idle timeout or disconnect"),
      ] {
      let args = [..common, "--track=" + name, "--media-kind=data"]
      let opts = cli_options(args)
      let tr = require_track(opts)
      let owner = @client.MoqtClient::connect(build_client_config(opts))
      defer owner.close()
      assert_true(owner.wait_established())
      let sid = open_publication(owner, tr, opts)
      let tid = rt.relay().find_track(tr).unwrap()
      let output = if name == "stdout" { "-" } else { dir + "/" + name }
      let timeout = if name == "idle" { 500 } else { 0 }
      @async.with_task_group(group => {
        let rx = group.spawn(() => {
          cli_result(
            [
              "subscribe",
              ..args,
              "--max-objects=1",
              "--output",
              output,
              "--timeout-ms=\{timeout}",
            ],
          )
        })
        while rt.relay().track_subscriber_count(tid) == 0 {
          owner.pump_once(wait_ms=2)
        }
        if name != "idle" {
          assert_true(
            owner.send_publish_done(
              sid,
              status_code=@wire.pub_done_malformed_track,
            ),
          )
          // Keep the transport alive until the relay consumes PUBLISH_DONE.
          // A connection close can otherwise overtake the final stream data.
          while rt.relay().is_publisher_bound(tr) {
            owner.pump_once(wait_ms=2)
          }
        }
        let (rc, out, why) = rx.wait()
        assert_eq(rc, 1)
        assert_eq(out, b"")
        assert_true(why.contains(reason), msg="\{name}: \{why}")
        if name != "stdout" {
          assert_true(why.contains("received 0 of 1"), msg=why)
          assert_eq(@fs.read_file(output).binary(), b"")
        }
      })
    }
  })
}
