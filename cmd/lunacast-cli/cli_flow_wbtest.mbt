///|
fn cli_options(args : Array[String]) -> CliOpts raise {
  match parse_cli_opts(args[:]) {
    Ok(opts) => opts
    Err(reason) => fail(reason)
  }
}

///|
async fn with_cli_relay(
  check : async (Array[String], String, @server.WorkerRuntime) -> Unit,
  require_token~ : Bool = false,
) -> Unit {
  let dir = @fs.tmpdir(prefix="lunacast-cli-")
  defer @fs.rmdir(dir, recursive=true)
  let rt = @server.WorkerRuntime::new(
    @server.LunaCastConfig::default().with_overrides(
      listen_udp="127.0.0.1:0",
      server_mode=Relay,
      allow_unauthenticated=!require_token,
      auth_jwt_secret=if require_token {
        b"local-only-signed-claims-fixture!"
      } else {
        b""
      },
    ),
  )
  @async.with_timeout(18000, () => {
    @async.with_task_group(group => {
      let mut ready : @server.WorkerReadyInfo? = None
      group.spawn_bg(no_wait=true, () => rt.run(on_ready=i => ready = Some(i)))
      while ready is None {
        @async.sleep(1)
      }
      let info = ready.unwrap()
      @fs.write_file(dir + "/cert.der", info.cert_der)
      let common = [
        "--addr",
        info.quic_addr.to_string(),
        "--sni=localhost",
        "--ca-cert",
        dir + "/cert.der",
        "--ns",
        "live/studio",
      ]
      check(common, dir, rt)
    })
  })
}

///|
async test "CLI rejects out-of-range flags and prioritizes a trimmed token file" {
  let addr = "--addr=127.0.0.1:1"
  for
    flag in [
      "extra", "--bad=1", "--addr", "--framing=mp4", "--media-kind=flv", "--quic-cc=bad",
      "--sframe-epoch=4294967296", "--max-objects=2147483648", "--timeout-ms=2147483648",
      "--rendezvous-ms=30001", "--data-replay-ms=60001", "--hold-ms=-1", "--publish-wait-ms=120001",
      "--start-group=", "--end-group=18446744073709551616", "--from-ms=9223372036854775808",
    ] {
    assert_true(parse_cli_opts([addr, flag][:]) is Err(_), msg=flag)
  }
  assert_true(parse_cli_opts([][:]) is Err(_))
  assert_true(
    parse_cli_opts([addr, "--start-group=8", "--end-group=7"][:]) is Err(_),
  )
  let dir = @fs.tmpdir(prefix="lunacast-cli-config-")
  defer @fs.rmdir(dir, recursive=true)
  @fs.write_file(dir + "/token", b"\n test-only \n")
  let opts = cli_options([
    addr,
    "--insecure-dev-cert",
    "--token=lower-priority",
    "--token-env=LUNACAST_TEST_MISSING_TOKEN",
    "--token-file",
    dir + "/token",
    "--sframe-room=studio",
    "--sframe-epoch=4294967295",
    "--sframe-publisher=speaker",
    "--framing=annexb",
    "--media-kind=video",
    "--rendezvous-ms=30000",
    "--data-replay-ms=60000",
    "--publish-wait-ms=120000",
    "--start-group=18446744073709551615",
    "--end-group=18446744073709551615",
  ])
  assert_eq(opts.sframe_epoch, 0xFFFF_FFFFU)
  assert_eq(opts.start_group, 0xFFFF_FFFF_FFFF_FFFFUL)
  assert_eq(opts.rendezvous_ms, Some(30000UL))
  assert_eq(opts.data_replay_ms, 60000UL)
  assert_eq(opts.publish_wait_ms, 120000)
  let cfg = build_client_config(opts)
  assert_true(cfg.insecure_dev_cert)
  assert_eq(cfg.auth_jwt, b"test-only")
  opts.token_file = ""
  assert_eq(build_client_config(opts).auth_jwt, b"")
  opts.token_env = ""
  assert_eq(build_client_config(opts).auth_jwt, b"lower-priority")
  assert_true((Some(require_track(opts)) catch { _ => None }) is None)
  opts.ns = "studio"
  assert_true((Some(require_track(opts)) catch { _ => None }) is None)
  assert_true((Some(build_sframe_adapter(opts)) catch { _ => None }) is None)
  let missing = cli_options([
    addr, "--sframe-room=studio", "--sframe-passphrase-env=LUNACAST_TEST_MISSING_PASS",
    "--media-kind=audio", "--framing=len32",
  ])
  assert_true((Some(build_sframe_adapter(missing)) catch { _ => None }) is None)
}

