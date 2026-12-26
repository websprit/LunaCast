///|
/// Prometheus 0.0.4 Metrics Exporter, Fixed-Bucket Zero-Alloc Histograms,
/// Multi-Worker L2 Metrics Snapshot Aggregation (Plan B), and Structured Control-Plane Logger
/// (`server/metrics.mbt`).

///|
let metrics_snapshot_magic_0 : Byte = b'\x4D' // 'M'

///|
let metrics_snapshot_magic_1 : Byte = b'\x53' // 'S'

///|
let sibling_metrics_ttl_ms : UInt64 = 10_000UL

///|
let sub_setup_bucket_bounds : FixedArray[UInt64] = [
  1UL, 5UL, 10UL, 25UL, 50UL, 100UL, 250UL,
]

///|
let first_frame_bucket_bounds : FixedArray[UInt64] = [
  5UL, 15UL, 30UL, 60UL, 120UL, 250UL, 500UL,
]

///|
let sfu_tick_bucket_bounds : FixedArray[UInt64] = [
  1UL, 2UL, 5UL, 10UL, 25UL, 50UL, sfu_tick_interval_ms,
]

///|
/// Zero-heap-allocation 8-bucket cumulative histogram (`7` finite bounds + `+Inf`).
priv struct FixedHistogram8 {
  /// Non-cumulative per-bucket hits (`[0..6]` finite bounds, `[7]` overflow `+Inf`).
  buckets : FixedArray[UInt64]
  mut sum_ms : UInt64
  mut count : UInt64
}

///|
fn FixedHistogram8::new() -> FixedHistogram8 {
  { buckets: FixedArray::make(8, 0UL), sum_ms: 0UL, count: 0UL, }
}

///|
fn FixedHistogram8::observe_ms(
  self : FixedHistogram8,
  bounds : FixedArray[UInt64],
  val_ms : UInt64,
) -> Unit {
  let mut idx = 7
  for i = 0; i < 7; i = i + 1 {
    if val_ms <= bounds[i] {
      idx = i
      break
    }
  }
  self.buckets[idx] = self.buckets[idx] + 1UL
  self.sum_ms += val_ms
  self.count += 1UL
}

///|
fn FixedHistogram8::clone(self : FixedHistogram8) -> FixedHistogram8 {
  let out = FixedArray::make(8, 0UL)
  for i = 0; i < 8; i = i + 1 {
    out[i] = self.buckets[i]
  }
  { buckets: out, sum_ms: self.sum_ms, count: self.count, }
}

///|
priv struct WorkerMetricsSnapshot {
  worker_slot : Byte
  updated_at_ms : UInt64
  draining : Bool
  active_peers : Int32
  active_tracks : Int32
  active_cascade_pulls : Int32
  cache_bytes_used : Int64
  cache_cap_bytes : Int64
  total_objects_in : UInt64
  total_bytes_in : UInt64
  total_objects_fanned_out : UInt64
  upstream_dedup_hits : UInt64
  late_join_replays : UInt64
  cache_evicted_groups : UInt64
  cache_hits : UInt64
  cache_misses : UInt64
  pacer_dropped_budget : UInt64
  pacer_dropped_ttl : UInt64
  pacer_dropped_stale_group : UInt64
  cascade_upstream_pulls : UInt64
  cascade_bytes_total : UInt64
  active_rooms : Int32
  active_room_participants : Int32
  directory_full_resyncs : UInt64
  sub_setup_hist : FixedHistogram8
  first_frame_hist : FixedHistogram8
  sfu_tick_hist : FixedHistogram8
  upstream_setup_hist : FixedHistogram8
}

///|
fn write_m_u64(buf : Buffer, v : UInt64) -> Unit {
  for s = 56; s >= 0; s = s - 8 {
    buf.write_byte(((v >> s) & 0xFFUL).to_byte())
  }
}

///|
fn read_m_u64(b : BytesView, off : Int32) -> UInt64 {
  let mut acc = 0UL
  for i = 0; i < 8; i = i + 1 {
    acc = (acc << 8) | b.unsafe_get(off + i).to_uint64()
  }
  acc
}

