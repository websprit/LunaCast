///|
/// Phase 5 Multi-Process & Full-Stack Network Load / Failover Bot (`bench/lunacast_bench`):
/// Modes:
/// 1. `e2e-4w <server_addr> <cert_seed_hex> <victim_pid_or_0>`:
///    Connects 1 publisher + 8 subscribers across a live 4-worker `lunacast` OS process cluster,
///    streams LOC video objects, migrates client UDP source ports mid-flight, optionally verifies
///    0 drops while external harness sends `SIGKILL` to a sibling worker PID, and reports latency!
/// 2. `rss-clients <server_addr> <cert_seed_hex> <num_conns>`:
///    Establishes `num_conns` live `moonquic` + `MoqtSession` UDP connections against a running
///    `lunacast` server so external harness measures true full-stack OS Max RSS per connection!

///|
fn mk_kf_props(ts : UInt64) -> Bytes {
  let b0 = @loc.frame_marking_byte0(
    start_of_frame=true,
    end_of_frame=true,
    independent=true,
    discardable=false,
    base_layer_sync=true,
    temporal_id=b'\x00',
  )
  let mark = Bytes::from_array([b0])
  let meta = try! @loc.LocFastMeta::build(
    timescale=90_000UL,
    timestamp=ts,
    marking=mark[:],
  )
  let buf = Buffer(capacity=16)
  try! @loc.encode_loc_properties(buf, meta)
  buf.to_bytes()
}

///|
fn parse_int_arg(s : StringView, fallback : Int32) -> Int32 {
  let mut acc = 0
  if s.length() == 0 {
    return fallback
  }
  for ch in s {
    let c = ch.to_int()
    if c < 48 || c > 57 {
      return fallback
    }
    acc = acc * 10 + (c - 48)
  }
  acc
}

///|
async fn run_e2e_4w(server_ep : String, cert_der : Bytes) -> Unit {
  let num_subs = 8
  let track : @wire.FullTrackName = {
    track_ns: { parts: [b"bench", b"phase5"], },
    name: b"video",
  }

  let pub_cli = @testkit.MoqtNetClient::connect(
    server_ep,
    cert_der,
    high_throughput=true,
  )
  if !pub_cli.wait_established(max_steps=120) {
    abort("publisher failed establishing MOQT session")
  }
  ignore(pub_cli.publish_track(track, 0UL))
  for i = 0; i < 30 && pub_cli.pub_ok_count() == 0; i = i + 1 {
    pub_cli.pump_once(wait_ms=8)
  }
  // Allow L2 Loopback `PubNs` announcement to reach all 4 sibling OS worker processes.
  @async.sleep(80)

  let subs : Array[@testkit.MoqtNetClient] = Array(capacity=num_subs)
  for s = 0; s < num_subs; s = s + 1 {
    let sc = @testkit.MoqtNetClient::connect(
      server_ep,
      cert_der,
      high_throughput=true,
    )
    if !sc.wait_established(max_steps=120) {
      abort("subscriber \{s} failed establishing MOQT session")
    }
    ignore(sc.subscribe_track(track))
    subs.push(sc)
  }

  for step = 0; step < 30; step = step + 1 {
    pub_cli.pump_once(wait_ms=2)
    for sc in subs {
      sc.pump_once(wait_ms=4)
    }
  }
  @async.sleep(80)

  let payload = Bytes::make(1200, b'\x6B')
  let mut total_rx = 0
  let mut migrations = 0
  let sub_max_group : FixedArray[UInt64] = FixedArray::make(num_subs, 0UL)
  let sub_rx_counts : FixedArray[Int32] = FixedArray::make(num_subs, 0)
  let t0 = @bench.monotonic_clock_start()

  for g = 1UL; g <= 30UL; g = g + 1UL {
    // At Group 10, signal external harness to SIGKILL a sibling worker MID-STREAM!
    if g == 10UL {
      @stdio.stdout.write("BENCH_4W_MIDFLIGHT\n")
      @async.sleep(150)
    }
    // At Group 10 & Group 20, migrate publisher & all subscribers onto fresh OS UDP ports!
    if g == 10UL || g == 20UL {
      ignore(pub_cli.migrate_udp_socket())
      migrations += 1
      for sc in subs {
        ignore(sc.migrate_udp_socket())
        migrations += 1
      }
    }
    let props = mk_kf_props(g * 3000UL)
    pub_cli.send_subgroup_object(0UL, g, 0UL, props[:], payload[:])
    pub_cli.pump_once(wait_ms=2)
    for poll = 0; poll < 4; poll = poll + 1 {
      for idx = 0; idx < num_subs; idx = idx + 1 {
        let sc = subs[idx]
        sc.pump_once(wait_ms=3)
        for item in sc.take_received_objects() {
          total_rx += 1
          sub_rx_counts[idx] += 1
          if item.0 > sub_max_group[idx] {
            sub_max_group[idx] = item.0
          }
        }
      }
    }
  }
  // Final drain pass.
  for poll = 0; poll < 10; poll = poll + 1 {
    for idx = 0; idx < num_subs; idx = idx + 1 {
      let sc = subs[idx]
      sc.pump_once(wait_ms=5)
      for item in sc.take_received_objects() {
        total_rx += 1
        sub_rx_counts[idx] += 1
        if item.0 > sub_max_group[idx] {
          sub_max_group[idx] = item.0
        }
      }
    }
  }
  let mut surviving_subs = 0
  let detail_sb = StringBuilder(capacity=128)
  for idx = 0; idx < num_subs; idx = idx + 1 {
    if idx > 0 {
      detail_sb.write_char(',')
    }
    detail_sb.write_string(
      "s\{idx}:ok=\{subs[idx].sub_ok_count()}/rx=\{sub_rx_counts[idx]}/g=\{sub_max_group[idx]}",
    )
    if sub_max_group[idx] >= 25UL {
      surviving_subs += 1
    }
  }
  let elapsed_ms = @bench.monotonic_clock_end(t0) / 1000.0

  pub_cli.close()
  for sc in subs {
    sc.close()
  }
  @stdio.stdout.write(
    "BENCH_4W_OK subs=\{num_subs} surviving_subs=\{surviving_subs} groups=30 total_received=\{total_rx} port_migrations=\{migrations} elapsed_ms=\{elapsed_ms} detail=[\{detail_sb.to_string()}]\n",
  )
}

