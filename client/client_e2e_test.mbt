///|
/// End-to-End tests for Layer 2 `client` (`MoqtClient`, `FrameSplitter`, `SFrameMediaAdapter`):
/// - `Len32`, `AnnexB` (H.264 IDR + non-IDR delta), and `Line` incremental framing roundtrips
/// - Live Native QUIC + MOQT `draft-23` pub/sub & FETCH against `--server-mode=relay`
/// - Multi-chunk large object (> 8 KiB) lossless reassembly + SFrame encryption with epoch ratchet

///|
test "client FrameSplitter handles Len32, AnnexB IDR detection, and Line streams incrementally" {
  // 1. Len32 split across arbitrary byte boundaries.
  let len_sp = @client.FrameSplitter::new(@client.Len32)
  let wire1 = @client.encode_framed_output(@client.Len32, b"alpha"[:])
  let wire2 = @client.encode_framed_output(@client.Len32, b"beta-123"[:])
  let combined = Buffer(capacity=wire1.length() + wire2.length())
  combined.write_bytesview(wire1[:])
  combined.write_bytesview(wire2[:])
  let raw = combined.to_bytes()
  assert_eq(len_sp.feed(raw[0:3]).length(), 0)
  let got = len_sp.feed(raw[3:])
  assert_eq(got.length(), 2)
  assert_eq(got[0].0, b"alpha")
  assert_eq(got[1].0, b"beta-123")

  // 2. AnnexB H.264 start codes: NAL type 5 (IDR, 0x65) = keyframe, NAL type 1 (non-IDR, 0x41) = delta.
  let ab_sp = @client.FrameSplitter::new(@client.AnnexB)
  let stream = b"\x00\x00\x00\x01\x65idr-data\x00\x00\x01\x41delta-data"
  let part1 = ab_sp.feed(stream[:])
  assert_eq(part1.length(), 1)
  assert_eq(part1[0].0, b"\x00\x00\x00\x01\x65idr-data")
  assert_true(part1[0].1)
  let tail = ab_sp.flush()
  assert_eq(tail.length(), 1)
  assert_eq(tail[0].0, b"\x00\x00\x01\x41delta-data")
  assert_false(tail[0].1)

  // 2b. FFmpeg H.264 SPS (0x67) + PPS (0x68) + IDR (0x65) MUST coalesce into ONE self-decodable keyframe!
  let ff_sp = @client.FrameSplitter::new(@client.AnnexB)
  let ff_stream = b"\x00\x00\x00\x01\x67sps\x00\x00\x00\x01\x68pps\x00\x00\x00\x01\x65idr\x00\x00\x00\x01\x41pframe"
  let ff_part1 = ff_sp.feed(ff_stream[:])
  assert_eq(ff_part1.length(), 1)
  assert_eq(
    ff_part1[0].0,
    b"\x00\x00\x00\x01\x67sps\x00\x00\x00\x01\x68pps\x00\x00\x00\x01\x65idr",
  )
  assert_true(ff_part1[0].1)
  let ff_tail = ff_sp.flush()
  assert_eq(ff_tail.length(), 1)
  assert_eq(ff_tail[0].0, b"\x00\x00\x00\x01\x41pframe")
  assert_false(ff_tail[0].1)

  // 3. Line framing (newline-delimited JSON / AI Agent stream).
  let line_sp = @client.FrameSplitter::new(@client.Line)
  let lines = line_sp.feed(b"{\"role\":\"agent\"}\r\n{\"tok\":\"hi\"}"[:])
  assert_eq(lines.length(), 1)
  assert_eq(lines[0].0, b"{\"role\":\"agent\"}")
  let rem = line_sp.flush()
  assert_eq(rem.length(), 1)
  assert_eq(rem[0].0, b"{\"tok\":\"hi\"}")
}