///|
fn write_m_u32(buf : Buffer, v : Int32) -> Unit {
  let u = v.reinterpret_as_uint()
  buf.write_byte(((u >> 24) & 0xFFU).to_byte())
  buf.write_byte(((u >> 16) & 0xFFU).to_byte())
  buf.write_byte(((u >> 8) & 0xFFU).to_byte())
  buf.write_byte((u & 0xFFU).to_byte())
}

///|
fn read_m_u32(b : BytesView, off : Int32) -> Int32 {
  let u = (b.unsafe_get(off).to_uint() << 24) |
    (b.unsafe_get(off + 1).to_uint() << 16) |
    (b.unsafe_get(off + 2).to_uint() << 8) |
    b.unsafe_get(off + 3).to_uint()
  u.reinterpret_as_int()
}

///|
/// The original 312-byte prefix ends after two histograms. The optional
/// SFU tick and upstream pull histograms keep the L2 body below 512 bytes.
let legacy_worker_metrics_wire_len : Int32 = 312

///|
let tick_metrics_wire_len : Int32 = legacy_worker_metrics_wire_len + 80

///|
let worker_metrics_snapshot_wire_len : Int32 = tick_metrics_wire_len + 80

///|
fn encode_worker_metrics_snapshot(snap : WorkerMetricsSnapshot) -> Bytes {
  let buf = Buffer(capacity=worker_metrics_snapshot_wire_len)
  buf.write_byte(metrics_snapshot_magic_0)
  buf.write_byte(metrics_snapshot_magic_1)
  buf.write_byte(snap.worker_slot)
  buf.write_byte(if snap.draining { b'\x01' } else { b'\x00' })
  write_m_u32(buf, snap.active_peers)
  write_m_u32(buf, snap.active_tracks)
  write_m_u32(buf, snap.active_cascade_pulls)
  write_m_u32(buf, snap.active_rooms)
  write_m_u32(buf, snap.active_room_participants)
  write_m_u64(buf, snap.cache_bytes_used.reinterpret_as_uint64())
  write_m_u64(buf, snap.cache_cap_bytes.reinterpret_as_uint64())
  write_m_u64(buf, snap.total_objects_in)
  write_m_u64(buf, snap.total_bytes_in)
  write_m_u64(buf, snap.total_objects_fanned_out)
  write_m_u64(buf, snap.upstream_dedup_hits)
  write_m_u64(buf, snap.late_join_replays)
  write_m_u64(buf, snap.cache_evicted_groups)
  write_m_u64(buf, snap.cache_hits)
  write_m_u64(buf, snap.cache_misses)
  write_m_u64(buf, snap.pacer_dropped_budget)
  write_m_u64(buf, snap.pacer_dropped_ttl)
  write_m_u64(buf, snap.pacer_dropped_stale_group)
  write_m_u64(buf, snap.cascade_upstream_pulls)
  write_m_u64(buf, snap.cascade_bytes_total)
  write_m_u64(buf, snap.directory_full_resyncs)
  for
    h in [
      snap.sub_setup_hist,
      snap.first_frame_hist,
      snap.sfu_tick_hist,
      snap.upstream_setup_hist,
    ] {
    for i = 0; i < 8; i = i + 1 {
      write_m_u64(buf, h.buckets[i])
    }
    write_m_u64(buf, h.sum_ms)
    write_m_u64(buf, h.count)
  }
  buf.to_bytes()
}

///|
fn read_m_histogram(raw : BytesView, off : Int32) -> FixedHistogram8 {
  let h = FixedHistogram8::new()
  for i in 0..<8 {
    h.buckets[i] = read_m_u64(raw, off + 8 * i)
  }
  h.sum_ms = read_m_u64(raw, off + 64)
  h.count = read_m_u64(raw, off + 72)
  h
}

