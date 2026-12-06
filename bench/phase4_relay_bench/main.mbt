///|
/// Phase 4 Native Relay benchmark & full-stack L2b+L3+L4 RSS verification harness.
///
/// Modes (passed via CLI arg):
/// - `latency` (default): 1-to-100 fan-out benchmark using zero-closure `poll_peer_next`,
///   deferring ACKs to the next frame tick (real non-zero in-flight watermarks), touching
///   emitted prefix + payload bytes to defeat dead-code elimination, and reporting P50/P95/P99/Max
///   latency in microseconds plus honest zero-copy slice-delivery rate.
/// - `rss-base`: initialize empty engine (baseline process RSS for OS-level `/usr/bin/time -l`).
/// - `rss-relay-1000`: attach 1,000 active L4 `RelayEngine` peers.
/// - `rss-stack-1000`: attach 1,000 active L2b (`H3WebTransportServer`) + L3 (`MoqtSession`
///   established + subscribed) + L4 (`RelayEngine` peer with active stream) connections.
/// - `soak`: 30-minute equivalent (54,000 distinct heap-allocated 4 KiB frames @ 30fps across
///   80 windowed tracks = 216 MiB injected) verifying strict 64 MiB global cache cap flatness.

///|
fn mk_loc_props(ts : UInt64, independent : Bool, discardable : Bool) -> Bytes {
  let b0 = @loc.frame_marking_byte0(
    start_of_frame=true,
    end_of_frame=true,
    independent~,
    discardable~,
    base_layer_sync=independent,
    temporal_id=if discardable { b'\x01' } else { b'\x00' },
  )
  let mark = Bytes::from_array([b0])
  let meta = try! @loc.LocFastMeta::build(
    timescale=90000UL,
    timestamp=ts,
    marking=mark[:],
  )
  let buf = Buffer(capacity=64)
  try! @loc.encode_loc_properties(buf, meta)
  buf.to_bytes()
}

///|
#valtype
priv struct InFlightCredit {
  stream_id : UInt64
  bytes : Int32
}