///|
async test "Phase 4.1: MoqtClient E2E plaintext, large object reassembly, FETCH, and SFrame epoch ratchet against relay" {
  let cfg = @server.LunaCastConfig::default().with_overrides(
    listen_udp="127.0.0.1:0",
    allow_unauthenticated=true,
    server_mode=@server.ServerMode::Relay,
  )
  let worker = @server.WorkerRuntime::new(cfg)
  let ready_q : @async.Queue[@server.WorkerReadyInfo] = @async.Queue(
    kind=Blocking(1),
  )
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      worker.run(on_ready=info => {
        ignore(ready_q.try_put(info) catch { _ => false })
      })
    })
    let info = ready_q.get()
    let ep = info.quic_addr.to_string()
    let ccfg = @client.MoqtClientConfig::new(
      ep,
      trusted_cert_ders=[info.cert_der],
      high_throughput=true,
    )
    let pub_cli = @client.MoqtClient::connect(ccfg)
    let sub_cli = @client.MoqtClient::connect(ccfg)
    assert_true(pub_cli.wait_established())
    assert_true(sub_cli.wait_established())
    assert_true(!pub_cli.peer_implementation().is_empty())

    let ns = @client.parse_track_namespace("cli/e2e/demo").unwrap()
    let track : @wire.FullTrackName = { track_ns: ns, name: b"video-sframe", }
    assert_true(pub_cli.publish_track(track, 0UL))
    for _i = 0; _i < 25 && pub_cli.pub_ok_count() == 0; _i = _i + 1 {
      pub_cli.pump_once(wait_ms=8)
    }
    assert_eq(pub_cli.pub_ok_count(), 1)
    assert_true(sub_cli.subscribe_track(track))
    for _i = 0; _i < 25 && sub_cli.sub_ok_count() == 0; _i = _i + 1 {
      sub_cli.pump_once(wait_ms=8)
    }
    assert_eq(sub_cli.sub_ok_count(), 1)

    // SFrame encrypt an 8 KiB frame (multi-chunk over QUIC!) at epoch 0, then ratchet to epoch 1!
    let tx_sf = try! @client.SFrameMediaAdapter::from_passphrase(
      "demo", "cli-secret", "cli-pub", "video",
    )
    let rx_sf = try! @client.SFrameMediaAdapter::from_passphrase(
      "demo", "cli-secret", "cli-pub", "video",
    )
    let bad_sf = try! @client.SFrameMediaAdapter::from_passphrase(
      "demo", "wrong-secret", "cli-pub", "video",
    )
    let large_plain = Bytes::make(8_192, b'\xAB')
    let enc0 = try! tx_sf.encrypt_frame(large_plain[:], 1UL, 0UL, true)
    let props0 = @client.build_loc_properties(@client.Video, 100_000UL, true)
    pub_cli.send_subgroup_object(0UL, 1UL, 0UL, props0[:], enc0[:])

    // Ratchet both adapters to epoch 1 and send frame 2.
    assert_eq(try! tx_sf.rotate_ratchet(steps=1U, now_ms=1000UL), 1U)
    assert_eq(try! rx_sf.rotate_ratchet(steps=1U, now_ms=1000UL), 1U)
    let enc1 = try! tx_sf.encrypt_frame(
      b"epoch1-after-ratchet"[:],
      2UL,
      0UL,
      true,
    )
    let props1 = @client.build_loc_properties(@client.Video, 140_000UL, true)
    pub_cli.send_subgroup_object(0UL, 2UL, 0UL, props1[:], enc1[:])

    let got : Array[@client.ReceivedObject] = []
    for _i = 0; _i < 60 && got.length() < 2; _i = _i + 1 {
      pub_cli.pump_once(wait_ms=6)
      sub_cli.pump_once(wait_ms=6)
      for o in sub_cli.take_received_objects() {
        got.push(o)
      }
    }
    assert_eq(got.length(), 2)
    // Verify multi-chunk 8 KiB frame reassembled & decrypted via grace window (epoch 0).
    let mut saw_large = false
    let mut saw_e1 = false
    for obj in got {
      if obj.group_id == 1UL {
        let dec = try! rx_sf.decrypt_frame(
          obj.payload[:],
          obj.group_id,
          obj.object_id,
          true,
          now_ms=1500UL,
        )
        assert_eq(dec, large_plain)
        // Wrong passphrase MUST fail decryption.
        assert_true(
          (Some(
            bad_sf.decrypt_frame(
              obj.payload[:],
              obj.group_id,
              obj.object_id,
              true,
              now_ms=1500UL,
            ),
          ) catch {
            _ => None
          })
          is None,
        )
        saw_large = true
      } else if obj.group_id == 2UL {
        let dec = try! rx_sf.decrypt_frame(
          obj.payload[:],
          obj.group_id,
          obj.object_id,
          true,
          now_ms=1500UL,
        )
        assert_eq(dec, b"epoch1-after-ratchet")
        saw_e1 = true
      }
    }
    assert_true(saw_large)
    assert_true(saw_e1)

    // Verify FETCH pulls cached group from relay!
    let fetch_cli = @client.MoqtClient::connect(ccfg)
    assert_true(fetch_cli.wait_established())
    let filter_param : @wire.MessageParam = {
      ptype: @wire.param_location_filter,
      value: @wire.LocFilter({
        filter_type: @wire.loc_filter_absolute_range,
        start_group: 2UL,
        start_object: 0UL,
        end_group_delta: 1UL,
        end_object: 0UL,
      }),
    }
    assert_true(fetch_cli.send_fetch(track, [filter_param]) is Some(_))
    let fetched : Array[@client.ReceivedObject] = []
    for _i = 0; _i < 40 && fetch_cli.fetch_finished_count() == 0; _i = _i + 1 {
      fetch_cli.pump_once(wait_ms=8)
      for o in fetch_cli.take_received_objects() {
        fetched.push(o)
      }
    }
    for o in fetch_cli.take_received_objects() {
      fetched.push(o)
    }
    assert_true(fetched.length() >= 1)

    // Stage 6.3: Streaming Subgroup `abort_subgroup_stream(code=reset_cancelled)` propagates exact code=0!
    let sg_sid = pub_cli.open_subgroup_stream(0UL, 99UL)
    assert_true(
      pub_cli.write_subgroup_object(sg_sid, 0UL, b""[:], b"tts-chunk-0"[:]),
    )
    for _k = 0; _k < 10; _k = _k + 1 {
      pub_cli.pump_once(wait_ms=5)
      sub_cli.pump_once(wait_ms=5)
    }
    ignore(sub_cli.take_received_objects())
    assert_true(
      pub_cli.abort_subgroup_stream(sg_sid, code=@wire.reset_cancelled),
    )
    let mut saw_cancelled_rst = false
    for _k = 0; _k < 30 && !saw_cancelled_rst; _k = _k + 1 {
      pub_cli.pump_once(wait_ms=5)
      sub_cli.pump_once(wait_ms=5)
      for r in sub_cli.take_subgroup_resets() {
        if r.group_id == 99UL && r.code == @wire.reset_cancelled {
          saw_cancelled_rst = true
        }
      }
    }
    assert_true(saw_cancelled_rst)

    pub_cli.close()
    sub_cli.close()
    fetch_cli.close()
    group.return_immediately(())
  })
}