///|
fn decode_worker_metrics_snapshot(
  raw : BytesView,
  now_ms : UInt64,
) -> WorkerMetricsSnapshot? {
  if (
      raw.length() != worker_metrics_snapshot_wire_len &&
      raw.length() != tick_metrics_wire_len &&
      raw.length() != legacy_worker_metrics_wire_len
    ) ||
    raw.unsafe_get(0) != metrics_snapshot_magic_0 ||
    raw.unsafe_get(1) != metrics_snapshot_magic_1 {
    return None
  }
  let worker_slot = raw.unsafe_get(2)
  let draining = raw.unsafe_get(3) != b'\x00'
  let active_peers = read_m_u32(raw, 4)
  let active_tracks = read_m_u32(raw, 8)
  let active_cascade_pulls = read_m_u32(raw, 12)
  let active_rooms = read_m_u32(raw, 16)
  let active_room_participants = read_m_u32(raw, 20)
  let cache_bytes_used = read_m_u64(raw, 24).reinterpret_as_int64()
  let cache_cap_bytes = read_m_u64(raw, 32).reinterpret_as_int64()
  let total_objects_in = read_m_u64(raw, 40)
  let total_bytes_in = read_m_u64(raw, 48)
  let total_objects_fanned_out = read_m_u64(raw, 56)
  let upstream_dedup_hits = read_m_u64(raw, 64)
  let late_join_replays = read_m_u64(raw, 72)
  let cache_evicted_groups = read_m_u64(raw, 80)
  let cache_hits = read_m_u64(raw, 88)
  let cache_misses = read_m_u64(raw, 96)
  let pacer_dropped_budget = read_m_u64(raw, 104)
  let pacer_dropped_ttl = read_m_u64(raw, 112)
  let pacer_dropped_stale_group = read_m_u64(raw, 120)
  let cascade_upstream_pulls = read_m_u64(raw, 128)
  let cascade_bytes_total = read_m_u64(raw, 136)
  let directory_full_resyncs = read_m_u64(raw, 144)
  Some({
    worker_slot,
    updated_at_ms: now_ms,
    draining,
    active_peers,
    active_tracks,
    active_cascade_pulls,
    cache_bytes_used,
    cache_cap_bytes,
    total_objects_in,
    total_bytes_in,
    total_objects_fanned_out,
    upstream_dedup_hits,
    late_join_replays,
    cache_evicted_groups,
    cache_hits,
    cache_misses,
    pacer_dropped_budget,
    pacer_dropped_ttl,
    pacer_dropped_stale_group,
    cascade_upstream_pulls,
    cascade_bytes_total,
    active_rooms,
    active_room_participants,
    directory_full_resyncs,
    sub_setup_hist: read_m_histogram(raw, 152),
    first_frame_hist: read_m_histogram(raw, 232),
    upstream_setup_hist: if raw.length() == worker_metrics_snapshot_wire_len {
      read_m_histogram(raw, tick_metrics_wire_len)
    } else {
      FixedHistogram8::new()
    },
    sfu_tick_hist: if raw.length() >= tick_metrics_wire_len {
      read_m_histogram(raw, legacy_worker_metrics_wire_len)
    } else {
      FixedHistogram8::new()
    },
  })
}

///|
fn WorkerRuntime::capture_local_metrics_snapshot(
  self : WorkerRuntime,
  now_ms : UInt64,
) -> WorkerMetricsSnapshot {
  let st = self.relay.stats()
  let (rooms_cnt, parts_cnt) = match self.cfg.server_mode {
    Sfu => (self.rooms.room_count(), self.rooms.total_participants())
    Relay => (0, 0)
  }
  {
    worker_slot: self.cfg.worker_slot,
    updated_at_ms: now_ms,
    draining: self.draining,
    active_peers: self.relay.external_peer_count(),
    active_tracks: st.active_tracks,
    active_cascade_pulls: self.active_cascade_pull_count(),
    cache_bytes_used: st.cache_bytes_used,
    cache_cap_bytes: st.cache_cap_bytes,
    total_objects_in: st.total_objects_in,
    total_bytes_in: st.total_bytes_in,
    total_objects_fanned_out: st.total_objects_fanned_out,
    upstream_dedup_hits: st.upstream_dedup_hits,
    late_join_replays: st.late_join_replays,
    cache_evicted_groups: st.cache_evicted_groups,
    cache_hits: st.cache_hits,
    cache_misses: st.cache_misses,
    pacer_dropped_budget: st.pacer_dropped_budget,
    pacer_dropped_ttl: st.pacer_dropped_ttl,
    pacer_dropped_stale_group: st.pacer_dropped_stale_group,
    cascade_upstream_pulls: self.cascade_upstream_pulls_total,
    cascade_bytes_total: self.cascade_bytes_total,
    active_rooms: rooms_cnt,
    active_room_participants: parts_cnt,
    directory_full_resyncs: self.directory_full_resyncs_cached,
    sub_setup_hist: self.sub_setup_hist.clone(),
    first_frame_hist: self.first_frame_hist.clone(),
    sfu_tick_hist: self.sfu_tick_hist.clone(),
    upstream_setup_hist: self.upstream_setup_hist.clone(),
  }
}

