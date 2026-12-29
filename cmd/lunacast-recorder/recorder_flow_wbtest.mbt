///|
fn recorder_options(args : Array[String]) -> RecOpts raise {
  guard parse_rec_opts(args[:]) is Ok(opts) else {
    fail("valid recorder options rejected")
  }
  opts
}

///|
test "recorder rejects numeric overflow and missing arguments before opening an archive" {
  let addr = "--addr=127.0.0.1:1"
  for key in ["--max-objects", "--max-seconds", "--hold-ms"] {
    for n in ["", "-1", "2147483648", "4294967296", "18446744073709551616"] {
      assert_true(parse_rec_opts([addr, "\{key}=\{n}"][:]) is Err(_))
    }
    assert_true(parse_rec_opts([addr, key, "2147483647"][:]) is Ok(_))
  }
  for
    flag in [
      "--addr", "--sni", "--ca-cert", "--token-env", "--token-file", "--room", "--ns",
      "--track", "--format", "--output-dir", "--prefix", "--input", "--from-ms",
      "--sframe-room", "--sframe-passphrase-env", "--s3-endpoint", "--s3-bucket",
      "--s3-region", "--max-objects", "--max-seconds", "--hold-ms", "--unknown",
      "positional", "--format=bad", "--from-ms=9223372036854775808",
    ] {
    assert_true(parse_rec_opts([addr, flag][:]) is Err(_), msg=flag)
  }
  assert_true(parse_rec_opts([][:]) is Err(_))
  let opts = recorder_options([
    addr, "--insecure-dev-cert", "--room", "concert", "--sframe-room", "concert",
    "--sframe-passphrase-env", "RECORDER_PASS", "--s3-endpoint", "https://storage.invalid",
    "--s3-bucket", "archive", "--s3-region", "local", "--allow-insecure-s3=false",
    "--token-env=RECORDER_TEST_JWT",
  ])
  assert_true(opts.insecure_dev_cert)
  assert_eq(opts.sframe_room, "concert")
  assert_eq(opts.room, "concert")
  assert_false(opts.allow_insecure_s3)
  assert_eq(opts.s3_bucket, "archive")
  assert_eq(opts.s3_region, "local")
  assert_eq(safe_filename_part(""), "track")
  assert_eq(safe_filename_part("../a/b:c"), "___a_b_c")
  assert_eq(split_track_key("one"), ("vod", "one"))
}

///|
async test "recorder rejects missing inputs and empty archives locally" {
  let opts = recorder_options(["--addr=127.0.0.1:1"])
  let dir = @fs.tmpdir(prefix="lunacast-empty-")
  defer @fs.rmdir(dir, recursive=true)
  let record = try {
    ignore(run_record(opts))
    ""
  } catch {
    Failure::Failure(msg) => msg
    e => raise e
  }
  assert_true(record.contains("record requires"))
  let replay = try {
    run_replay(opts)
    ""
  } catch {
    Failure::Failure(msg) => msg
    e => raise e
  }
  assert_true(replay.contains("replay requires"))
  opts.input_path = dir + "/empty.moqa"
  let writer = @archive.MoqaFileWriter::create(opts.input_path)
  ignore(writer.close_and_finalize())
  let empty = try {
    run_replay(opts)
    ""
  } catch {
    Failure::Failure(msg) => msg
    e => raise e
  }
  assert_true(empty.contains("0 records"))
}

///|
let rec_test_idr = b"\x00\x00\x00\x01\x67\x42\x00\x1e\xf4\x05\x01\xec\x80\x00\x00\x00\x01\x68\xee\x3c\x80\x00\x00\x00\x01\x65\x88\x84"

///|
async fn check_replay_delivery(opts : RecOpts) -> Unit {
  let viewer = @client.MoqtClient::connect(build_rec_client_config(opts))
  defer viewer.close()
  assert_true(viewer.wait_established())
  let tr : @wire.FullTrackName = {
    track_ns: { parts: [b"vod", b"camera"], },
    name: b"video",
  }
  assert_true(viewer.subscribe_capture(tr, rendezvous_timeout_ms=5000UL))
  viewer.pump_once(wait_ms=5)
  @async.with_task_group(group => {
    let replay = group.spawn(() => run_replay(opts))
    let found = []
    for _ in 0..<400 {
      viewer.pump_once(wait_ms=5)
      found.append(viewer.take_received_objects())
      if !found.is_empty() {
        break
      }
    }
    replay.wait()
    assert_eq(found.length(), 1)
    let obj = found[0]
    assert_eq(obj.track, Some(tr))
    assert_eq(obj.group_id, 11UL)
    assert_eq(obj.payload, rec_test_idr)
  })
}