///|
fn run_latency_bench(
  rounds : Int32,
  subscribers : Int32,
  payload_bytes : Int32,
) -> Unit {
  let engine = @relay.RelayEngine::new()
  let pub_p = engine.add_peer().unwrap()
  let track : @wire.FullTrackName = {
    track_ns: { parts: [b"bench", b"stage"], },
    name: b"video-hd",
  }
  ignore(engine.register_publisher(pub_p, track, 0UL, kind=Video))

  let viewers : Array[@relay.PeerId] = Array(capacity=subscribers)
  let pending_acks : Array[InFlightCredit] = Array(capacity=subscribers)
  for i = 0; i < subscribers; i = i + 1 {
    let vp = engine.add_peer().unwrap()
    viewers.push(vp)
    pending_acks.push({ stream_id: 0UL, bytes: 0, })
    ignore(engine.subscribe(vp, 0UL, track))
  }

  let kf_props = mk_loc_props(0UL, true, false)
  let dl_props = mk_loc_props(33UL, false, true)
  let payload = Bytes::make(payload_bytes, b'\x5A')
  let mut byte_checksum : UInt64 = 0UL

  // Warmup 100 frames using zero-closure `poll_peer_next`.
  for w = 0; w < 100; w = w + 1 {
    let g = (w / 30).to_uint64()
    let oid = (w % 30).to_uint64()
    let now_ms = (w * 33).to_uint64()
    for v = 0; v < subscribers; v = v + 1 {
      let c = pending_acks[v]
      if c.bytes > 0 {
        engine.on_peer_stream_acked(viewers[v], c.stream_id, c.bytes)
        pending_acks[v] = { stream_id: 0UL, bytes: 0, }
      }
    }
    let ch : @wire.ObjectChunk = {
      delivery: @wire.Subgroup,
      track_alias: 0UL,
      request_id: 0UL,
      group_id: g,
      subgroup_id: 0UL,
      object_id: oid,
      priority: b'\x80',
      default_priority: false,
      end_of_group: false,
      status: @wire.obj_status_normal,
      properties: if oid == 0UL {
        kf_props[:]
      } else {
        dl_props[:]
      },
      payload_len: payload_bytes,
      offset: 0,
      data: payload[:],
    }
    ignore(engine.on_object_chunk(pub_p, ch, now_ms))
    for v = 0; v < subscribers; v = v + 1 {
      let vp = viewers[v]
      if engine.poll_peer_next(vp, now_ms)
        is SendSubgroupObject(stream_id~, prefix~, payload=pay, ..) {
        pending_acks[v] = { stream_id, bytes: prefix.length() + pay.length(), }
      }
    }
  }

  let samples : Array[Double] = Array(capacity=rounds)
  let mut total_deliveries = 0UL
  let mut total_slice_bytes = 0UL
  let t_all = @bench.monotonic_clock_start()

  for i = 0; i < rounds; i = i + 1 {
    let frame_idx = i + 100
    let g = (frame_idx / 30).to_uint64()
    let oid = (frame_idx % 30).to_uint64()
    let now_ms = (frame_idx * 33).to_uint64()
    // Return previous tick's in-flight credits before injecting the new frame.
    for v = 0; v < subscribers; v = v + 1 {
      let c = pending_acks[v]
      if c.bytes > 0 {
        engine.on_peer_stream_acked(viewers[v], c.stream_id, c.bytes)
        pending_acks[v] = { stream_id: 0UL, bytes: 0, }
      }
    }
    let ch : @wire.ObjectChunk = {
      delivery: @wire.Subgroup,
      track_alias: 0UL,
      request_id: 0UL,
      group_id: g,
      subgroup_id: 0UL,
      object_id: oid,
      priority: b'\x80',
      default_priority: false,
      end_of_group: false,
      status: @wire.obj_status_normal,
      properties: if oid == 0UL {
        kf_props[:]
      } else {
        dl_props[:]
      },
      payload_len: payload_bytes,
      offset: 0,
      data: payload[:],
    }
    let t0 = @bench.monotonic_clock_start()
    ignore(engine.on_object_chunk(pub_p, ch, now_ms))
    for v = 0; v < subscribers; v = v + 1 {
      let vp = viewers[v]
      while true {
        match engine.poll_peer_next(vp, now_ms) {
          Idle => break
          SendSubgroupObject(stream_id~, prefix~, payload=pay, ..) => {
            let wb = prefix.length() + pay.length()
            total_deliveries += 1UL
            total_slice_bytes += wb.to_uint64()
            // Read prefix + payload bytes so compiler cannot dead-strip slice construction.
            if prefix.length() > 0 {
              byte_checksum += prefix.unsafe_get(0).to_uint64() +
                prefix.unsafe_get(prefix.length() - 1).to_uint64()
            }
            if pay.length() > 0 {
              byte_checksum += pay.unsafe_get(0).to_uint64() +
                pay.unsafe_get(pay.length() - 1).to_uint64()
            }
            pending_acks[v] = { stream_id, bytes: pending_acks[v].bytes + wb, }
          }
          _ => ()
        }
      }
    }
    let elapsed_us = @bench.monotonic_clock_end(t0)
    samples.push(elapsed_us)
  }

  let total_us = @bench.monotonic_clock_end(t_all)
  samples.sort()
  let p50 = samples[samples.length() / 2]
  let p95 = samples[samples.length() * 95 / 100]
  let p99 = samples[samples.length() * 99 / 100]
  let max_us = samples[samples.length() - 1]
  let total_sec = total_us / 1_000_000.0
  let zero_copy_gbps = total_slice_bytes.to_double() *
    8.0 /
    (total_sec * 1_000_000_000.0)
  let obj_per_sec = total_deliveries.to_double() / total_sec

  println(
    "BENCH_LATENCY rounds=\{rounds} subs=\{subscribers} payload=\{payload_bytes}B deliveries=\{total_deliveries} checksum=\{byte_checksum}",
  )
  println("LATENCY_US p50=\{p50} p95=\{p95} p99=\{p99} max=\{max_us}")
  println(
    "THROUGHPUT zero_copy_slice_gbps=\{zero_copy_gbps} deliveries_per_sec=\{obj_per_sec} cache_bytes=\{engine.stats().cache_bytes_used}",
  )
}

///|
priv struct FullStackConn {
  wt : @webtransport_h3.H3WebTransportServer
  moqt : @session.MoqtSession
  peer_id : @relay.PeerId
}

