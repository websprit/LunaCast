///|
fn temporal_fixture() -> (
  WorkerRuntime,
  @relay.PeerId,
  @wire.FullTrackName,
  @relay.TrackId,
) raise {
  let rt = WorkerRuntime::new(
    LunaCastConfig::default().with_overrides(
      server_mode=Sfu,
      allow_unauthenticated=true,
    ),
  )
  let publisher = rt.relay.add_peer().unwrap()
  let track : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"demo", b"alice"], },
    name: b"video-720p-sframe",
  }
  let id = rt.relay
    .register_publisher(publisher, track, 1UL, kind=Video)
    .unwrap()
  (rt, publisher, track, id)
}

///|
test "temporal rate estimates count completed ciphertext once across split objects" {
  let (rt, publisher, track, id) = temporal_fixture()
  let piece = fn(
    oid : UInt64,
    tid : Byte,
    size : Int32,
    offset : Int32,
    len : Int32,
    now : UInt64,
  ) -> Unit raise {
    let props = Buffer()
    if offset == 0 {
      @wire.encode_kvps(props, [
        BytesPair(9UL, [(0xC0 + tid.to_int()).to_byte()]),
      ])
    }
    let chunk : @wire.ObjectChunk = {
      delivery: Subgroup,
      track_alias: 1UL,
      request_id: 0UL,
      group_id: 1UL,
      subgroup_id: oid,
      object_id: oid,
      priority: b'\x80',
      default_priority: false,
      end_of_group: false,
      status: @wire.obj_status_normal,
      properties: props.to_bytes()[:],
      payload_len: size,
      offset,
      data: Bytes::make(len, b'\x01')[:],
    }
    ignore(
      rt.relay.on_object_chunk(publisher, chunk, now, on_ingested=(tr, obj) => {
        rt.on_sfu_media_ingested(tr, obj, now.reinterpret_as_int64() * 1000L)
      }),
    )
  }
  piece(0UL, b'\x00', 4000, 0, 4000, 0UL)
  piece(1UL, b'\x02', 90000, 0, 20, 20UL)
  assert_true(rt.temporal_rates.is_empty())
  piece(2UL, b'\x02', 800, 0, 100, 99UL)
  piece(2UL, b'\x02', 800, 100, 700, 100UL)
  assert_eq(rt.temporal_rates[id].start_ms, 100UL)
  for i in 0..<16 {
    let tid : Byte = [b'\x00', b'\x02', b'\x01', b'\x02'][i % 4]
    let size = [2400, 800, 1600, 800][i % 4]
    let now = (150 + i * 50).to_uint64()
    piece((i + 3).to_uint64(), tid, size, 0, 500, now - 1UL)
    piece((i + 3).to_uint64(), tid, size, 500, size - 500, now)
  }
  let (_, layers) = rt.resolve_simulcast_demand_layers(track, track_id=id)
  assert_eq(layers.map(l => l.max_tid), [b'\x00', b'\x01', b'\x07'])
  assert_eq(layers.map(l => l.bitrate_bps), [150_000L, 160_000L, 224_000L])
  assert_true(layers.all(l => l.track == track))
}

