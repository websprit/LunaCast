///|
async test "recorder CLI distinguishes usage, validation and runtime failures before dialing" {
  let addr = "--addr=127.0.0.1:1"
  let missing = "LUNACAST_RECORDER_NO_PASSPHRASE_FIXTURE"
  let opts = recorder_options([
    addr,
    "--allow-insecure-s3",
    "--token-env=" + missing,
  ])
  assert_true(opts.allow_insecure_s3)
  assert_eq(build_rec_client_config(opts).auth_jwt, b"")
  for
    (args, status, expected) in [
      ([], 0, "record|replay"),
      (["-h"], 0, "--from-ms"),
      (["record"], 2, "--addr"),
      (["unknown", addr], 1, "unknown subcommand"),
      (["record", addr], 1, "record requires"),
      (["replay", addr], 1, "replay requires"),
      (["record", addr, "--room=test", "--s3-endpoint=invalid"], 1, "S3"),
      (
        [
          "record",
          addr,
          "--room=test",
          "--sframe-room=test",
          "--sframe-passphrase-env=" + missing,
        ],
        1,
        "unset or empty",
      ),
    ] {
    let out = []
    assert_eq(run_recorder_cli(args[:], msg => out.push(msg)), status)
    assert_eq(out.length(), 1)
    assert_true(out[0].contains(expected), msg=out[0])
  }
  let dir = @fs.tmpdir(prefix="recorder-invalid-")
  defer @fs.rmdir(dir, recursive=true)
  let path = dir + "/incomplete.moqa"
  @fs.write_file(path, b"broken")
  let errors = []
  assert_eq(
    run_recorder_cli(["replay", addr, "--input", path][:], msg => {
      errors.push(msg)
    }),
    1,
  )
  assert_true(
    errors.length() == 1 && errors[0].contains("truncated MOQA header"),
    msg=errors.join(""),
  )
}

///|
fn recorder_sample(
  payload : Bytes,
  properties~ : Bytes = b"",
) -> @client.ReceivedObject {
  {
    track: None,
    track_alias: 1UL,
    group_id: 2UL,
    subgroup_id: 0UL,
    object_id: 0UL,
    properties,
    payload,
  }
}

///|
test "recorder catalog applies contiguous deltas and never rolls back its snapshot" {
  let cursor : RecorderCatalog = { latest: None, }
  let snapshot = recorder_sample(
    b"{\"version\":\"draft-02\",\"tracks\":[{\"name\":\"audio\",\"packaging\":\"loc\",\"isLive\":true}]}",
  )
  let added = {
    ..snapshot,
    object_id: 1UL,
    payload: b"{\"generatedAt\":2,\"deltaUpdate\":[{\"op\":\"add\",\"tracks\":[{\"name\":\"slides\",\"packaging\":\"loc\",\"isLive\":true}]}]}",
  }
  assert_true(cursor.accept("test", added) is None)
  assert_eq(cursor.accept("test", snapshot).unwrap().tracks().length(), 1)
  assert_true(cursor.accept("test", snapshot) is None)
  assert_true(cursor.accept("test", { ..added, object_id: 2UL, }) is None)
  assert_true(cursor.accept("test", { ..added, group_id: 3UL, }) is None)
  assert_true(cursor.accept("test", { ..added, payload: b"{", }) is None)
  let cat = cursor.accept("test", added).unwrap()
  assert_eq(cat.tracks().map(t => t.name()), ["audio", "slides"])
  assert_true(cursor.accept("test", { ..added, object_id: 2UL, }) is None)
  assert_true(cursor.latest is Some((_, 2UL, 1UL)))
  let removed = {
    ..added,
    object_id: 2UL,
    payload: b"{\"generatedAt\":3,\"deltaUpdate\":[{\"op\":\"remove\",\"tracks\":[{\"name\":\"audio\"}]}]}",
  }
  assert_eq(
    cursor.accept("test", removed).unwrap().tracks().map(t => t.name()),
    ["slides"],
  )
  assert_true(
    cursor.accept("test", { ..snapshot, group_id: 3UL, properties: b"\xff", })
    is Some(_),
  )
  assert_true(cursor.accept("test", added) is None)
}

