///|
async test "recording uploads the original encrypted MOQA object, index and playable CMAF outputs" {
  let dir = @fs.tmpdir(prefix="recorder-upload-")
  defer @fs.rmdir(dir, recursive=true)
  let endpoint = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  defer endpoint.close()
  let uploads : Map[String, Bytes] = Map([])
  let set = fn(name : String, value : String) {
    let old = @env.get_env_var(name)
    @env.set_env_var(name, value)
    fn() {
      match old {
        None => @env.unset_env_var(name)
        Some(v) => @env.set_env_var(name, v)
      }
    }
  }
  let restore_access = set("LUNACAST_S3_ACCESS_KEY", "fixture")
  defer restore_access()
  let restore_secret = set("LUNACAST_S3_SECRET_KEY", "upload-test-secret")
  defer restore_secret()
  let restore_pass = set("LUNACAST_RECORD_TEST_PASS", "recorder-test")
  defer restore_pass()
  let rt = @server.WorkerRuntime::new(
    @server.LunaCastConfig::default().with_overrides(
      listen_udp="127.0.0.1:0",
      server_mode=Relay,
      allow_unauthenticated=true,
    ),
  )
  @async.with_timeout(18000, () => {
    @async.with_task_group(group => {
      group.spawn_bg(no_wait=true, () => {
        endpoint.run_forever((req, reader, conn) => {
          assert_true(req.meth == Put)
          assert_false(uploads.contains(req.path))
          uploads[req.path] = reader.read_all().binary()
          conn.send_response(200, "OK")
          conn.end_response()
        })
      })
      let mut info : @server.WorkerReadyInfo? = None
      group.spawn_bg(no_wait=true, () => rt.run(on_ready=i => info = Some(i)))
      while info is None {
        @async.sleep(1)
      }
      let opts = recorder_options([
        "--addr",
        info.unwrap().quic_addr.to_string(),
        "--insecure-dev-cert",
        "--ns",
        "room/test/alice",
        "--track=video",
        "--output-dir",
        dir,
        "--format=both",
        "--max-objects=1",
        "--sframe-room=test",
        "--sframe-passphrase-env=LUNACAST_RECORD_TEST_PASS",
        "--s3-endpoint",
        "http://\{endpoint.addr}",
        "--allow-insecure-s3",
        "--s3-bucket=archive",
      ])
      let source = @client.MoqtClient::connect(build_rec_client_config(opts))
      defer source.close()
      assert_true(source.wait_established())
      let track : @wire.FullTrackName = {
        track_ns: { parts: [b"room", b"test", b"alice"], },
        name: b"video",
      }
      assert_true(source.publish_track(track, 1UL))
      while source.pub_ok_count() == 0 {
        source.pump_once(wait_ms=5)
      }
      let recorder = group.spawn(() => run_record(opts))
      let relay = rt.relay()
      let tid = relay.find_track(track).unwrap()
      while relay.track_subscriber_count(tid) == 0 {
        source.pump_once(wait_ms=5)
      }
      let media = @client.SFrameMediaAdapter::from_passphrase(
        "test", "recorder-test", "alice", "video",
      )
      let cipher = media.encrypt_frame(rec_test_idr[:], 2UL, 0UL, true)
      let props = @client.build_loc_properties(Video, 1000000UL, true)
      source.send_subgroup_object(1UL, 2UL, 0UL, props[:], cipher[:])
      assert_true(source.wait_publish_drained())
      assert_true(recorder.wait())
      let records = @archive.read_moqa_file(dir + "/recording.moqa")
      assert_eq(records.length(), 1)
      assert_eq(records[0].payload, cipher)
      let base = "recording_room_test_alice_video"
      assert_eq(uploads.length(), 4)
      for
        name in [
          "recording.moqa",
          "recording.moqa.mediatimeline.json",
          base + "_init.mp4",
          base + "_seg1.m4s",
        ] {
        let expected = @fs.read_file(dir + "/" + name).binary()
        assert_eq(uploads["/archive/" + name], expected)
      }
      assert_eq(
        uploads["/archive/" + base + "_seg1.m4s"][4:8].to_owned(),
        b"moof",
      )
      source.close_graceful()
    })
  })
}