///|
test "temporal ladder demand is shared for one tick but grants observe each subscriber's audio and JWT caps" {
  let (rt, publisher, track, id) = temporal_fixture()
  let one = rt.relay.add_peer().unwrap()
  let two = rt.relay.add_peer().unwrap()
  let audio = { ..track, name: b"audio-sframe", }
  ignore(
    rt.relay.register_publisher(publisher, audio, 2UL, kind=Audio).unwrap(),
  )
  for peer in [one, two] {
    assert_true(rt.relay.subscribe(peer, 1UL, track) is Ok(..))
    assert_true(rt.relay.subscribe(peer, 2UL, audio) is Ok(..))
  }
  let streams : Array[(UInt64, SubStreamKind)] = [
    (1UL, SubSubscribe(1UL)),
    (2UL, SubSubscribe(2UL)),
  ]
  let cache : Map[@relay.TrackId, @sfu.VideoTrackDemand] = Map([])
  rt.observe_temporal_rate(id, b'\x02', 800, 100UL)
  let sample = fn(start : Int32, scale : Int32) {
    for i in 0..<16 {
      let tid : Byte = [b'\x00', b'\x02', b'\x01', b'\x02'][i % 4]
      let size = [2400, 800, 1600, 800][i % 4]
      rt.observe_temporal_rate(
        id,
        tid,
        scale * size,
        (start + (i + 1) * 50).to_uint64(),
      )
    }
  }
  sample(100, 1)
  let (reserved, first, _) = rt.collect_sfu_demands(one, streams, cache)
  sample(900, 2)
  let (_, second, _) = rt.collect_sfu_demands(two, streams, cache)
  let (_, fresh, _) = rt.collect_sfu_demands(two, streams, Map([]))
  assert_eq(first, second)
  assert_eq(cache.length(), 1)
  assert_eq(first[0].layers[2].bitrate_bps, 224_000L)
  assert_eq(fresh[0].layers[2].bitrate_bps, 336_000L)
  assert_eq(reserved, 64_000L)
  let grant = fn(cap : Int64) {
    let c : @sfu.TransportCongestion = {
      ..@sfu.TransportCongestion::unconstrained(2_000_000L),
      jwt_rate_cap_bps: cap,
    }
    @sfu.PeerBandwidthAllocator::new().allocate(c, reserved, first, 1000UL)[0]
  }
  assert_eq(grant(200_000L).layer_index, -1)
  assert_eq(grant(220_000L).max_tid, b'\x00')
  assert_eq(grant(240_000L).max_tid, b'\x01')
  assert_eq(grant(320_000L).max_tid, b'\x07')
  let low = { ..track, name: b"video-180p-sframe", }
  ignore(rt.relay.register_publisher(publisher, low, 3UL, kind=Video).unwrap())
  let (_, simulcast, _) = rt.collect_sfu_demands(one, streams, Map([]))
  assert_eq(simulcast[0].layers.map(l => l.track), [low, track])
}

///|
test "temporal estimates require sustained traffic, expire and respect track generation" {
  let (rt, publisher, track, id) = temporal_fixture()
  let prices = fn(tid : @relay.TrackId) {
    rt.resolve_simulcast_demand_layers(track, track_id=tid).1.map(l => {
      l.bitrate_bps
    })
  }
  let fallback = [150_000L, 1_200_000L]
  for i in 0..<8 {
    rt.observe_temporal_rate(id, b'\x00', 700, (i * 50).to_uint64())
  }
  assert_true(rt.temporal_rates.is_empty())
  assert_eq(prices(id), fallback)
  rt.observe_temporal_rate(id, b'\x01', 1, 400UL)
  rt.observe_temporal_rate(id, b'\x01', 1, 1200UL)
  assert_eq(prices(id), fallback)
  for i in 1..<=16 {
    rt.observe_temporal_rate(
      id,
      (i % 2).to_byte(),
      1100,
      (1200 + i * 50).to_uint64(),
    )
  }
  assert_eq(prices(id), [150_000L, 176_000L])
  let newer : @relay.TrackId = { key: { ..id.key, gen: id.key.gen + 1U, }, }
  assert_eq(prices(newer), fallback)
  rt.tick_worker_controllers(new_mirror_ctx(), 4_000_000L)
  assert_true(rt.temporal_rates.is_empty())
  assert_eq(prices(id), fallback)
  rt.observe_temporal_rate(id, b'\x01', 700, 4100UL)
  rt.on_sfu_track_unpublished(track, 4200UL)
  assert_true(rt.temporal_rates.is_empty())
  rt.observe_temporal_rate(id, b'\x01', 700, 4300UL)
  rt.on_sfu_track_published(publisher, track, 4_400_000L)
  assert_true(rt.temporal_rates.is_empty())
}