///|
async test "QUIC recording writes lossless MOQA, a seekable index and CMAF then replays the selected group" {
  let dir = @fs.tmpdir(prefix="lunacast-record-")
  defer @fs.rmdir(dir, recursive=true)
  let rt = @server.WorkerRuntime::new(
    @server.LunaCastConfig::default().with_overrides(
      listen_udp="127.0.0.1:0",
      server_mode=Relay,
      allow_unauthenticated=true,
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
      @fs.write_file(dir + "/token", b"\n")
      let common = [
        "--addr",
        info.quic_addr.to_string(),
        "--sni=localhost",
        "--ca-cert",
        dir + "/cert.der",
        "--token-file",
        dir + "/token",
        "--insecure-dev-cert=false",
      ]
      let opts = recorder_options(
        [
          ..common, "--ns", "live/alice", "--track=video", "--output-dir", dir, "--format=both",
          "--prefix", "take.1", "--max-objects=3", "--max-seconds=10",
        ],
      )
      let sender = @client.MoqtClient::connect(build_rec_client_config(opts))
      defer sender.close()
      assert_true(sender.wait_established())
      let tr : @wire.FullTrackName = {
        track_ns: { parts: [b"live", b"alice"], },
        name: b"video",
      }
      assert_true(sender.publish_track(tr, 1UL))
      while sender.pub_ok_count() == 0 {
        sender.pump_once(wait_ms=5)
      }
      let task = group.spawn(() => run_record(opts))
      let relay = rt.relay()
      let tid = relay.find_track(tr).unwrap()
      while relay.track_subscriber_count(tid) == 0 {
        sender.pump_once(wait_ms=5)
      }
      let delta = b"\x00\x00\x00\x01\x41\x01"
      let frames = [
        (10UL, 0UL, 1000000UL, rec_test_idr),
        (10UL, 1UL, 1040000UL, delta),
        (11UL, 0UL, 1100000UL, rec_test_idr),
      ]
      let path = dir + "/take_1.moqa"
      let mut archived = @archive.moqa_magic.length().to_int64()
      for (g, obj, ts, bytes) in frames {
        let props = @client.build_loc_properties(Video, ts, obj == 0UL)
        sender.send_subgroup_object(1UL, g, obj, props[:], bytes[:])
        assert_true(sender.wait_publish_drained())
        // Each object travels on its own QUIC stream. A publisher ACK
        // only reaches the relay. For this ordered GOP fixture, wait for
        // the recorder's append before sending the next frame.
        let encoded = @archive.encode_moqa_record({
          track_key: "live/alice/video",
          group_id: g,
          subgroup_id: obj,
          object_id: obj,
          arrival_ms: 0UL, // fixed-width field
          properties: props,
          payload: bytes,
        })
        archived += encoded.length().to_int64()
        while !@fs.exists(path) || @fs.file_size(path) < archived {
          sender.pump_once(wait_ms=5)
        }
        assert_eq(@fs.file_size(path), archived)
      }
      assert_true(task.wait())
      sender.close_graceful()
      let records = @archive.read_moqa_file(path)
      assert_eq(records.length(), 3)
      for index, rec in records {
        let (g, oid, ts, bytes) = frames[index]
        assert_eq(rec.track_key, "live/alice/video")
        assert_eq(rec.group_id, g)
        assert_eq(rec.object_id, oid)
        assert_eq(rec.payload, bytes)
        assert_eq(@loc.parse_loc_properties(rec.properties[:]).timestamp, ts)
      }
      let tl = @archive.read_media_timeline_file(path + ".mediatimeline.json")
      assert_eq(tl.seek_by_media_time_ms(99L).unwrap().group_id, 10UL)
      assert_eq(tl.seek_by_media_time_ms(100L).unwrap().group_id, 11UL)
      let prefix = dir + "/take_1_live_alice_video"
      let init = @fs.read_file(prefix + "_init.mp4").binary()
      assert_eq(init[4:8].to_owned(), b"ftyp")
      for suffix in ["_seg1.m4s", "_seg2.m4s"] {
        let segment = @fs.read_file(prefix + suffix).binary()
        assert_eq(segment[4:8].to_owned(), b"moof")
      }
      let replay = recorder_options(
        [
          ..common, "--input", path, "--from-ms=100", "--ns=vod/camera", "--hold-ms=150",
        ],
      )
      check_replay_delivery(replay)
    })
  })
}