///|
/// Plan B receiver on Worker 0: ingest a sibling worker's L2 metrics snapshot.
fn WorkerRuntime::ingest_sibling_metrics_snapshot(
  self : WorkerRuntime,
  peer_slot : Byte,
  body : BytesView,
  now_ms : UInt64,
) -> Unit {
  if self.cfg.worker_slot != b'\x00' || peer_slot == b'\x00' {
    return
  }
  if decode_worker_metrics_snapshot(body, now_ms) is Some(snap) &&
    snap.worker_slot == peer_slot {
    if !self.sibling_metrics.contains(peer_slot) &&
      self.sibling_metrics.length() >= 256 {
      return
    }
    self.sibling_metrics[peer_slot] = snap
  }
}

///|
fn collect_ordered_metrics_snapshots(
  rt : WorkerRuntime,
  now_ms : UInt64,
) -> Array[WorkerMetricsSnapshot] {
  let out : Array[WorkerMetricsSnapshot] = [
    rt.capture_local_metrics_snapshot(now_ms),
  ]
  let expired : Array[Byte] = []
  for slot, snap in rt.sibling_metrics {
    if now_ms > snap.updated_at_ms &&
      now_ms - snap.updated_at_ms > sibling_metrics_ttl_ms {
      expired.push(slot)
    } else if slot != rt.cfg.worker_slot {
      out.push(snap)
    }
  }
  for slot in expired {
    rt.sibling_metrics.remove(slot)
  }
  // Sort ascending by `worker_slot` for deterministic Prometheus exposition.
  for i = 1; i < out.length(); i = i + 1 {
    let cur = out[i]
    let mut j = i - 1
    while j >= 0 && out[j].worker_slot > cur.worker_slot {
      out[j + 1] = out[j]
      j -= 1
    }
    out[j + 1] = cur
  }
  out
}

///|
fn write_prom_metric_family(
  sb : StringBuilder,
  name : String,
  help : String,
  mtype : String,
  nid : Int32,
  snaps : Array[WorkerMetricsSnapshot],
  extract : (WorkerMetricsSnapshot) -> String,
) -> Unit {
  sb.write_string("# HELP \{name} \{help}\n")
  sb.write_string("# TYPE \{name} \{mtype}\n")
  for s in snaps {
    let slot = s.worker_slot.to_int()
    let v = extract(s)
    sb.write_string(
      "\{name}{node_id=\"\{nid}\",worker_slot=\"\{slot}\"} \{v}\n",
    )
  }
}

///|
fn write_prom_histogram_family(
  sb : StringBuilder,
  name : String,
  help : String,
  nid : Int32,
  snaps : Array[WorkerMetricsSnapshot],
  bounds : FixedArray[UInt64],
  extract : (WorkerMetricsSnapshot) -> FixedHistogram8,
) -> Unit {
  sb.write_string("# HELP \{name} \{help}\n")
  sb.write_string("# TYPE \{name} histogram\n")
  for s in snaps {
    let slot = s.worker_slot.to_int()
    let h = extract(s)
    let mut cum = 0UL
    for i = 0; i < 7; i = i + 1 {
      cum += h.buckets[i]
      sb.write_string(
        "\{name}_bucket{node_id=\"\{nid}\",worker_slot=\"\{slot}\",le=\"\{bounds[i]}\"} \{cum}\n",
      )
    }
    cum += h.buckets[7]
    sb.write_string(
      "\{name}_bucket{node_id=\"\{nid}\",worker_slot=\"\{slot}\",le=\"+Inf\"} \{cum}\n",
    )
    sb.write_string(
      "\{name}_sum{node_id=\"\{nid}\",worker_slot=\"\{slot}\"} \{h.sum_ms}\n",
    )
    sb.write_string(
      "\{name}_count{node_id=\"\{nid}\",worker_slot=\"\{slot}\"} \{h.count}\n",
    )
  }
}

