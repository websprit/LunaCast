///|
/// An SDK host, with distinct pipes for stdin and stdout. Parse the peer's
/// framing independently so an incorrect length cannot round-trip unnoticed.
priv struct AgentHost {
  send : @pipe.PipeWrite
  input : @pipe.PipeRead
  output : @pipe.PipeWrite
  recv : @pipe.PipeRead
  mut seq : Int64
}

///|
fn AgentHost::new() -> AgentHost raise {
  let (input, send) = @pipe.pipe()
  let (recv, output) = @pipe.pipe()
  { send, input, output, recv, seq: 0L, }
}

///|
fn AgentHost::close(self : AgentHost) -> Unit {
  self.send.close()
  self.input.close()
  self.output.close()
  self.recv.close()
}

///|
async fn AgentHost::serve(self : AgentHost, opts : CliOpts) -> Unit {
  defer self.output.close()
  run_agent_stdio(opts, channel={ input: self.input, output: self.output, })
}

///|
async fn AgentHost::receive(
  self : AgentHost,
  ev : String,
) -> (Map[String, Json], Bytes) {
  let size = self.recv.read_exactly(4)
  let n = read_u32_be_view(size[:], 0)
  assert_true(n >= 4 && n <= 8_388_608)
  let body = self.recv.read_exactly(n)
  let hn = read_u32_be_view(body[:], 0)
  assert_true(hn > 0 && hn <= n - 4)
  guard @json.parse(@utf8.decode(body[4:4 + hn])[:]) is Object(h) else {
    fail("expected a JSON object in the response header")
  }
  assert_eq(json_get_str(h, "ev"), ev)
  (h, body[4 + hn:].to_owned())
}

///|
async fn AgentHost::ready(self : AgentHost, opts : CliOpts) -> Unit {
  let (h, b) = self.receive("ready")
  assert_eq(b, b"")
  assert_eq(json_get_str(h, "addr"), opts.addr)
  assert_true(json_get_bool(h, "track_media_kind", false))
  assert_true(json_get_str(h, "implementation").has_prefix("lunacast/"))
}

///|
async fn AgentHost::command(
  self : AgentHost,
  op : String,
  fields~ : Map[String, Json] = Map([]),
  payload~ : Bytes = b"",
  error~ : String = "",
) -> UInt64 {
  self.seq += 1L
  fields["seq"] = Json::number(self.seq.to_double())
  fields["op"] = Json::string(op)
  let header = @utf8.encode(Json::object(fields).stringify()[:])
  let frame = Buffer()
  write_u32_be_buf(frame, 4 + header.length() + payload.length())
  write_u32_be_buf(frame, header.length())
  frame.write_bytesview(header[:])
  frame.write_bytesview(payload[:])
  self.send.write(frame.to_bytes())
  let (h, b) = self.receive("ack")
  assert_eq(b, b"")
  assert_eq(json_get_i64(h, "seq", -1L), self.seq)
  assert_eq(json_get_str(h, "error"), error, msg=op)
  assert_eq(json_get_bool(h, "ok", !error.is_empty()), error.is_empty(), msg=op)
  json_get_u64(h, "stream_id", 0UL)
}

///|
fn stream_fields(id : UInt64) -> Map[String, Json] {
  { "stream_id": Json::number(id.to_double()) }
}

///|
async fn bind_agent_track(
  rt : @server.WorkerRuntime,
  sender : AgentHost,
  receiver : AgentHost,
  track : String,
  track_alias : Int32,
  kind : String,
  catalog~ : Bool = false,
  timeline~ : Bool = false,
) -> (UInt64, UInt64) {
  let pub_fields : Map[String, Json] = {
    "ns": Json::string("live/studio"),
    "track": Json::string(track),
    "alias": Json::number(track_alias.to_double()),
    "media_kind": Json::string(kind),
  }
  if timeline {
    pub_fields["event_header"] = Json::string("caption")
  }
  let pub_sid = sender.command("publish_track", fields=pub_fields)
  let tr = parse_cmd_track(pub_fields).unwrap()
  let relay = rt.relay()
  while !relay.is_publisher_bound(tr) {
    @async.sleep(2)
  }
  let sid = receiver.command("subscribe_track", fields={
    "ns": Json::string("live/studio"),
    "track": Json::string(track),
    "is_catalog": Json::boolean(catalog),
    "is_event_timeline": Json::boolean(timeline),
  })
  let tid = relay.find_track(tr).unwrap()
  while relay.track_subscriber_count(tid) == 0 {
    @async.sleep(2)
  }
  (pub_sid, sid)
}