///|
fn run_rss_probe(num_peers : Int32, full_stack : Bool) -> Unit {
  let engine = @relay.RelayEngine::new()
  let pub_p = engine.add_peer().unwrap()
  let track : @wire.FullTrackName = {
    track_ns: { parts: [b"rss", b"room"], },
    name: b"cam",
  }
  ignore(engine.register_publisher(pub_p, track, 0UL, kind=Video))

  let viewers : Array[@relay.PeerId] = Array(capacity=num_peers)
  let conns : Array[FullStackConn] = if full_stack {
    Array(capacity=num_peers)
  } else {
    []
  }
  let cli_setup = try! @session.MoqtSession::new(Client).build_setup()
  let sub_wire = try! @wire.encode_control_msg(
    @wire.ControlMsg::Subscribe(request_id=0UL, track~, params=[]),
  )

  for i = 0; i < num_peers; i = i + 1 {
    let vp = engine.add_peer().unwrap()
    viewers.push(vp)
    let mut tx_alias = 0UL
    if engine.subscribe(vp, 0UL, track) is Ok(tx_alias=ta, ..) {
      tx_alias = ta
    }
    if full_stack {
      let wt = @webtransport_h3.H3WebTransportServer::new()
      ignore(wt.server_init_streams())
      let moqt = @session.MoqtSession::new(
        Server,
        max_data_streams=32,
        max_request_streams=16,
      )
      ignore(try! moqt.build_setup())
      moqt.on_uni_stream_data(2UL, cli_setup[:], false, fn(_) { () })
      moqt.on_bidi_stream_data(0UL, sub_wire[:], false)
      ignore(moqt.respond_subscribe_ok(0UL, tx_alias))
      ignore(moqt.take_events())
      ignore(moqt.take_actions())
      conns.push({ wt, moqt, peer_id: vp, })
    }
  }

  let kf_props = mk_loc_props(0UL, true, false)
  let payload = Bytes::make(1200, b'\x42')
  let mut sent = 0UL
  for f = 0; f < 10; f = f + 1 {
    let ch : @wire.ObjectChunk = {
      delivery: @wire.Subgroup,
      track_alias: 0UL,
      request_id: 0UL,
      group_id: 1UL,
      subgroup_id: 0UL,
      object_id: f.to_uint64(),
      priority: b'\x80',
      default_priority: false,
      end_of_group: false,
      status: @wire.obj_status_normal,
      properties: if f == 0 {
        kf_props[:]
      } else {
        b""[:]
      },
      payload_len: 1200,
      offset: 0,
      data: payload[:],
    }
    ignore(engine.on_object_chunk(pub_p, ch, (f * 33).to_uint64()))
    for v = 0; v < viewers.length(); v = v + 1 {
      let vp = viewers[v]
      while true {
        match engine.poll_peer_next(vp, (f * 33).to_uint64()) {
          Idle => break
          SendSubgroupObject(stream_id~, prefix~, payload=pay, ..) => {
            sent += 1UL
            // Keep the last frame unacknowledged so active OutStreamState stays resident!
            if f < 9 {
              engine.on_peer_stream_acked(
                vp,
                stream_id,
                prefix.length() + pay.length(),
              )
            }
          }
          _ => ()
        }
      }
    }
  }
  // Touch `conns` so the compiler keeps all 1,000 WtConn + MoqtSession instances live until exit!
  let mut live_sessions = 0
  for i = 0; i < conns.length(); i = i + 1 {
    if !conns[i].wt.is_closed() &&
      conns[i].moqt.state() == @session.Established &&
      conns[i].peer_id.is_valid() {
      live_sessions += 1
    }
  }
  println(
    "RSS_PROBE full_stack=\{full_stack} peers=\{num_peers} live_sessions=\{live_sessions} sent=\{sent} cache_bytes=\{engine.stats().cache_bytes_used}",
  )
}

///|
fn run_soak_30min() -> Unit {
  let engine = @relay.RelayEngine::new()
  let pub_p = engine.add_peer().unwrap()
  let sub_p = engine.add_peer().unwrap()
  let num_tracks = 80
  for t = 0; t < num_tracks; t = t + 1 {
    let tr : @wire.FullTrackName = {
      track_ns: { parts: [b"soak", b"live"], },
      name: b"track-\{t}",
    }
    ignore(
      engine.register_publisher(
        pub_p,
        tr,
        t.to_uint64(),
        kind=Video,
        cache_mode=Windowed,
      ),
    )
    ignore(engine.subscribe(sub_p, t.to_uint64() * 2UL, tr))
  }
  let kf_props = mk_loc_props(0UL, true, false)
  let mut max_cache = 0L
  let t0 = @bench.monotonic_clock_start()
  for f = 0; f < 54_000; f = f + 1 {
    let alias_id = (f % num_tracks).to_uint64()
    let g = (f / num_tracks).to_uint64()
    let now_ms = (f * 33).to_uint64()
    let frame_payload = Bytes::make(4096, (f & 0xFF).to_byte())
    let ch : @wire.ObjectChunk = {
      delivery: @wire.Subgroup,
      track_alias: alias_id,
      request_id: 0UL,
      group_id: g,
      subgroup_id: 0UL,
      object_id: 0UL,
      priority: b'\x80',
      default_priority: false,
      end_of_group: false,
      status: @wire.obj_status_normal,
      properties: kf_props[:],
      payload_len: 4096,
      offset: 0,
      data: frame_payload[:],
    }
    ignore(engine.on_object_chunk(pub_p, ch, now_ms))
    while true {
      match engine.poll_peer_next(sub_p, now_ms) {
        Idle => break
        SendSubgroupObject(stream_id~, prefix~, payload=pay, ..) =>
          engine.on_peer_stream_acked(
            sub_p,
            stream_id,
            prefix.length() + pay.length(),
          )
        _ => ()
      }
    }
    let cur = engine.stats().cache_bytes_used
    if cur > max_cache {
      max_cache = cur
    }
  }
  let elapsed_ms = @bench.monotonic_clock_end(t0) / 1000.0
  let st = engine.stats()
  println(
    "SOAK_30MIN tracks=\{num_tracks} frames=54000 elapsed_ms=\{elapsed_ms} max_cache_bytes=\{max_cache} final_cache_bytes=\{st.cache_bytes_used} cap_bytes=\{st.cache_cap_bytes} evicted_groups=\{st.cache_evicted_groups}",
  )
}

///|
fn main {
  let args = @env.args()
  let mode = if args.length() >= 2 { args[1] } else { "latency" }
  if mode == "rss-base" {
    run_rss_probe(0, false)
  } else if mode == "rss-relay-1000" {
    run_rss_probe(1000, false)
  } else if mode == "rss-stack-1000" {
    run_rss_probe(1000, true)
  } else if mode == "soak" {
    run_soak_30min()
  } else {
    run_latency_bench(3000, 100, 4096)
  }
}