///|
/// Render Prometheus Text Exposition (`0.0.4`) across Worker 0 and all active L2 sibling workers
/// (Plan B whole-node aggregation, strictly low-cardinality labels).
fn render_prometheus_metrics(
  rt : WorkerRuntime,
  now_ms~ : UInt64 = 0UL,
) -> String {
  let nid = rt.cfg.node_id.to_int()
  let snaps = collect_ordered_metrics_snapshots(rt, now_ms)
  let sb = StringBuilder(capacity=4096 * snaps.length())

  write_prom_metric_family(
    sb,
    "lunacast_node_draining",
    "Whether this worker is draining (1) or healthy (0).",
    "gauge",
    nid,
    snaps,
    s => if s.draining { "1" } else { "0" },
  )
  write_prom_metric_family(
    sb,
    "lunacast_active_peers",
    "Current connected external MOQT peer sessions on this worker.",
    "gauge",
    nid,
    snaps,
    s => s.active_peers.to_string(),
  )
  write_prom_metric_family(
    sb,
    "lunacast_active_tracks",
    "Current active published/pulled tracks on this worker.",
    "gauge",
    nid,
    snaps,
    s => s.active_tracks.to_string(),
  )
  write_prom_metric_family(
    sb,
    "lunacast_cascade_active_pulls",
    "Active outbound L2 loopback + L3 mesh pulls.",
    "gauge",
    nid,
    snaps,
    s => s.active_cascade_pulls.to_string(),
  )
  write_prom_metric_family(
    sb,
    "lunacast_cache_bytes_used",
    "Current group cache memory used in bytes.",
    "gauge",
    nid,
    snaps,
    s => s.cache_bytes_used.to_string(),
  )
  write_prom_metric_family(
    sb,
    "lunacast_cache_cap_bytes",
    "Configured worker global cache budget in bytes.",
    "gauge",
    nid,
    snaps,
    s => s.cache_cap_bytes.to_string(),
  )
  write_prom_metric_family(
    sb,
    "lunacast_objects_in_total",
    "Total MOQT media objects ingested.",
    "counter",
    nid,
    snaps,
    s => s.total_objects_in.to_string(),
  )
  write_prom_metric_family(
    sb,
    "lunacast_bytes_in_total",
    "Total MOQT media payload bytes ingested.",
    "counter",
    nid,
    snaps,
    s => s.total_bytes_in.to_string(),
  )
  write_prom_metric_family(
    sb,
    "lunacast_objects_fanned_out_total",
    "Total MOQT media object deliveries fanned out.",
    "counter",
    nid,
    snaps,
    s => s.total_objects_fanned_out.to_string(),
  )
  write_prom_metric_family(
    sb,
    "lunacast_upstream_dedup_hits_total",
    "Downstream subscriptions served via deduplicated upstream pull.",
    "counter",
    nid,
    snaps,
    s => s.upstream_dedup_hits.to_string(),
  )
  write_prom_metric_family(
    sb,
    "lunacast_late_join_replays_total",
    "Cached objects replayed on late-join subscriptions.",
    "counter",
    nid,
    snaps,
    s => s.late_join_replays.to_string(),
  )
  write_prom_metric_family(
    sb,
    "lunacast_cache_evicted_groups_total",
    "Groups evicted from TrackCache by per-track or global LRU caps.",
    "counter",
    nid,
    snaps,
    s => s.cache_evicted_groups.to_string(),
  )
  write_prom_metric_family(
    sb,
    "lunacast_cache_hits_total",
    "Local TrackCache FETCH hits.",
    "counter",
    nid,
    snaps,
    s => s.cache_hits.to_string(),
  )
  write_prom_metric_family(
    sb,
    "lunacast_cache_misses_total",
    "Local TrackCache FETCH misses forwarded upstream.",
    "counter",
    nid,
    snaps,
    s => s.cache_misses.to_string(),
  )
  sb.write_string(
    "# HELP lunacast_pacer_dropped_objects_total Monotonic PeerPacer dropped objects by reason.\n",
  )
  sb.write_string("# TYPE lunacast_pacer_dropped_objects_total counter\n")
  for s in snaps {
    let slot = s.worker_slot.to_int()
    sb.write_string(
      "lunacast_pacer_dropped_objects_total{node_id=\"\{nid}\",worker_slot=\"\{slot}\",reason=\"budget\"} \{s.pacer_dropped_budget}\n",
    )
    sb.write_string(
      "lunacast_pacer_dropped_objects_total{node_id=\"\{nid}\",worker_slot=\"\{slot}\",reason=\"ttl\"} \{s.pacer_dropped_ttl}\n",
    )
    sb.write_string(
      "lunacast_pacer_dropped_objects_total{node_id=\"\{nid}\",worker_slot=\"\{slot}\",reason=\"stale_group\"} \{s.pacer_dropped_stale_group}\n",
    )
  }
  write_prom_metric_family(
    sb,
    "lunacast_cascade_upstream_pulls_total",
    "Total outbound L2 loopback and L3 mTLS upstream cascade pulls initiated.",
    "counter",
    nid,
    snaps,
    s => s.cascade_upstream_pulls.to_string(),
  )
  write_prom_metric_family(
    sb,
    "lunacast_cascade_bytes_total",
    "Total payload bytes received over L2/L3 upstream cascade links.",
    "counter",
    nid,
    snaps,
    s => s.cascade_bytes_total.to_string(),
  )
  write_prom_metric_family(
    sb,
    "lunacast_active_rooms",
    "Current active SFU rooms on this worker (0 in relay mode).",
    "gauge",
    nid,
    snaps,
    s => s.active_rooms.to_string(),
  )
  write_prom_metric_family(
    sb,
    "lunacast_active_room_participants",
    "Current active SFU room participants on this worker (0 in relay mode).",
    "gauge",
    nid,
    snaps,
    s => s.active_room_participants.to_string(),
  )
  write_prom_metric_family(
    sb,
    "lunacast_directory_full_resyncs_total",
    "Total ClusterDirectory full snapshot resyncs / anti-entropy recoveries.",
    "counter",
    nid,
    snaps,
    s => s.directory_full_resyncs.to_string(),
  )
  // Directory writes for every worker are owned by slot zero.
  if rt.cfg.worker_slot == b'\x00' {
    sb.write_string(
      "# HELP lunacast_route_leases Directory routes by last confirmed lease state.\n",
    )
    sb.write_string("# TYPE lunacast_route_leases gauge\n")
    sb.write_string(
      "# HELP lunacast_route_write_failures_total Failed route publications and withdrawals.\n",
    )
    sb.write_string("# TYPE lunacast_route_write_failures_total counter\n")
    let stats = [
      ("origin", rt.route_leases.lease_stats(now_ms)),
      ("cascade", rt.cascade_tree.lease_stats(now_ms)),
    ]
    for (kind, (pending, live, expired, _)) in stats {
      for
        (state, n) in [
          ("pending", pending),
          ("live", live),
          ("expired", expired),
        ] {
        sb.write_string(
          "lunacast_route_leases{node_id=\"\{nid}\",kind=\"\{kind}\",state=\"\{state}\"} \{n}\n",
        )
      }
    }
    for (kind, (_, _, _, failures)) in stats {
      sb.write_string(
        "lunacast_route_write_failures_total{node_id=\"\{nid}\",kind=\"\{kind}\"} \{failures}\n",
      )
    }
  }
  write_prom_histogram_family(
    sb,
    "lunacast_subscribe_setup_duration_ms",
    "Successful downstream SUBSCRIBE requests, including time waiting for upstream, in milliseconds.",
    nid,
    snaps,
    sub_setup_bucket_bounds,
    s => s.sub_setup_hist,
  )
  write_prom_histogram_family(
    sb,
    "lunacast_upstream_setup_duration_ms",
    "Successful namespace or cascade pulls in milliseconds, once per shared pull.",
    nid,
    snaps,
    sub_setup_bucket_bounds,
    s => s.upstream_setup_hist,
  )
  write_prom_histogram_family(
    sb,
    "lunacast_first_frame_latency_ms",
    "Latency from upstream cascade/ingest start to first media frame in milliseconds.",
    nid,
    snaps,
    first_frame_bucket_bounds,
    s => s.first_frame_hist,
  )
  write_prom_histogram_family(
    sb,
    "lunacast_sfu_tick_duration_ms",
    "SFU control tick duration rounded up to whole milliseconds.",
    nid,
    snaps,
    sfu_tick_bucket_bounds,
    s => s.sfu_tick_hist,
  )
  write_prom_metric_family(
    sb,
    "lunacast_sfu_tick_overruns_total",
    "Total SFU control ticks exceeding the scheduling interval.",
    "counter",
    nid,
    snaps,
    s => s.sfu_tick_hist.buckets[7].to_string(),
  )
  sb.to_string()
}