///|
async test "a live subscription replenishes QUIC credit across multiple stream windows" {
  let cfg = @server.LunaCastConfig::default().with_overrides(
    listen_udp="127.0.0.1:0",
    allow_unauthenticated=true,
    server_mode=@server.ServerMode::Relay,
  )
  let ready : @async.Queue[@server.WorkerReadyInfo] = @async.Queue(
    kind=Blocking(1),
  )
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      @server.WorkerRuntime::new(cfg).run(on_ready=info => {
        ignore(ready.try_put(info) catch { _ => false })
      })
    })
    let info = ready.get()
    let config = @client.MoqtClientConfig::new(info.quic_addr.to_string(), trusted_cert_ders=[
      info.cert_der,
    ])
    let publisher = @client.MoqtClient::connect(config)
    defer publisher.close()
    let initial = publisher.transport_stats()
    assert_false(initial.rtt_sampled)
    assert_eq(initial.smoothed_rtt_us, 0L)
    assert_eq(initial.min_rtt_us, 0L)
    assert_eq(initial.cwnd_bytes, 12_800L)
    assert_eq(initial.bytes_in_flight, 0L)
    assert_eq(initial.packets_in_flight, 0)
    assert_eq(initial.pto_us, 666_000L)
    assert_eq(initial.pto_count, 0)
    let viewer = @client.MoqtClient::connect(config)
    defer viewer.close()
    assert_true(publisher.wait_established())
    assert_true(viewer.wait_established())
    let track : @wire.FullTrackName = {
      track_ns: @client.parse_track_namespace("cli/long").unwrap(),
      name: b"audio",
    }
    let pub_sid = publisher.publish_track_with_props(track, 0UL, []).unwrap()
    for i = 0; i < 50 && publisher.pub_ok_count() == 0; i = i + 1 {
      publisher.pump_once(wait_ms=5)
    }
    assert_eq(publisher.pub_ok_count(), 1)
    assert_true(viewer.subscribe_track(track))
    for i = 0; i < 50 && viewer.sub_ok_count() == 0; i = i + 1 {
      viewer.pump_once(wait_ms=5)
    }
    assert_eq(viewer.sub_ok_count(), 1)
    // One control stream plus one unidirectional stream per group. Keep
    // batches small to isolate stream credit from relay queue capacity.
    let seen : Map[UInt64, Bool] = Map([])
    for batch in 0..<40 {
      for i in 0..<8 {
        let gid = (batch * 8 + i + 1).to_uint64()
        publisher.send_subgroup_object(0UL, gid, 0UL, b""[:], b"frame"[:])
      }
      // No pump ran between writes. All eight stream IDs are pending.
      assert_true(publisher.pending_uni_span() >= 8UL)
      if batch == 0 {
        // The first large frame cannot open behind eight unpumped writes.
        assert_false(publisher.wait_publish_drained(timeout_ms=0))
        assert_false(publisher.wait_publish_slot(4_194_304, timeout_ms=0))
        assert_true(publisher.wait_publish_slot(4_194_304))
        assert_true(publisher.wait_publish_slot(4_194_304, timeout_ms=0))
        assert_true(publisher.pending_uni_span() < 2UL)
      }
      let expected = (batch + 1) * 8
      for i = 0; i < 100 && seen.length() < expected; i = i + 1 {
        publisher.pump_once(wait_ms=1)
        viewer.pump_once(wait_ms=3)
        for obj in viewer.take_received_objects() {
          seen[obj.group_id] = true
        }
      }
      assert_eq(seen.length(), expected)
    }
    // Join the live-only audio track late on a separate capture connection.
    let capture = @client.MoqtClient::connect(config)
    defer capture.close()
    assert_true(capture.wait_established())
    assert_true(capture.subscribe_capture(track))
    assert_false(capture.subscribe_track(track))
    for _ in 0..<100 {
      capture.pump_once(wait_ms=5)
      if capture.sub_ok_count() == 1 {
        break
      }
    }
    assert_eq(capture.sub_ok_count(), 1)
    assert_eq(capture.last_publish_done_status(), None)
    assert_false(capture.capture_drained())
    // The hold interval measures elapsed time, independently of ACK bursts.
    publisher.send_subgroup_object(0UL, 321UL, 0UL, b""[:], b"last"[:])
    let start = @async.now()
    assert_true(publisher.wait_publish_drained(hold_ms=30, timeout_ms=1000))
    assert_true(@async.now() - start >= 29L)
    assert_eq(publisher.pending_uni_span(), 0UL)
    assert_true(publisher.wait_publish_drained(timeout_ms=0))
    let after = publisher.transport_stats()
    assert_true(after.rtt_sampled)
    assert_true(after.latest_rtt_us >= after.min_rtt_us)
    assert_true(after.smoothed_rtt_us >= after.min_rtt_us)
    assert_true(after.rtt_var_us >= 0L)
    assert_true(after.pto_us > after.smoothed_rtt_us)
    assert_true(after.pacing_bytes_per_us > 0.0)
    assert_true(after.cwnd_bytes > 0L)
    assert_eq(after.pto_count, 0)
    assert_true(publisher.send_publish_done(pub_sid))
    for _ in 0..<100 {
      publisher.pump_once(wait_ms=2)
      capture.pump_once(wait_ms=5)
      if capture.capture_drained() {
        break
      }
    }
    assert_true(capture.capture_drained())
    assert_eq(
      capture.last_publish_done_status(),
      Some(@wire.pub_done_track_ended),
    )
    assert_false(capture.capture_interrupted())
    assert_eq(capture.close_code(), None)
    let objects = capture.take_received_objects()
    assert_eq(objects.length(), 1)
    assert_eq(objects[0].payload, b"last")
    // Previously sampled results stay independent of subsequent ACKs.
    assert_false(initial.rtt_sampled)
    group.return_immediately(())
  })
}