///|
async test "room recording follows the signed SFU catalog and writes separate audio and video segments" {
  let dir = @fs.tmpdir(prefix="lunacast-room-record-")
  defer @fs.rmdir(dir, recursive=true)
  let secret = Bytes::make(32, b'\x76')
  let rt = @server.WorkerRuntime::new(
    @server.LunaCastConfig::default().with_overrides(
      listen_udp="127.0.0.1:0",
      server_mode=Sfu,
      auto_room_catalog=true,
      auth_jwt_secret=secret,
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
      let addr = info.quic_addr.to_string()
      let jwt = fn(subject, recorder) raise {
        @server.sign_hs256_jwt(
          @server.build_jwt_claims(
            subject~,
            recorder~,
            root="room/demo",
            generation=1L,
            pub_prefixes=if recorder { [] } else { ["alice"] },
            sub_prefixes=[""],
            exp_sec=@async.now() / 1000L + 120L,
          ),
          secret[:],
        )
      }
      @fs.write_file(dir + "/token", jwt("archive", true))
      let sender = @client.MoqtClient::connect(
        @client.MoqtClientConfig::new(
          addr,
          server_name="localhost",
          trusted_cert_ders=[info.cert_der],
          auth_jwt=@utf8.encode(jwt("alice", false)),
        ),
      )
      defer sender.close()
      assert_true(sender.wait_established())
      let ns : @wire.TrackNamespace = { parts: [b"room", b"demo", b"alice"], }
      let video : @wire.FullTrackName = { track_ns: ns, name: b"video", }
      let audio : @wire.FullTrackName = { track_ns: ns, name: b"audio", }
      assert_true(sender.publish_track(video, 1UL))
      assert_true(sender.publish_track(audio, 2UL))
      for _ in 0..<200 {
        if sender.pub_ok_count() == 2 {
          break
        }
        sender.pump_once(wait_ms=5)
      }
      assert_eq(sender.pub_ok_count(), 2)
      let opts = recorder_options([
        "--addr",
        addr,
        "--room=demo",
        "--token-file",
        dir + "/token",
        "--output-dir",
        dir,
        "--format=both",
        "--max-objects=2",
        "--max-seconds=6",
        "--insecure-dev-cert",
      ])
      let recording = group.spawn(() => run_record(opts))
      let relay = rt.relay()
      let v = relay.find_track(video).unwrap()
      let a = relay.find_track(audio).unwrap()
      for _ in 0..<500 {
        if relay.track_subscriber_count(v) > 0 &&
          relay.track_subscriber_count(a) > 0 {
          break
        }
        sender.pump_once(wait_ms=5)
      }
      assert_true(relay.track_subscriber_count(v) > 0, msg="video subscription")
      assert_true(relay.track_subscriber_count(a) > 0, msg="audio subscription")
      let props = @client.build_loc_properties(Video, 1000UL, true)
      sender.send_subgroup_object(1UL, 1UL, 0UL, props[:], rec_test_idr[:])
      assert_true(sender.wait_publish_drained(hold_ms=10))
      let audio_props = @client.build_loc_properties(
        Audio,
        1200UL,
        true,
        audio_level=b'\x81',
      )
      sender.send_subgroup_object(
        2UL,
        1UL,
        0UL,
        audio_props[:],
        b"\xf8\xff\xfe"[:],
      )
      assert_true(sender.wait_publish_drained(hold_ms=10))
      assert_true(recording.wait())
      let records = @archive.read_moqa_file(dir + "/demo.moqa")
      assert_eq(records.length(), 2)
      for name in ["audio", "video"] {
        assert_true(
          records.any(rec => rec.track_key == "room/demo/alice/" + name),
        )
        let prefix = dir + "/demo_room_demo_alice_" + name
        let media = @fs.read_file(prefix + "_seg1.m4s").binary()
        assert_eq(media[4:8].to_owned(), b"moof")
      }
      sender.close_graceful()
      let replay = recorder_options([
        "--addr",
        addr,
        "--ns=room/demo/archive",
        "--token-file",
        dir + "/token",
        "--insecure-dev-cert",
        "--input",
        dir + "/demo.moqa",
        "--hold-ms=25",
      ])
      @fs.write_file(
        dir + "/token",
        @server.sign_hs256_jwt(
          @server.build_jwt_claims(
            subject="archive",
            root="room/demo",
            pub_prefixes=["archive"],
            sub_prefixes=[""],
            generation=1L,
            exp_sec=@async.now() / 1000L + 120L,
          ),
          secret[:],
        ),
      )
      run_replay(replay)
    })
  })
}