///|
/// Zero-dependency structured control-plane log formatter supporting `--log-format=text|json`.
fn format_log_event(
  format : LogFormat,
  level : String,
  component : String,
  msg : String,
  fields : Array[(String, String)],
  ts_ms : Int64,
) -> String {
  match format {
    Json => {
      let obj : Map[String, Json] = Map([
        ("ts_ms", Json::number(ts_ms.to_double())),
        ("level", Json::string(level)),
        ("component", Json::string(component)),
        ("msg", Json::string(msg)),
      ])
      for kv in fields {
        obj[kv.0] = Json::string(kv.1)
      }
      Json::object(obj).stringify()
    }
    Text => {
      let sb = StringBuilder(capacity=96)
      sb.write_string("[LunaCast][\{level}][\{component}] \{msg}")
      for kv in fields {
        sb.write_string(" \{kv.0}=\{kv.1}")
      }
      sb.to_string()
    }
  }
}

///|
fn log_event(
  format : LogFormat,
  level : String,
  component : String,
  msg : String,
  fields~ : Array[(String, String)] = [],
) -> Unit {
  println(format_log_event(format, level, component, msg, fields, @async.now()))
}

///|
fn WorkerRuntime::observe_sfu_tick_us(
  self : WorkerRuntime,
  dur_us : Int64,
) -> Unit {
  // A tick that runs even one microsecond past its deadline is an overrun.
  let ms = if dur_us <= 0L {
    0UL
  } else {
    (dur_us.reinterpret_as_uint64() + 999UL) / 1000UL
  }
  self.sfu_tick_hist.observe_ms(sfu_tick_bucket_bounds, ms)
}