///|
async test "CLI probe, pipe publication, finite capture and incomplete capture over a relay" {
  with_cli_relay((common, dir, rt) => {
    run_probe(cli_options([..common, "--quic-cc=bbr", "--json"]))
    run_probe(cli_options(common))
    for expected in [3, 4] {
      let output = dir + "/capture-\{expected}"
      let args = [
        ..common,
        "--track=messages-\{expected}",
        "--media-kind=data",
        "--framing=line",
      ]
      let publisher = cli_options([..args, "--input=-", "--hold-ms=120"])
      let viewer = cli_options(
        [
          ..args,
          "--max-objects=\{expected}",
          "--output",
          output,
          "--timeout-ms=2500",
        ],
      )
      let (input, writer) = @pipe.pipe()
      defer input.close()
      defer writer.close()
      @async.with_task_group(group => {
        let tx = group.spawn(() => run_publish(publisher, stdin=input))
        let tr = require_track(publisher)
        while !rt.relay().is_publisher_bound(tr) {
          @async.sleep(2)
        }
        let rx = group.spawn(() => {
          try {
            run_subscribe(viewer)
            ""
          } catch {
            Failure::Failure(msg) => msg
            e => raise e
          }
        })
        // The file is created only after SUBSCRIBE_OK.
        while !@fs.exists(output) {
          @async.sleep(2)
        }
        writer.write(b"first\nsec")
        writer.write(b"ond\nthird")
        writer.close()
        tx.wait()
        let result = rx.wait()
        if expected == 3 {
          assert_eq(result, "")
        } else {
          assert_true(
            result.contains("incomplete file capture: received 3 of 4"),
            msg=result,
          )
        }
        assert_eq(@fs.read_file(output).binary(), b"first\nsecond\nthird\n")
      })
    }
  })
}

///|
async test "CLI reports a truncated len32 file even after sending a complete frame" {
  with_cli_relay((common, dir, _) => {
    let file = dir + "/truncated.bin"
    @fs.write_file(file, b"\x00\x00\x00\x03one\x00\x00\x00\x05two")
    let opts = cli_options(
      [..common, "--track=file", "--input", file, "--framing=len32"],
    )
    let msg = try {
      run_publish(opts)
      ""
    } catch {
      Failure::Failure(msg) => msg
      e => raise e
    }
    assert_true(msg.contains("1 complete frames submitted before error"), msg~)
  })
}

///|
async test "CLI FETCH uses the catalog's compressed media timeline and honors an inclusive end group" {
  with_cli_relay((common, dir, _) => {
    let opts = cli_options(
      [
        ..common,
        "--track=video",
        "--framing=raw",
        "--output",
        dir + "/slice",
        "--timeout-ms=2000",
      ],
    )
    let pub_cli = @client.MoqtClient::connect(build_client_config(opts))
    defer pub_cli.close()
    assert_true(pub_cli.wait_established())
    let tr = require_track(opts)
    for track_alias, name in [b"video", b"catalog", b"camera-index"] {
      assert_true(
        pub_cli.publish_track_with_props(
          { ..tr, name, },
          track_alias.to_uint64(),
          [IntPair(@wire.prop_max_cache_duration, 60000UL)],
        )
        is Some(_),
      )
      while pub_cli.pub_ok_count() <= track_alias {
        pub_cli.pump_once(wait_ms=5)
        assert_true(pub_cli.last_req_error() is None)
      }
    }
    let cat = @msf.MsfCatalog::new([
      @msf.MsfTrack::video(
        "video",
        codec="avc1.42e01e",
        bitrate=800000L,
        framerate=24.0,
        is_live=false,
      ),
      @msf.MsfTrack::from_fields({
        "name": Json::string("camera-index"),
        "packaging": Json::string("mediatimeline"),
        "role": Json::string("mediatimeline"),
        "isLive": Json::boolean(false),
        "depends": Json::array([Json::string("video")]),
      }),
    ])
    let timeline : @msf.MediaTimeline = Explicit([
      { media_pts_ms: 0L, group_id: 10UL, object_id: 0UL, wallclock_ms: 1000L, },
      {
        media_pts_ms: 100L,
        group_id: 11UL,
        object_id: 0UL,
        wallclock_ms: 1100L,
      },
      {
        media_pts_ms: 200L,
        group_id: 12UL,
        object_id: 0UL,
        wallclock_ms: 1200L,
      },
    ])
    let meta = @msf.encode_compression_property(@msf.msf_compression_gzip)
    let idx = @msf.encode_media_timeline_bytes(timeline, gzip=true)
    let desc = @msf.encode_catalog_bytes(Independent(cat), gzip=true)
    pub_cli.send_subgroup_object(1UL, 1UL, 0UL, meta[:], desc[:])
    pub_cli.send_subgroup_object(2UL, 1UL, 0UL, meta[:], idx[:])
    for i, bytes in [b"first", b"second", b"third"] {
      let props = @client.build_loc_properties(
        Video,
        i.to_uint64() * 100000UL,
        true,
      )
      pub_cli.send_subgroup_object(
        0UL,
        10UL + i.to_uint64(),
        0UL,
        props[:],
        bytes[:],
      )
      assert_true(pub_cli.wait_publish_drained(hold_ms=10))
    }
    opts.start_group = 10UL
    run_fetch(opts)
    assert_eq(@fs.read_file(opts.output_path).binary(), b"first")
    opts.from_ms = Some(150L)
    run_fetch(opts)
    assert_eq(@fs.read_file(opts.output_path).binary(), b"secondthird")
    opts.has_end_group = true
    opts.end_group = 11UL
    opts.timeline_track = "camera-index"
    run_fetch(opts)
    assert_eq(@fs.read_file(opts.output_path).binary(), b"second")
    opts.timeline_track = "absent"
    let reason = try {
      run_fetch(opts)
      ""
    } catch {
      Failure::Failure(msg) => msg
      e => raise e
    }
    assert_true(reason.contains("no timeline available"), msg=reason)
    assert_eq(@fs.read_file(opts.output_path).binary(), b"second")
  })
}
