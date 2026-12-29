///|
/// Feed the same option parser and dispatch path as the command line. The
/// file descriptors are private to the test so that stdin never needs a TTY.
async fn cli_result(
  args : Array[String],
  stdin~ : &@io.Reader = @stdio.stdin,
) -> (Int32, Bytes, String) {
  let dir = @fs.tmpdir(prefix="lunacast-stdio-")
  defer @fs.rmdir(dir, recursive=true)
  let code = {
    let out_file = @fs.open(
      dir + "/out",
      mode=WriteOnly,
      create_mode=CreateOrTruncate,
    )
    defer out_file.close()
    let err_file = @fs.open(
      dir + "/err",
      mode=WriteOnly,
      create_mode=CreateOrTruncate,
    )
    defer err_file.close()
    run_cli(args[:], stdin~, stdout=out_file, stderr=err_file)
  }
  (
    code,
    @fs.read_file(dir + "/out").binary(),
    @fs.read_file(dir + "/err").text(),
  )
}

///|
async test "CLI dispatch preserves help, argument and runtime exit codes" {
  for args in [[], ["-h"], ["--help"]] {
    let (code, out, err) = cli_result(args)
    assert_eq(code, 0)
    assert_true(@utf8.decode(out[:]).contains("agent-stdio"))
    assert_eq(err, "")
  }
  let (code, text, err) = cli_result(["probe", "--bad-option"])
  assert_eq(code, 2)
  assert_true(@utf8.decode(text[:]).contains("error"))
  assert_eq(err, "")
  let (code, out, err) = cli_result(["typo", "--addr=127.0.0.1:1"])
  assert_eq(code, 1)
  assert_eq(out, b"")
  assert_true(err.contains("unknown subcommand"), msg=err)
  let opts = cli_options([
    "--addr=127.0.0.1:1", "--from-ms=4000", "--timeline-track=custom",
  ])
  assert_eq(opts.from_ms, Some(4000L))
  assert_eq(opts.timeline_track, "custom")
}

///|
async fn with_fixture_passphrase(f : async (Array[String]) -> Unit) -> Unit {
  let key = "LUNACAST_TEST_CLI_PASSPHRASE"
  let old = @env.get_env_var(key)
  defer (match old {
    Some(v) => @env.set_env_var(key, v)
    None => @env.unset_env_var(key)
  })
  @env.set_env_var(key, "cli test fixture")
  f([
    "--sframe-room=studio",
    "--sframe-passphrase-env=\{key}",
    "--sframe-epoch=3",
  ])
}

///|
async test "encrypted video survives CLI publication, stdout subscription and FETCH with the same framing" {
  with_fixture_passphrase(crypto => {
    with_cli_relay((common, _, rt) => {
      let args = [
        ..common, ..crypto, "--track=video", "--media-kind=video", "--framing=annexb",
      ]
      let (code, out, err) = cli_result(["probe", ..common, "--json"])
      assert_eq(code, 0, msg=err)
      assert_true(@utf8.decode(out[:]).contains("\"ok\":true"))
      let (input, writer) = @pipe.pipe()
      defer input.close()
      defer writer.close()
      let frame = b"\x00\x00\x01\x65key\x00\x00\x01\x41delta"
      let track = require_track(cli_options(args))
      @async.with_task_group(group => {
        let tx = group.spawn(() => cli_result(["publish", ..args], stdin=input))
        while !rt.relay().is_publisher_bound(track) {
          @async.sleep(2)
        }
        let rx = group.spawn(() => {
          cli_result(["subscribe", ..args, "--max-objects=2", "--timeout-ms=0"])
        })
        let id = rt.relay().find_track(track).unwrap()
        while rt.relay().track_subscriber_count(id) == 0 {
          @async.sleep(2)
        }
        writer.write(frame)
        // The next Annex-B start code releases the delta frame. Keep the
        // publisher bound until FETCH has read both objects, even on slow CI.
        writer.write(b"\x00\x00\x01\x65next")
        let (rc, data, why) = rx.wait()
        assert_eq(rc, 0, msg=why)
        assert_eq(data, frame)
        let (fc, fetched, error) = cli_result(
          ["fetch", ..args, "--start-group=1"],
        )
        assert_eq(fc, 0, msg=error)
        assert_eq(fetched, frame)
        writer.close()
        assert_eq(tx.wait(), (0, b"", ""))
      })
    })
  })
}

///|
async test "CLI rejects competing publishers before consuming stdin and retries a released track" {
  with_cli_relay((common, _, rt) => {
    let args = [
      ..common, "--track=exclusive", "--media-kind=data", "--framing=line",
    ]
    let opts = cli_options(args)
    let tr = require_track(opts)
    let owner = @client.MoqtClient::connect(build_client_config(opts))
    defer owner.close()
    assert_true(owner.wait_established())
    let sid = open_publication(owner, tr, opts)
    let input = @io.MemoryReader(w => w.write(b"preserved\n"))
    defer input.close()
    let (code, _, why) = cli_result(["publish", ..args], stdin=input)
    assert_eq(code, 1)
    assert_true(why.contains("unavailable"), msg=why)
    assert_eq(input.read_all().binary(), b"preserved\n")
    let retry_opts = cli_options([..args, "--publish-wait-ms=5000"])
    let next = @client.MoqtClient::connect(build_client_config(retry_opts))
    defer next.close()
    assert_true(next.wait_established())
    @async.with_task_group(group => {
      let retry = group.spawn(() => open_publication(next, tr, retry_opts))
      while next.last_req_error() is None {
        @async.sleep(2)
      }
      assert_eq(next.last_req_error(), Some(@wire.req_err_unavailable))
      assert_true(rt.relay().is_publisher_bound(tr))
      assert_true(owner.send_publish_done(sid))
      owner.close_graceful()
      let retry_sid = retry.wait()
      assert_true(rt.relay().is_publisher_bound(tr))
      assert_true(next.send_publish_done(retry_sid))
      next.close_graceful()
    })
  })
}

///|
async test "CLI reports an absent source for both subscription and FETCH" {
  with_cli_relay((common, _, _) => {
    for command in ["subscribe", "fetch"] {
      let (code, output, error) = cli_result(
        [
          command, ..common, "--track=missing", "--rendezvous-ms=0", "--timeout-ms=250",
        ],
      )
      assert_eq(code, 1)
      assert_eq(output, b"")
      assert_true(error.contains("rejected"), msg=error)
    }
  })
}
