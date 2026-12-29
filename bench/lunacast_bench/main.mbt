///|
/// Phase 5 Multi-Process & Full-Stack Network Load / Failover Bot (`bench/lunacast_bench`):
/// Modes:
/// 1. `e2e-4w <server_addr> <cert_seed_hex> [LUNACAST_4W_ACK environment variable]`:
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
    let digit = c - 48
    if acc > (0x7FFF_FFFF - digit) / 10 {
      return fallback
    }
    acc = acc * 10 + digit
  }
  acc
}

///|
async fn run_e2e_4w(
  server_ep : String,
  cert_der : Bytes,
  ack_path~ : String? = None,
) -> String {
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
  defer pub_cli.close()
  guard pub_cli.wait_established(max_steps=120) else {
    fail("publisher failed establishing MOQT session")
  }
  guard pub_cli.publish_track(track, 0UL) else {
    fail("publisher request failed")
  }
  for i = 0; i < 30 && pub_cli.pub_ok_count() == 0; i = i + 1 {
    pub_cli.pump_once(wait_ms=8)
  }
  guard pub_cli.pub_ok_count() > 0 else { fail("publisher not acknowledged") }
  // Allow L2 Loopback `PubNs` announcement to reach all 4 sibling OS worker processes.
  @async.sleep(80)

  let subs : Array[@testkit.MoqtNetClient] = Array(capacity=num_subs)
  defer (for sc in subs {
    sc.close()
  })
  for s = 0; s < num_subs; s = s + 1 {
    let sc = @testkit.MoqtNetClient::connect(
      server_ep,
      cert_der,
      high_throughput=true,
    )
    subs.push(sc)
    guard sc.wait_established(max_steps=120) else {
      fail("subscriber \{s} failed establishing MOQT session")
    }
    guard sc.subscribe_track(track) else {
      fail("subscriber \{s} request failed")
    }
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
      // The harness atomically acknowledges the verified exit of slot 3.
      // Manual runs without an injector retain the normal pacing pause.
      if ack_path is Some(path) {
        for _ in 0..<500 {
          if @fs.exists(path) {
            break
          }
          @async.sleep(10)
        }
        guard @fs.exists(path) else {
          fail("Missing mid-flight worker exit acknowledgement")
        }
        @stdio.stdout.write(@fs.read_file(path).text())
      } else {
        @async.sleep(150)
      }
    }
    // At Group 10 & Group 20, migrate publisher & all subscribers onto fresh OS UDP ports!
    if g == 10UL || g == 20UL {
      guard pub_cli.migrate_udp_socket() > 0 else {
        fail("Publisher UDP migration failed")
      }
      migrations += 1
      for sc in subs {
        guard sc.migrate_udp_socket() > 0 else {
          fail("Subscriber UDP migration failed")
        }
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

  "BENCH_4W_OK subs=\{num_subs} surviving_subs=\{surviving_subs} groups=30 total_received=\{total_rx} port_migrations=\{migrations} elapsed_ms=\{elapsed_ms} detail=[\{detail_sb.to_string()}]\n"
}

///|
let rss_probe_payload : Bytes = b"live-quic-rss"

///|
// A QUIC receive batch may contain only control packets. Give each subscriber
// one pass and allow up to one second for late batches, counting each peer once.
async fn count_rss_deliveries(
  n : Int32,
  flush : async () -> Unit,
  poll : async (Int32) -> Array[(UInt64, UInt64, Bytes)],
) -> Int32 {
  let seen = Array::make(n, false)
  let mut delivered = 0
  let start = @bench.monotonic_clock_start()
  for round in 0..<32 {
    if delivered == n || @async.is_being_cancelled() {
      break
    }
    flush()
    for i in 0..<n {
      if seen[i] {
        continue
      }
      if round > 0 && @bench.monotonic_clock_end(start) >= 1_000_000.0 {
        return delivered
      }
      if poll(i).contains((1UL, 0UL, rss_probe_payload)) {
        seen[i] = true
        delivered += 1
      }
    }
  }
  delivered
}

///|
async fn run_rss_clients(
  server_ep : String,
  cert_der : Bytes,
  num_conns : Int32,
  hold_ms : Int32,
) -> Int32 {
  guard num_conns > 0 else { fail("rss-clients needs at least one subscriber") }
  let track : @wire.FullTrackName = {
    track_ns: { parts: [b"rss", b"fullstack"], },
    name: b"vid",
  }
  let pub_cli = @testkit.MoqtNetClient::connect(server_ep, cert_der)
  defer pub_cli.close()
  if !pub_cli.wait_established(max_steps=120) {
    fail("rss publisher failed")
  }
  guard pub_cli.publish_track(track, 0UL) else {
    fail("rss publish request failed")
  }
  for i = 0; i < 20 && pub_cli.pub_ok_count() == 0; i = i + 1 {
    pub_cli.pump_once(wait_ms=5)
  }
  guard pub_cli.pub_ok_count() > 0 else { fail("rss publish not confirmed") }

  let clients : Array[@testkit.MoqtNetClient] = Array(capacity=num_conns)
  defer (for c in clients {
    c.close()
  })
  for i = 0; i < num_conns; i = i + 1 {
    let c = @testkit.MoqtNetClient::connect(server_ep, cert_der)
    clients.push(c)
    if !c.wait_established(max_steps=120) {
      fail("rss client \{i} failed handshake")
    }
    guard c.subscribe_track(track) else {
      fail("rss client \{i} subscribe request failed")
    }
    for k = 0; k < 32 && c.sub_ok_count() == 0; k = k + 1 {
      c.pump_once(wait_ms=3)
    }
    guard c.sub_ok_count() > 0 else { fail("rss client \{i} not subscribed") }
  }

  // Push one live object across all `num_conns` active QUIC + MOQT + Relay sessions!
  let props = mk_kf_props(0UL)
  pub_cli.send_subgroup_object(0UL, 1UL, 0UL, props[:], rss_probe_payload[:])
  let delivered = count_rss_deliveries(
    num_conns,
    () => pub_cli.pump_once(wait_ms=5),
    i => {
      clients[i].pump_once(wait_ms=4)
      clients[i].take_received_objects()
    },
  )
  @stdio.stdout.write(
    "RSS_CLIENTS_READY conns=\{num_conns} delivered=\{delivered}\n",
  )
  @async.sleep(hold_ms)
  delivered
}

///|
/// Count only authenticated, unique deliveries. An undelivered object has
/// no latency sample and is accounted for separately by expected - received.
fn scheduled_tail(samples : Array[Double]) -> (Double, Int32) {
  let mut peak = 0.0
  let mut slow = 0
  for ms in samples {
    if ms > peak {
      peak = ms
    }
    if ms >= 1000.0 {
      slow += 1
    }
  }
  (peak, slow)
}

///|
fn percentile_ms(samples : Array[Double], pct : Int32) -> Double {
  if samples.is_empty() {
    return 0.0
  }
  let sorted = samples.copy()
  sorted.sort()
  let idx = (sorted.length() - 1) * pct / 100
  sorted[idx]
}

///|
/// Retry a lost subscriber handshake once, before any SUBSCRIBE is issued.
/// Preserve the retry count separately from media delivery measurements.
async fn connect_subscriber(
  ep : String,
  cert : Bytes,
  retries : Ref[Int32],
  initial_restarts : Ref[Int32],
  quic_cc~ : String,
) -> @testkit.MoqtNetClient {
  for attempt in 0..<2 {
    if attempt > 0 {
      retries.val += 1
    }
    let peer = @testkit.MoqtNetClient::connect(
      ep,
      cert,
      high_throughput=true,
      quic_cc~,
    )
    let mut connected = false
    defer (if !connected { peer.close() })
    guard peer.quic_cc() == quic_cc else {
      fail("subscriber QUIC congestion does not match NETEM_CC=\{quic_cc}")
    }
    connected = peer.wait_established(max_steps=600)
    initial_restarts.val += peer.initial_restarts()
    if connected {
      return peer
    }
  }
  fail("subscriber handshake failed twice")
}

///|
/// Epoch 0 for this public test room, computed once as
/// hashlib.pbkdf2_hmac("sha256", b"bench-pass-2026", b"lunacast-sframe-v1:bench-netem", 100000, 32).
/// The publisher still derives it from the passphrase. Only the root is shared:
/// every subscriber authenticates every frame and maintains its own replay window.
fn netem_keyrings(
  num_subs : Int32,
  enabled : Bool,
) -> (@sframe.RoomSFrameKeyring?, Array[@sframe.RoomSFrameKeyring?]) raise @sframe.SFrameError {
  if !enabled {
    return (None, Array::make(num_subs, None))
  }
  let tx = @sframe.RoomSFrameKeyring::from_passphrase(
    "bench-netem", "bench-pass-2026",
  )
  (Some(tx), netem_receivers(num_subs, enabled))
}

///|
fn netem_receivers(
  num_subs : Int32,
  enabled : Bool,
) -> Array[@sframe.RoomSFrameKeyring?] raise @sframe.SFrameError {
  if !enabled {
    return Array::make(num_subs, None)
  }
  let room = "bench-netem"
  let root = b"\x0e\x55\x02\x12\xf0\xf2\xf8\x5b\x1a\xed\x35\xc3\xb7\xa2\xe9\x15" +
    b"\xc6\x60\x69\x9d\xb7\x9b\x45\x6a\x88\xdf\xe9\x49\x3c\x66\x89\x06"
  let rx = Array(capacity=num_subs)
  for _ in 0..<num_subs {
    rx.push(Some(@sframe.RoomSFrameKeyring::from_raw_secret(room, root[:])))
  }
  rx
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
  quic_cc~ : String = @env.get_env_var("NETEM_CC").unwrap_or("newreno"),
  window~ : String = @env.get_env_var("NETEM_WINDOW").unwrap_or("auto"),
  deadline~ : String = @env.get_env_var("NETEM_DELIVERY_MS").unwrap_or("0"),
) -> String {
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
  guard bitrate_mbps > 0 &&
    bitrate_mbps <= 100 &&
    num_subs > 0 &&
    num_subs <= 255 &&
    num_frames > 0 &&
    num_frames <= 100000 else {
    fail("netem expects 1..255 subscribers, 1..100 Mbps, 1..100000 frames")
  }
  guard quic_cc == "newreno" || quic_cc == "bbr" else {
    fail("NETEM_CC must be newreno or bbr")
  }
  let deadline_ms = parse_int_arg(deadline[:], -1)
  guard deadline_ms >= 0 &&
    deadline_ms <= 60_000 &&
    deadline_ms.to_string() == deadline else {
    fail("NETEM_DELIVERY_MS must be 0..60000")
  }
  // Nominal 50 fps, excluding protocol and SFrame overhead.
  let payload_size = bitrate_mbps * 2500
  let mode = NetemWindow::parse(window)
  let raw_payload = Bytes::make(payload_size, b'\x7A')
  let (tx_kr, rx_krs) = netem_keyrings(num_subs, sframe_on)
  let tx_enc = match tx_kr {
    Some(kr) => Some(kr.create_stream_encryptor("pub", "video", 101UL))
    None => None
  }

  let pub_cli = @testkit.MoqtNetClient::connect(
    server_ep,
    cert_der,
    high_throughput=true,
    quic_cc~,
  )
  defer pub_cli.close()
  if !pub_cli.wait_established(max_steps=400) {
    fail(
      "netem publisher failed handshake after \{pub_cli.initial_restarts()} Initial restarts",
    )
  }
  let actual_cc = pub_cli.quic_cc()
  guard actual_cc == quic_cc else {
    fail(
      "publisher QUIC congestion \{actual_cc} does not match NETEM_CC=\{quic_cc}",
    )
  }
  guard pub_cli.publish_track(track, 0UL) else {
    fail("publisher request failed")
  }
  for _i = 0; _i < 120 && pub_cli.pub_ok_count() == 0; _i = _i + 1 {
    guard pub_cli.is_established() else {
      fail("publisher closed before confirmation")
    }
    if pub_cli.last_req_error() is Some(code) {
      fail("publisher rejected with code \{code}")
    }
    pub_cli.pump_once(wait_ms=10)
  }

  guard pub_cli.pub_ok_count() > 0 else { fail("publisher not acknowledged") }
  let first_frame_ms : Array[Double] = []
  let send_ts : Map[UInt64, @bench.Timestamp] = Map([])
  let e2e_samples : Array[Double] = []
  let scheduled_samples : Array[Double] = []
  let feedback = NetemFeedback::new()
  let mut total_rx = 0
  let mut auth_errs = 0
  let mut closed_early = 0
  let setup_retries = Ref(0)
  let initial_restarts = Ref(pub_cli.initial_restarts())
  let expected_rx = num_subs * num_frames
  let sub_t0 = @bench.monotonic_clock_start()
  let mut t_send_start = sub_t0
  let mut publish_ms = 0.0
  let mut blocked_ms = 0.0
  // Each client has one reader. Serial waits multiply the RTT by N and
  // can starve the publisher of ACKs while the last clients connect.
  @async.with_task_group(group => {
    let connecting = @async.Semaphore(8)
    let mut ready = 0
    for i in 0..<num_subs {
      group.spawn_bg(no_wait=true, () => {
        let sc = {
          connecting.acquire()
          defer connecting.release()
          let peer = connect_subscriber(
            server_ep,
            cert_der,
            setup_retries,
            initial_restarts,
            quic_cc~,
          )
          let mut accepted = false
          defer (if !accepted { peer.close() })
          let params : Array[@wire.MessageParam] = []
          if deadline_ms > 0 {
            params.push({
              ptype: @wire.param_object_delivery_timeout,
              value: @wire.VarInt(deadline_ms.to_uint64()),
            })
          }
          guard peer.subscribe_track_with_params(track, params) is Some(_) else {
            fail("subscriber \{i} setup failed")
          }
          for _ in 0..<600 {
            if peer.sub_ok_count() > 0 {
              break
            }
            guard peer.is_established() else {
              fail("subscriber \{i} closed before confirmation")
            }
            if peer.last_req_error() is Some(code) {
              fail("subscriber \{i} rejected with code \{code}")
            }
            peer.pump_once(wait_ms=8)
          }
          guard peer.sub_ok_count() > 0 else {
            fail("subscriber \{i} not acknowledged")
          }
          accepted = true
          peer
        }
        defer sc.close()
        ready += 1
        let mut received = 0
        let peer_samples : Array[Double] = []
        defer {
          let p99 = percentile_ms(peer_samples, 99)
          if p99 > feedback.worst_peer_p99_ms {
            feedback.worst_peer_p99_ms = p99
          }
        }
        let seen = Array::make(num_frames, false)
        while received < num_frames && !@async.is_being_cancelled() {
          // A closed QUIC endpoint returns immediately from pump_once.
          // Do not spin and prevent the rest of the task group from running.
          if !sc.is_established() {
            closed_early += 1
            break
          }
          sc.pump_once(wait_ms=8)
          for (gid, oid, data) in sc.take_received_objects() {
            guard send_ts.get(gid) is Some(ts) else { continue }
            let index = gid.to_int() - 1
            if oid != 0UL || seen[index] {
              continue
            }
            if rx_krs[i] is Some(rkr) &&
              (Some(rkr.decrypt_frame(data[:], "pub", "video", gid, oid, true)) catch {
                _ => None
              })
              is None {
              auth_errs += 1
              continue
            }
            if received == 0 {
              first_frame_ms.push(
                @bench.monotonic_clock_end(t_send_start) / 1000.0,
              )
            }
            seen[index] = true
            received += 1
            total_rx += 1
            let latency = @bench.monotonic_clock_end(ts) / 1000.0
            e2e_samples.push(latency)
            peer_samples.push(latency)
            // Include time spent waiting to open the stream and any
            // accumulated delay relative to the nominal 50 fps source.
            scheduled_samples.push(
              @bench.monotonic_clock_end(t_send_start) / 1000.0 -
              index.to_double() * 20.0,
            )
          }
        }
      })
    }
    while ready < num_subs {
      guard pub_cli.is_established() else {
        fail("publisher disconnected during setup")
      }
      pub_cli.pump_once(wait_ms=5)
      if @bench.monotonic_clock_end(sub_t0) > 45_000_000.0 {
        fail("subscription barrier timed out at \{ready} of \{num_subs}")
      }
    }
    t_send_start = @bench.monotonic_clock_start()
    for f in 1..<=num_frames {
      let mut credit = mode.credit(pub_cli, payload_size)
      if !mode.ready(credit) {
        let blocked = @bench.monotonic_clock_start()
        while pub_cli.is_established() && !mode.ready(credit) {
          pub_cli.pump_once(wait_ms=2)
          credit = mode.credit(pub_cli, payload_size)
          if @bench.monotonic_clock_end(blocked) > 15_000_000.0 {
            fail("publisher stalled before frame \{f}")
          }
        }
        blocked_ms += @bench.monotonic_clock_end(blocked) / 1000.0
      }
      guard pub_cli.is_established() else {
        fail("publisher disconnected before frame \{f}")
      }
      feedback.record(pub_cli, mode, credit)
      let g = f.to_uint64()
      let props = mk_kf_props(g * 1_800UL)
      let wire_payload = match tx_enc {
        Some(enc) => enc.encrypt_frame(raw_payload[:], g, 0UL, true)
        None => raw_payload
      }
      // Measure source backlog independently. The two receive percentiles
      // can come from different objects, so subtracting them is misleading.
      feedback.publish_lag_ms.push(
        @bench.monotonic_clock_end(t_send_start) / 1000.0 -
        (f - 1).to_double() * 20.0,
      )
      send_ts[g] = @bench.monotonic_clock_start()
      pub_cli.send_subgroup_object(0UL, g, 0UL, props[:], wire_payload[:])
      let target_us = f.to_double() * 20_000.0
      pub_cli.pump_once(wait_ms=2)
      while pub_cli.is_established() &&
            @bench.monotonic_clock_end(t_send_start) < target_us {
        pub_cli.pump_once(wait_ms=2)
      }
    }
    publish_ms = @bench.monotonic_clock_end(t_send_start) / 1000.0
    // A wall-clock receive window is independent of the subscriber count.
    let tail = @bench.monotonic_clock_start()
    while total_rx < expected_rx &&
          @bench.monotonic_clock_end(tail) < 8_000_000.0 {
      if pub_cli.is_established() {
        pub_cli.pump_once(wait_ms=5)
      } else {
        @async.sleep(5)
      }
    }
  })
  let total_elapsed_ms = @bench.monotonic_clock_end(sub_t0) / 1000.0
  // Exclude subscription setup while retaining publisher backpressure
  // and the receive tail in the aggregate media goodput denominator.
  let media_elapsed_ms = @bench.monotonic_clock_end(t_send_start) / 1000.0
  let delivery_pct = if expected_rx > 0 {
    total_rx.to_double() * 100.0 / expected_rx.to_double()
  } else {
    0.0
  }
  let offered_mbps = if publish_ms > 0.0 {
    payload_size.to_double() *
    num_frames.to_double() *
    8.0 /
    (publish_ms * 1000.0)
  } else {
    0.0
  }
  let ff_p50 = percentile_ms(first_frame_ms, 50)
  let ff_p95 = percentile_ms(first_frame_ms, 95)
  let e2e_p50 = percentile_ms(e2e_samples, 50)
  let e2e_p95 = percentile_ms(e2e_samples, 95)
  let e2e_p99 = percentile_ms(e2e_samples, 99)
  let scheduled_p99 = percentile_ms(scheduled_samples, 99)
  let (scheduled_max, scheduled_slow) = scheduled_tail(scheduled_samples)
  let transport = feedback.summary(pub_cli)

  let sf_str = if sframe_on { "true" } else { "false" }
  "{\"subs\":\{num_subs},\"bitrate_mbps\":\{bitrate_mbps},\"sframe\":\{sf_str},\"frames\":\{num_frames},\"received\":\{total_rx},\"expected\":\{expected_rx},\"delivery_pct\":\{delivery_pct},\"first_frame_p50_ms\":\{ff_p50},\"first_frame_p95_ms\":\{ff_p95},\"e2e_p50_ms\":\{e2e_p50},\"e2e_p95_ms\":\{e2e_p95},\"e2e_p99_ms\":\{e2e_p99},\"auth_errors\":\{auth_errs},\"setup_retries\":\{setup_retries.val},\"initial_restarts\":\{initial_restarts.val},\"closed_early\":\{closed_early},\"publish_ms\":\{publish_ms},\"blocked_ms\":\{blocked_ms},\"offered_mbps\":\{offered_mbps},\"delivery_timeout_ms\":\{deadline_ms},\"quic_cc\":\"\{actual_cc}\",\"window_mode\":\"\{window}\",\"scheduled_p99_ms\":\{scheduled_p99},\"scheduled_max_ms\":\{scheduled_max},\"scheduled_over_1s\":\{scheduled_slow},\"media_elapsed_ms\":\{media_elapsed_ms},\"transport\":\{transport.stringify()},\"elapsed_ms\":\{total_elapsed_ms}}\n"
}

///|
async fn run_benchmark(args : Array[String]) -> Unit {
  if args.length() < 4 {
    println(
      "Usage: lunacast_bench <e2e-4w|rss-clients|netem-cell|netem-fanout|netem-shard> <server_addr> <cert_seed_hex> [args...]",
    )
    return
  }
  let mode = args[1]
  let server_ep = args[2]
  guard @server.decode_hex_bytes(args[3][:]) is Some(seed) &&
    seed.length() == 32 else {
    fail("expected 64-char hex cert seed")
  }
  let base_cfg = @server.LunaCastConfig::default()
  let cert = @server.derive_public_cert(base_cfg.with_overrides(cert_seed=seed))
  if mode == "e2e-4w" {
    @stdio.stdout.write(
      run_e2e_4w(
        server_ep,
        cert.cert_der(),
        ack_path=@env.get_env_var("LUNACAST_4W_ACK"),
      ),
    )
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
    ignore(run_rss_clients(server_ep, cert.cert_der(), cnt, hold))
  } else if mode == "netem-fanout" {
    run_fanout(args)
  } else if mode == "netem-shard" {
    let shard = NetemShard::parse(args[4:])
    shard.run(server_ep, cert.cert_der())
  } else if mode == "netem-cell" {
    let subs = if args.length() >= 5 { parse_int_arg(args[4][:], 1) } else { 1 }
    let mbps = if args.length() >= 6 { parse_int_arg(args[5][:], 2) } else { 2 }
    let sf = args.length() >= 7 && (args[6] == "1" || args[6] == "true")
    let frames = if args.length() >= 8 {
      parse_int_arg(args[7][:], 12)
    } else {
      12
    }
    @stdio.stdout.write(
      run_netem_cell(server_ep, cert.cert_der(), subs, mbps, sf, frames),
    )
  } else {
    fail("unknown mode: \{mode}")
  }
}

///|
async fn main {
  run_benchmark(@env.args())
}