///|
async fn with_agents(
  check : async (@server.WorkerRuntime, AgentHost, AgentHost) -> Unit,
) -> Unit {
  with_cli_relay((common, _, rt) => {
    let opts = cli_options(common)
    let sender = AgentHost::new()
    defer sender.close()
    let receiver = AgentHost::new()
    defer receiver.close()
    @async.with_task_group(group => {
      let tx = group.spawn(() => sender.serve(opts))
      let rx = group.spawn(() => receiver.serve(opts))
      sender.ready(opts)
      receiver.ready(opts)
      check(rt, sender, receiver)
      ignore(receiver.command("close"))
      ignore(sender.command("close"))
      rx.wait()
      tx.wait()
    })
  })
}

///|
async test "agent-stdio delivers binary audio, preserves LOC metadata and manages subgroup lifetime" {
  with_agents((rt, sender, receiver) => {
    let (pub_sid, sid) = bind_agent_track(
      rt, sender, receiver, "audio", 3, "audio",
    )
    let audio = b"\xf8\x00\xff\x01\n"
    ignore(
      sender.command(
        "send_object",
        fields={
          "alias": Json::number(3),
          "media_kind": Json::string("audio"),
          "timestamp_us": Json::number(123456),
          "is_keyframe": Json::boolean(true),
          "audio_level_dbov": Json::number(41),
          "voice_activity": Json::boolean(true),
        },
        payload=audio,
      ),
    )
    let (h, data) = receiver.receive("rx_object")
    assert_eq(data, audio)
    assert_eq(json_get_str(h, "ns"), "live/studio")
    assert_eq(json_get_str(h, "track"), "audio")
    assert_eq(json_get_u64(h, "timestamp_us", 0UL), 123456UL)
    assert_eq(json_get_i64(h, "audio_level_dbov", 0L), 41L)
    assert_true(json_get_bool(h, "voice_activity", false))
    ignore(
      sender.command(
        "send_object",
        fields={ "alias": Json::number(3), "media_kind": Json::string("video") },
        error="invalid publication or inconsistent media_kind",
      ),
    )
    for gid in [2, 3] {
      let usid = sender.command("open_subgroup", fields={
        "alias": Json::number(3),
        "group_id": Json::number(gid.to_double()),
      })
      let part = stream_fields(usid)
      part["media_kind"] = Json::string("audio")
      ignore(
        sender.command("write_subgroup_object", fields=part, payload=audio),
      )
      let (event, chunk) = receiver.receive("rx_object")
      assert_eq(chunk, audio)
      assert_eq(json_get_u64(event, "group_id", 0UL), gid.to_uint64())
      if gid == 2 {
        ignore(sender.command("finish_subgroup", fields=stream_fields(usid)))
      } else {
        ignore(sender.command("abort_subgroup", fields=stream_fields(usid)))
        let (reset, empty) = receiver.receive("rx_subgroup_reset")
        assert_eq(empty, b"")
        assert_eq(json_get_u64(reset, "group_id", 0UL), 3UL)
        assert_eq(json_get_u64(reset, "code", 0UL), @wire.reset_cancelled)
      }
    }
    ignore(receiver.command("unsubscribe_track", fields=stream_fields(sid)))
    ignore(sender.command("unpublish_track", fields=stream_fields(pub_sid)))
  })
}