///|
async fn run_rss_clients(
  server_ep : String,
  cert_der : Bytes,
  num_conns : Int32,
  hold_ms : Int32,
) -> Unit {
  let track : @wire.FullTrackName = {
    track_ns: { parts: [b"rss", b"fullstack"], },
    name: b"vid",
  }
  let pub_cli = @testkit.MoqtNetClient::connect(server_ep, cert_der)
  if !pub_cli.wait_established(max_steps=120) {
    abort("rss publisher failed")
  }
  ignore(pub_cli.publish_track(track, 0UL))
  for i = 0; i < 20 && pub_cli.pub_ok_count() == 0; i = i + 1 {
    pub_cli.pump_once(wait_ms=5)
  }

  let clients : Array[@testkit.MoqtNetClient] = Array(capacity=num_conns)
  for i = 0; i < num_conns; i = i + 1 {
    let c = @testkit.MoqtNetClient::connect(server_ep, cert_der)
    if !c.wait_established(max_steps=120) {
      abort("rss client \{i} failed handshake")
    }
    ignore(c.subscribe_track(track))
    for k = 0; k < 6 && c.sub_ok_count() == 0; k = k + 1 {
      c.pump_once(wait_ms=3)
    }
    clients.push(c)
  }

  // Push one live object across all `num_conns` active QUIC + MOQT + Relay sessions!
  let props = mk_kf_props(0UL)
  pub_cli.send_subgroup_object(0UL, 1UL, 0UL, props[:], b"live-quic-rss"[:])
  pub_cli.pump_once(wait_ms=5)
  let mut delivered = 0
  for c in clients {
    c.pump_once(wait_ms=4)
    delivered += c.take_received_objects().length()
  }
  @stdio.stdout.write(
    "RSS_CLIENTS_READY conns=\{num_conns} delivered=\{delivered}\n",
  )
  @async.sleep(hold_ms)

  pub_cli.close()
  for c in clients {
    c.close()
  }
}

///|
fn percentile_ms(samples : Array[Double], pct : Int32) -> Double {
  if samples.is_empty() {
    return 0.0
  }
  let sorted = samples.copy()
  for i = 1; i < sorted.length(); i = i + 1 {
    let cur = sorted[i]
    let mut j = i - 1
    while j >= 0 && sorted[j] > cur {
      sorted[j + 1] = sorted[j]
      j -= 1
    }
    sorted[j + 1] = cur
  }
  let idx = (sorted.length() - 1) * pct / 100
  sorted[idx]
}

