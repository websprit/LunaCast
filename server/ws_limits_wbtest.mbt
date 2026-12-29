///|
async test "QMUX evicts the oldest mapped stream before admitting stream 257" {
  let count = max_ws_pacer_uni_map_entries + 1
  let config = {
    ..@relay.RelayConfig::default(),
    max_active_streams_per_peer: count,
  }
  let rt = {
    ..fetch_test_worker(b'\x00'),
    relay: @relay.RelayEngine::new(config~),
  }
  let ctx = new_mirror_ctx()
  let pub_id = rt.relay.add_peer().unwrap()
  let viewer = QmuxTestSocket::new()
  let track = repair_test_track
  ignore(rt.relay.register_publisher(pub_id, track, 3UL, kind=Video).unwrap())
  @async.with_task_group(group => {
    let wp = viewer.open(rt, ctx, group)
    viewer.request(Subscribe(request_id=0UL, track~, params=[]))
    assert_true(viewer.response() is SubscribeOk(..))
    for batch in 0..<((count + 15) / 16) {
      let start = batch * 16
      let end = if start + 16 < count { start + 16 } else { count }
      let now = (ctx.clock.now_us() / 1000L).reinterpret_as_uint64()
      for i in start..<end {
        let id = i.to_uint64()
        let chunk = { ..repair_test_chunk(), object_id: id, subgroup_id: id, }
        rt.relay.on_subgroup_header(
          pub_id,
          {
            has_properties: true,
            subgroup_id_mode: Explicit,
            end_of_group: false,
            default_priority: false,
            first_object: true,
            track_alias: 3UL,
            group_id: chunk.group_id,
            subgroup_id: id,
            priority: chunk.priority,
          },
          stream_id=id * 4UL + 6UL,
        )
        assert_eq(
          rt.relay.on_object_chunk(pub_id, chunk, now, stream_id=id * 4UL + 6UL),
          1,
        )
      }
      (wp.wake_rx_fn)()
      for i in start..<end {
        if i == max_ws_pacer_uni_map_entries {
          assert_eq(
            viewer.next(),
            ResetStream(stream_id=7UL, code=@wire.reset_delivery_timeout),
          )
        }
        guard viewer.next() is StreamData(stream_id~, fin=false, data~) else {
          fail("expected live data")
        }
        assert_eq(stream_id, 7UL + i.to_uint64() * 4UL)
        assert_false(data.is_empty())
      }
    }
    assert_true(
      rt.relay.peer_stats(wp.peer_id) is Some({ active_streams, .. }) &&
      active_streams == max_ws_pacer_uni_map_entries,
    )
    viewer.finish()
  })
}

///|
async test "QMUX ingress rate limit also suppresses continuation slices of a refused object" {
  let rt = {
    ..fetch_test_worker(b'\x00'),
    track_rate_limiter: TrackRateLimiter::new(1),
  }
  let ctx = new_mirror_ctx()
  let track = repair_test_track
  let publisher = QmuxTestSocket::new()
  @async.with_task_group(group => {
    ignore(publisher.open(rt, ctx, group))
    publisher.request(
      Publish(request_id=0UL, track~, track_alias=1UL, params=[], track_properties=[]),
    )
    assert_true(publisher.response() is RequestOk(..))
    let buf = Buffer()
    let writer = @wire.SubgroupWriter::new({
      has_properties: false,
      subgroup_id_mode: Zero,
      end_of_group: true,
      default_priority: false,
      first_object: true,
      track_alias: 1UL,
      group_id: 1UL,
      subgroup_id: 0UL,
      priority: b'\x20',
    })
    writer.write_header(buf)
    writer.write_object(buf, 0UL, b""[:], b"ok"[:])
    writer.write_object(
      buf,
      1UL,
      b""[:],
      Bytes::make(ws_qmux_rx_slice_bytes * 2, b'x')[:],
    )
    publisher.send(StreamData(stream_id=6UL, fin=true, data=buf.to_bytes()))
    publisher.request(TrackStatus(request_id=4UL, track~, params=[]), sid=4UL)
    assert_true(publisher.response(sid=4UL) is RequestOk(..))
    let stats = rt.relay.stats()
    assert_eq(stats.total_objects_in, 1UL)
    assert_eq(stats.total_bytes_in, 2UL)
    publisher.finish()
  })
}