///|
async test "agent-stdio forwards catalog snapshots, sequential deltas and gzip event records" {
  with_agents((rt, sender, receiver) => {
    ignore(
      bind_agent_track(rt, sender, receiver, "catalog", 1, "data", catalog=true),
    )
    ignore(
      bind_agent_track(rt, sender, receiver, "events", 2, "data", timeline=true),
    )
    let ev = @msf.MsfTrack::from_fields({
      "name": Json::string("events"),
      "packaging": Json::string("eventtimeline"),
      "eventType": Json::string("caption"),
      "isLive": Json::boolean(true),
    })
    let cat = @msf.MsfCatalog::new([ev], generated_at_ms=1000L)
    ignore(
      sender.command(
        "send_object",
        fields={ "alias": Json::number(1) },
        payload=@msf.encode_catalog_bytes(Independent(cat)),
      ),
    )
    let (h, b) = receiver.receive("rx_catalog")
    assert_eq(b, b"")
    assert_eq(json_get_str(h, "track"), "catalog")
    assert_true(h.get("tracks") is Some(Array(t)) && t.length() == 1)
    let audio = @msf.MsfTrack::audio(
      "audio",
      codec="opus",
      bitrate=32000L,
      samplerate=48000L,
      channel_config="1",
    )
    let delta : @msf.MsfDelta = { generated_at_ms: 1100L, ops: [Add([audio])], }
    ignore(
      sender.command(
        "send_object",
        fields={ "alias": Json::number(1), "object_id": Json::number(1) },
        payload=@msf.encode_catalog_bytes(Delta(delta)),
      ),
    )
    let (update, _) = receiver.receive("rx_catalog")
    assert_true(update.get("tracks") is Some(Array(t)) && t.length() == 2)
    assert_eq(json_get_i64(update, "object_id", 0L), 1L)
    let records : Array[@msf.EventRecord] = [
      {
        index: Wallclock(1750000000123L),
        data: Json::object({ "text": Json::string("你好, Café") }),
      },
    ]
    let expected = @json.parse(@msf.encode_event_timeline(records)[:])
    for gid in [1, 2] {
      let fields : Map[String, Json] = {
        "alias": Json::number(2),
        "group_id": Json::number(gid.to_double()),
        "gzip": Json::boolean(gid == 1),
      }
      let payload = if gid == 1 {
        @msf.encode_event_timeline_bytes(records)
      } else {
        fields["records"] = expected
        b""
      }
      ignore(sender.command("publish_event_timeline", fields~, payload~))
      let (e, body) = receiver.receive("rx_event_timeline")
      assert_eq(body, b"")
      assert_eq(json_get_str(e, "track"), "events")
      assert_eq(e.get("records"), Some(expected))
      assert_eq(json_get_i64(e, "group_id", 0L), gid.to_int64())
    }
  })
}

///|
async test "agent-stdio reports rejected commands and stops safely at invalid frame boundaries" {
  with_cli_relay((common, _, _) => {
    let opts = cli_options(common)
    for
      ending in [
        b"\x00\x00\x00\x03", b"\x00\x80\x00\x01", b"\x00\x00\x00\x04\x7f\xff\xff\xff",
        b"\x00\x00\x00\x04\xff\xff\xff\xff", b"",
      ] {
      let host = AgentHost::new()
      defer host.close()
      @async.with_task_group(group => {
        let task = group.spawn(() => host.serve(opts))
        host.ready(opts)
        if ending.is_empty() {
          // Split the first header and coalesce its tail with a second command.
          host.send.write(b"\x00\x00\x00\x05\x00")
          @async.sleep(2)
          host.send.write(b"\x00\x00\x01\xff\x00\x00\x00\x06\x00\x00\x00\x02[]")
          for _ in 0..<2 {
            let (h, _) = host.receive("ack")
            assert_eq(json_get_str(h, "error"), "invalid command JSON object")
            assert_false(json_get_bool(h, "ok", true))
          }
          ignore(host.command("typo", error="unknown op: typo"))
          for op in ["publish_track", "subscribe_track"] {
            ignore(host.command(op, error="missing valid ns/track"))
          }
          ignore(
            host.command(
              "publish_track",
              fields={
                "ns": Json::string("live/studio"),
                "track": Json::string("events"),
                "media_kind": Json::string("video"),
                "event_header": Json::string("caption"),
              },
              error="invalid media_kind for track",
            ),
          )
          ignore(
            host.command(
              "send_object",
              fields={ "media_kind": Json::string("other") },
              error="invalid media_kind",
            ),
          )
          ignore(
            host.command(
              "publish_event_timeline",
              payload=b"{}",
              error="invalid eventtimeline records",
            ),
          )
          ignore(
            host.command(
              "publish_event_timeline",
              payload=b"[]",
              error="invalid event timeline media_kind",
            ),
          )
          host.send.close()
        } else {
          host.send.write(ending)
        }
        task.wait()
        assert_true(host.recv.read_some() is None)
      })
    }
  })
}

///|
test "agent subscriber maps room identities, media kind aliases and fallback audio levels" {
  for
    (track, kind) in [
      ("microphone", "audio"),
      ("Audio", "audio"),
      ("share", "screen"),
      ("cam", "video"),
      ("chat", "data"),
    ] {
    assert_eq(
      infer_remote_sframe_identity("room/studio/bob", track, "other", "data"),
      ("bob", kind),
    )
  }
  assert_eq(
    infer_remote_sframe_identity("live/studio", "frames", "fallback", "video"),
    ("fallback", "video"),
  )
  assert_eq(
    parse_cmd_audio_level({ "voice_activity": Json::boolean(true) }),
    Some(b'\x9e'),
  )
  assert_eq(
    parse_cmd_audio_level({ "audio_level_dbov": Json::number(127) }),
    Some(b'\x7f'),
  )
}