///|
/// Run one reproducible weak-network benchmark cell against `server_ep` (optionally fronted by
/// `udp_netem_proxy`), measuring first-frame latency, E2E object P50/P95/P99 latency, and delivery
/// ratio with `sframe_on = 0|1` (RFC 9605 AES-128-GCM).
async fn run_netem_cell(
  server_ep : String,
  cert_der : Bytes,
  num_subs : Int32,
  bitrate_mbps : Int32,
  sframe_on : Bool,
  num_frames : Int32,
) -> Unit {
  let tag = (@async.now() & 0xFFFF_FFFFL).to_string()
  let track : @wire.FullTrackName = {
    track_ns: {
      parts: [
        b"bench",
        b"netem",
        Bytes::from_iter(tag.iter().map(fn(ch) { ch.to_int().to_byte() })),
      ],
    },
    name: if sframe_on {
      b"video-sframe"
    } else {
      b"video"
    },
  }
  let payload_size = if bitrate_mbps >= 10 { 2400 } else { 900 }
  let raw_payload = Bytes::make(payload_size, b'\x7A')
  let tx_kr = if sframe_on {
    Some(
      @sframe.RoomSFrameKeyring::from_passphrase(
        "bench-netem", "bench-pass-2026",
      ),
    )
  } else {
    None
  }
  let tx_enc = match tx_kr {
    Some(kr) => Some(kr.create_stream_encryptor("pub", "video", 101UL))
    None => None
  }
  let rx_krs : Array[@sframe.RoomSFrameKeyring?] = Array(capacity=num_subs)
  for _i = 0; _i < num_subs; _i = _i + 1 {
    if sframe_on {
      rx_krs.push(
        Some(
          @sframe.RoomSFrameKeyring::from_passphrase(
            "bench-netem", "bench-pass-2026",
          ),
        ),
      )
    } else {
      rx_krs.push(None)
    }
  }

  let pub_cli = @testkit.MoqtNetClient::connect(
    server_ep,
    cert_der,
    high_throughput=true,
  )
  if !pub_cli.wait_established(max_steps=400) {
    abort("netem publisher failed handshake")
  }
  ignore(pub_cli.publish_track(track, 0UL))
  for _i = 0; _i < 120 && pub_cli.pub_ok_count() == 0; _i = _i + 1 {
    pub_cli.pump_once(wait_ms=10)
  }

  let subs : Array[@testkit.MoqtNetClient] = Array(capacity=num_subs)
  let first_frame_ms : Array[Double] = []
  let sub_saw_first = FixedArray::make(num_subs, false)
  let sub_t0 = @bench.monotonic_clock_start()
  for i = 0; i < num_subs; i = i + 1 {
    let sc = @testkit.MoqtNetClient::connect(
      server_ep,
      cert_der,
      high_throughput=true,
    )
    if !sc.wait_established(max_steps=400) {
      abort("netem subscriber \{i} failed handshake")
    }
    ignore(sc.subscribe_track(track))
    pub_cli.pump_once(wait_ms=2)
    subs.push(sc)
  }
  for _step = 0; _step < 150; _step = _step + 1 {
    let mut ready = 0
    for sc in subs {
      if sc.sub_ok_count() > 0 {
        ready += 1
      } else {
        sc.pump_once(wait_ms=8)
      }
    }
    pub_cli.pump_once(wait_ms=2)
    if ready == num_subs {
      break
    }
  }

  let send_ts : Map[UInt64, @bench.Timestamp] = Map([])
  let e2e_samples : Array[Double] = []
  let mut total_rx = 0
  let mut auth_errs = 0
  let t_send_start = @bench.monotonic_clock_start()
  for f = 1; f <= num_frames; f = f + 1 {
    let g = f.to_uint64()
    let props = mk_kf_props(g * 20_000UL)
    let wire_payload = match tx_enc {
      Some(enc) => enc.encrypt_frame(raw_payload[:], g, 0UL, true)
      None => raw_payload
    }
    send_ts[g] = @bench.monotonic_clock_start()
    pub_cli.send_subgroup_object(0UL, g, 0UL, props[:], wire_payload[:])
    pub_cli.pump_once(wait_ms=4)
    for i = 0; i < subs.length(); i = i + 1 {
      subs[i].pump_once(wait_ms=2)
      for obj in subs[i].take_received_objects() {
        let (gid, oid, data) = obj
        if rx_krs[i] is Some(rkr) {
          let dec_ok = (Some(
              rkr.decrypt_frame(data[:], "pub", "video", gid, oid, true),
            ) catch {
              _ => None
            })
            is Some(_)
          if !dec_ok {
            auth_errs += 1
            continue
          }
        }
        total_rx += 1
        if !sub_saw_first[i] {
          sub_saw_first[i] = true
          first_frame_ms.push(@bench.monotonic_clock_end(t_send_start) / 1000.0)
        }
        if send_ts.get(gid) is Some(ts0) {
          e2e_samples.push(@bench.monotonic_clock_end(ts0) / 1000.0)
        }
      }
    }
  }
  // Drain tail in-flight objects under delayed/lossy links, exiting early once all arrive.
  let expected_rx = num_subs * num_frames
  for _tail = 0; _tail < 120 && total_rx < expected_rx; _tail = _tail + 1 {
    pub_cli.pump_once(wait_ms=8)
    for i = 0; i < subs.length(); i = i + 1 {
      subs[i].pump_once(wait_ms=6)
      for obj in subs[i].take_received_objects() {
        let (gid, oid, data) = obj
        if rx_krs[i] is Some(rkr) {
          let dec_ok = (Some(
              rkr.decrypt_frame(data[:], "pub", "video", gid, oid, true),
            ) catch {
              _ => None
            })
            is Some(_)
          if !dec_ok {
            auth_errs += 1
            continue
          }
        }
        total_rx += 1
        if !sub_saw_first[i] {
          sub_saw_first[i] = true
          first_frame_ms.push(@bench.monotonic_clock_end(t_send_start) / 1000.0)
        }
        if send_ts.get(gid) is Some(ts0) {
          e2e_samples.push(@bench.monotonic_clock_end(ts0) / 1000.0)
        }
      }
    }
  }
  let total_elapsed_ms = @bench.monotonic_clock_end(sub_t0) / 1000.0
  let delivery_pct = if expected_rx > 0 {
    total_rx.to_double() * 100.0 / expected_rx.to_double()
  } else {
    0.0
  }
  let ff_p50 = percentile_ms(first_frame_ms, 50)
  let ff_p95 = percentile_ms(first_frame_ms, 95)
  let e2e_p50 = percentile_ms(e2e_samples, 50)
  let e2e_p95 = percentile_ms(e2e_samples, 95)
  let e2e_p99 = percentile_ms(e2e_samples, 99)

  pub_cli.close()
  for sc in subs {
    sc.close()
  }
  let sf_str = if sframe_on { "true" } else { "false" }
  @stdio.stdout.write(
    "{\"subs\":\{num_subs},\"bitrate_mbps\":\{bitrate_mbps},\"sframe\":\{sf_str},\"frames\":\{num_frames},\"received\":\{total_rx},\"expected\":\{expected_rx},\"delivery_pct\":\{delivery_pct},\"first_frame_p50_ms\":\{ff_p50},\"first_frame_p95_ms\":\{ff_p95},\"e2e_p50_ms\":\{e2e_p50},\"e2e_p95_ms\":\{e2e_p95},\"e2e_p99_ms\":\{e2e_p99},\"auth_errors\":\{auth_errs},\"elapsed_ms\":\{total_elapsed_ms}}\n",
  )
}