///|
async test "CMAF retains no failed frame and can resume with a valid encrypted access unit" {
  let dir = @fs.tmpdir(prefix="recorder-cmaf-")
  defer @fs.rmdir(dir, recursive=true)
  let state = TrackCmafState::new("room/test/alice/video", dir + "/test", None)
  let pub_media = @client.SFrameMediaAdapter::from_passphrase(
    "test", "demo secret", "alice", "video",
  )
  let recorder = @client.SFrameMediaAdapter::from_passphrase(
    "test", "demo secret", "recorder", "video",
  )
  state.record(recorder_sample(b"", properties=b"\xff"), Some(recorder), 1UL)
  assert_eq(state.decrypt_failures, 1)
  assert_true(state.files.is_empty())
  let parameters = b"\x00\x00\x00\x01\x67\x42\x00\x1e\xf4\x05\x01\xec\x80\x00\x00\x00\x01\x68\xee\x3c\x80"
  state.record(recorder_sample(parameters), None, 2UL)
  assert_true(state.init_written)
  assert_true(state.pending is None)
  let frame = pub_media.encrypt_frame(rec_test_idr[:], 2UL, 0UL, true)
  state.record(recorder_sample(frame), Some(recorder), 3UL)
  assert_true(state.pending is Some(_))
  state.finish()
  assert_eq(state.decrypt_failures, 1)
  assert_eq(state.segments, 1)
  assert_eq(state.files.length(), 2)
  let segment = @fs.read_file(state.files[1]).binary()
  assert_eq(segment[4:8].to_owned(), b"moof")
}

///|
async test "an empty CMAF capture and a denied subscription fail without creating a MOQA file" {
  let dir = @fs.tmpdir(prefix="recorder-no-frames-")
  defer @fs.rmdir(dir, recursive=true)
  for require_token in [true, false] {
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
    @async.with_timeout(12000, () => {
      @async.with_task_group(group => {
        let mut ready : @server.WorkerReadyInfo? = None
        group.spawn_bg(no_wait=true, () => rt.run(on_ready=i => ready = Some(i)))
        while ready is None {
          @async.sleep(1)
        }
        let args = [
          "record",
          "--addr=\{ready.unwrap().quic_addr}",
          "--insecure-dev-cert",
          "--ns=source",
          "--track=video",
          "--format=cmaf",
          "--output-dir",
          dir,
          "--max-seconds=1",
        ]
        let errors = []
        assert_eq(run_recorder_cli(args[:], s => errors.push(s)), 1)
        if require_token {
          assert_eq(errors.length(), 1)
          assert_true(errors[0].contains("SUBSCRIBE rejected"), msg=errors[0])
        } else {
          assert_true(errors.is_empty(), msg=errors.join(""))
        }
        assert_false(@fs.exists(dir + "/recording.moqa"))
        assert_false(@fs.exists(dir + "/recording.moqa.mediatimeline.json"))
      })
    })
  }
}

///|
async test "replay keeps the source namespace and gives archived metadata names distinct publications" {
  let dir = @fs.tmpdir(prefix="recorder-replay-names-")
  defer @fs.rmdir(dir, recursive=true)
  let path = dir + "/tracks.moqa"
  let writer = @archive.MoqaFileWriter::create(path)
  for
    key in ["source/catalog", "source/media-catalog", "source/mediatimeline-2"] {
    writer.append_record({
      track_key: key,
      group_id: 3UL,
      subgroup_id: 0UL,
      object_id: 0UL,
      arrival_ms: 1UL,
      properties: b"",
      payload: rec_test_idr,
    })
  }
  ignore(writer.close_and_finalize())
  let rt = @server.WorkerRuntime::new(
    @server.LunaCastConfig::default().with_overrides(
      listen_udp="127.0.0.1:0",
      server_mode=Relay,
      allow_unauthenticated=true,
    ),
  )
  @async.with_timeout(15000, () => {
    @async.with_task_group(group => {
      let mut ready : @server.WorkerReadyInfo? = None
      group.spawn_bg(no_wait=true, () => {
        rt.run(on_ready=info => ready = Some(info))
      })
      while ready is None {
        @async.sleep(1)
      }
      let common = [
        "--addr=\{ready.unwrap().quic_addr}",
        "--insecure-dev-cert",
        "--output-dir",
        dir,
      ]
      for
        args in [
          ["record", ..common, "--ns=///", "--track=video"],
          ["replay", ..common, "--input", path, "--ns=///"],
        ] {
        let errors = []
        assert_eq(run_recorder_cli(args[:], s => errors.push(s)), 1)
        assert_true(errors.length() == 1 && errors[0].contains("invalid --ns"))
      }
      let args = ["replay", ..common, "--input", path, "--hold-ms=300"]
      let messages = []
      let replay = group.spawn(() => {
        run_recorder_cli(args[:], s => messages.push(s))
      })
      let ns : @wire.TrackNamespace = { parts: [b"source"], }
      let relay = rt.relay()
      while relay.list_published_tracks_in_namespace(ns).length() < 7 &&
            replay.try_wait() is None {
        @async.sleep(1)
      }
      let tracks = relay.list_published_tracks_in_namespace(ns)
      assert_eq(replay.wait(), 0)
      assert_true(messages.is_empty())
      assert_eq(tracks.length(), 7)
      for
        name in [
          b"media-catalog", b"media-catalog_2", b"media-mediatimeline-2", b"catalog",
          b"mediatimeline", b"mediatimeline-2", b"mediatimeline-3",
        ] {
        assert_true(tracks.contains({ track_ns: ns, name, }))
      }
    })
  })
}
