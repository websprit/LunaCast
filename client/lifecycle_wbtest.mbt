///|
test "MOQT endpoints distinguish invalid ports and bracketed loopback addresses" {
  for
    invalid in [
      "", "host", "localhost:", "localhost:0", "[]:123", "[::1]", "[::1:22", "[::1]x2",
      "h:65a", "h:65536",
    ] {
    assert_true(split_endpoint_host_port(invalid) is None, msg=invalid)
    assert_false(is_loopback_endpoint(invalid))
  }
  assert_true(is_loopback_endpoint("[::1]:443"))
  assert_true(is_loopback_endpoint("LOCALHOST:65535"))
  assert_eq(
    split_endpoint_host_port("[2001:db8::1]:8443"),
    Some(("2001:db8::1", 8443)),
  )
  assert_false(is_loopback_endpoint("localhost.example.org:443"))
}

///|
async test "clients reject malformed endpoints and nonlocal development certificates before dialing" {
  for
    (endpoint, insecure, reason) in [
      ("invalid", false, "invalid MOQT endpoint"),
      ("example.org:443", true, "insecure_dev_cert"),
    ] {
    let cfg = MoqtClientConfig::new(endpoint, insecure_dev_cert=insecure)
    try {
      let c = MoqtClient::connect(cfg)
      c.close()
    } catch {
      Failure::Failure(why) => {
        assert_true(why.contains(reason))
        continue
      }
      e => raise e
    }
    fail("unexpected connection to \{endpoint}")
  }
  let loopback = MoqtClient::connect(
    MoqtClientConfig::new("localhost:1", insecure_dev_cert=true),
  )
  assert_false(loopback.wait_established(max_steps=0))
  loopback.close()
  loopback.pump_once()
  assert_false(loopback.is_established())
}

///|
async test "GOAWAY prevents publication, capture and new fetch and namespace requests" {
  let c = MoqtClient::connect(
    MoqtClientConfig::new("127.0.0.1:1", insecure_dev_cert=true),
  )
  defer c.close()
  let setup = @session.MoqtSession::new(Server).build_setup()
  let go = @wire.encode_control_msg(
    Goaway(new_session_uri=b"", timeout_ms=100UL),
  )
  receive_test_bytes(c, 3UL, 0UL, setup + go, false)
  assert_true(c.moqt.peer_goaway_received())
  let track : @wire.FullTrackName = {
    track_ns: { parts: [b"room"], },
    name: b"v",
  }
  assert_false(c.subscribe_capture(track))
  assert_false(c.publish_track(track, 1UL))
  assert_false(c.subscribe_track(track))
  assert_true(c.send_fetch(track, []) is None)
  assert_true(c.publish_namespace(track.track_ns) is None)
  assert_true(c.subscribe_namespace(track.track_ns) is None)
  assert_true(c.capture is None)
  assert_true(c.publications.is_empty())
}

///|
test "audio publication replaces prior cache limits and preserves application properties" {
  let input : Array[@wire.KeyValuePair] = [
    IntPair(6UL, 1UL),
    IntPair(@wire.prop_max_cache_duration, 4000UL),
    @wire.lunacast_audio_track,
  ]
  let props = publication_properties(Some(Audio), input)
  assert_eq(props, [
    input[0],
    IntPair(@wire.prop_max_cache_duration, 0UL),
    @wire.lunacast_audio_track,
  ])
  assert_eq(publication_properties(Some(Data), input), input)
}

///|
async test "subgroup writers evict the oldest open stream, reject duplicate ids and retire after FIN" {
  let c = MoqtClient::connect(
    MoqtClientConfig::new("127.0.0.1:1", insecure_dev_cert=true),
  )
  defer c.close()
  let first = c.open_subgroup_stream(1UL, 0UL)
  for i in 1..<max_client_tx_subgroups {
    ignore(c.open_subgroup_stream(1UL, i.to_uint64()))
  }
  let last = c.open_subgroup_stream(1UL, 300UL, subgroup_id=5UL)
  assert_eq(c.tx_subgroups.length(), max_client_tx_subgroups)
  assert_false(c.finish_subgroup_stream(first))
  assert_true(c.finish_subgroup_stream(first + 4UL))
  assert_true(
    c.media_object_properties(0UL, true, subgroup_stream=last) is None,
  )
  assert_true(
    c.media_object_properties(0UL, true, subgroup_stream=last, track_alias=1UL)
    is None,
  )
  assert_true(c.write_subgroup_object(last, 0UL, b""[:], b"a"[:]))
  assert_false(c.write_subgroup_object(last, 0UL, b""[:], b"a"[:]))
  assert_true(c.write_subgroup_object(last, 1UL, b""[:], b"b"[:], fin=true))
  assert_false(c.finish_subgroup_stream(last))
  assert_false(c.write_subgroup_object(last, 2UL, b""[:], b"c"[:]))
  let sample = c.transport_stats()
  assert_eq(TransportStats::{ ..sample, cwnd_bytes: 0L, }.span_budget(), 1L)
}

///|
test "SFrame adapters reuse the media stream and rotate to a new room epoch" {
  let sender = SFrameMediaAdapter::from_passphrase(
    "room",
    "test secret",
    "alice",
    "audio",
    initial_kid=0UL,
  )
  let receiver = SFrameMediaAdapter::from_passphrase(
    "room", "test secret", "viewer", "audio",
  )
  assert_eq(sender.current_epoch(), 0U)
  assert_eq(sender.fingerprint_hex(), receiver.fingerprint_hex())
  for i in [0UL, 1UL, 2UL] {
    if i == 2UL {
      assert_eq(sender.rotate_passphrase("new secret"), 1U)
      assert_eq(receiver.rotate_passphrase("new secret"), 1U)
    }
    let encoded = sender.encrypt_frame(b"frame"[:], 3UL, i, false)
    assert_eq(
      receiver.decrypt_frame_for(encoded[:], "alice", "audio", 3UL, i, false),
      b"frame",
    )
  }
}

///|
test "oversized Annex B inputs discard incomplete bytes and allow clean recovery" {
  for bytes in [b"abcde", b"\x00\x00\x04\x00", b"\x00\x00"] {
    assert_false(annexb_is_keyframe_unit(bytes[:]))
    assert_false(annexb_is_non_vcl_prefix_unit(bytes[:]))
  }
  let reader = FrameSplitter::new(AnnexB)
  let large = Bytes::make(max_splitter_frame_bytes * 2 + 1, 2)
  let sps = b"\x00\x00\x01\x67sps"
  let frame = b"\x00\x00\x01\x65idr"
  assert_true(reader.feed((sps + frame)[:]).is_empty())
  assert_true(reader.feed(large[:]).is_empty())
  assert_true(reader.feed(frame[:]).is_empty())
  assert_eq(reader.flush(), [(frame, true)])
  assert_true(reader.flush().is_empty())
}