///|
async fn main {
  let args = @env.args()
  if args.length() < 4 {
    println(
      "Usage: lunacast_bench <e2e-4w|rss-clients|netem-cell> <server_addr> <cert_seed_hex> [args...]",
    )
    return
  }
  let mode = args[1]
  let server_ep = args[2]
  guard @server.decode_hex_bytes(args[3][:]) is Some(seed) &&
    seed.length() == 32 else {
    abort("expected 64-char hex cert seed")
  }
  let base_cfg = @server.LunaCastConfig::default()
  let cert = @server.derive_public_cert(base_cfg.with_overrides(cert_seed=seed))
  if mode == "e2e-4w" {
    run_e2e_4w(server_ep, cert.cert_der())
  } else if mode == "rss-clients" {
    let cnt = if args.length() >= 5 {
      parse_int_arg(args[4][:], 100)
    } else {
      100
    }
    let hold = if args.length() >= 6 {
      parse_int_arg(args[5][:], 600)
    } else {
      600
    }
    run_rss_clients(server_ep, cert.cert_der(), cnt, hold)
  } else if mode == "netem-cell" {
    let subs = if args.length() >= 5 { parse_int_arg(args[4][:], 1) } else { 1 }
    let mbps = if args.length() >= 6 { parse_int_arg(args[5][:], 2) } else { 2 }
    let sf = args.length() >= 7 && (args[6] == "1" || args[6] == "true")
    let frames = if args.length() >= 8 {
      parse_int_arg(args[7][:], 12)
    } else {
      12
    }
    run_netem_cell(server_ep, cert.cert_der(), subs, mbps, sf, frames)
  } else {
    abort("unknown mode: \{mode}")
  }
}