///|
fn WorkerRuntime::observe_sub_setup_ms(
  self : WorkerRuntime,
  dur_ms : UInt64,
) -> Unit {
  self.sub_setup_hist.observe_ms(sub_setup_bucket_bounds, dur_ms)
}

///|
fn WorkerRuntime::observe_upstream_setup_ms(
  self : WorkerRuntime,
  dur_ms : UInt64,
) -> Unit {
  self.upstream_setup_hist.observe_ms(sub_setup_bucket_bounds, dur_ms)
}

///|
fn WorkerRuntime::observe_first_frame_ms(
  self : WorkerRuntime,
  dur_ms : UInt64,
) -> Unit {
  self.first_frame_hist.observe_ms(first_frame_bucket_bounds, dur_ms)
}

///|
fn WorkerRuntime::note_track_published_for_metrics(
  self : WorkerRuntime,
  track : @wire.FullTrackName,
  now_us : Int64,
) -> Unit {
  if self.track_pub_start_ms.length() >= 4_096 {
    self.track_pub_start_ms.clear()
  }
  self.track_pub_start_ms[@relay.encode_track_key(track)] = (now_us / 1000L).reinterpret_as_uint64()
}

///|
fn WorkerRuntime::note_first_frame_for_metrics(
  self : WorkerRuntime,
  track : @wire.FullTrackName,
  is_first_piece : Bool,
  now_us : Int64,
) -> Unit {
  if !is_first_piece || self.track_pub_start_ms.is_empty() {
    return
  }
  let tkey = @relay.encode_track_key(track)
  if self.track_pub_start_ms.get(tkey) is Some(start_ms) {
    self.track_pub_start_ms.remove(tkey)
    let now_ms = (now_us / 1000L).reinterpret_as_uint64()
    let dur = if now_ms >= start_ms { now_ms - start_ms } else { 0UL }
    self.observe_first_frame_ms(dur)
  }
}
