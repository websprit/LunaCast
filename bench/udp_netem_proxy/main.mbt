///|
/// Cross-Platform Rootless Deterministic UDP Network Impairment Proxy (`bench/udp_netem_proxy`):
/// Simulates packet loss, symmetric RTT delay, jitter, and packet reordering over real UDP
/// sockets on macOS and unprivileged Linux containers (zero `CAP_NET_ADMIN` required).
/// A seed fixes the random sequence. Periodic faults also depend on arrival times.

///|
priv struct NetemCfg {
  listen : String
  upstream : String
  loss_pct : Int32
  rtt_ms : Int32
  jitter_ms : Int32
  reorder_pct : Int32
  seed : UInt64
  window : Window?
  self_test : Bool
}

///|
fn splitmix64(state : Ref[UInt64]) -> UInt64 {
  state.val = state.val + 0x9E37_79B9_7F4A_7C15UL
  let mut z = state.val
  z = (z ^ (z >> 30)) * 0xBF58_476D_1CE4_E5B9UL
  z = (z ^ (z >> 27)) * 0x94D0_49BB_1331_11EBUL
  z ^ (z >> 31)
}

///|
fn parse_int_or(s : StringView, fallback : Int32) -> Int32 {
  if s.length() == 0 {
    return fallback
  }
  let mut acc = 0L
  for ch in s {
    let c = ch.to_int()
    if c < 48 || c > 57 {
      return fallback
    }
    acc = acc * 10L + (c - 48).to_int64()
    if acc > 2_000_000_000L {
      return fallback
    }
  }
  acc.to_int()
}

///|
fn parse_u64_or(s : StringView, fallback : UInt64) -> UInt64 {
  if s.length() == 0 {
    return fallback
  }
  let mut acc = 0UL
  for ch in s {
    let c = ch.to_int()
    if c < 48 || c > 57 {
      return fallback
    }
    acc = acc * 10UL + (c - 48).to_uint64()
  }
  acc
}

///|
fn clamp_i32(v : Int32, lo : Int32, hi : Int32) -> Int32 {
  if v < lo {
    lo
  } else if v > hi {
    hi
  } else {
    v
  }
}

///|
fn parse_args(args : ArrayView[String]) -> NetemCfg raise BadWindow {
  let mut listen = "127.0.0.1:0"
  let mut upstream = ""
  let mut loss_pct = 0
  let mut rtt_ms = 0
  let mut jitter_ms = 0
  let mut reorder_pct = 0
  let mut seed = 0x1234_5678_9ABC_DEF0UL
  let mut self_test = false
  let mut cycle = 0
  let mut burst = 0
  let mut dip = 0
  let mut rate = 0
  let mut capacity = 0
  let mut i = 1
  while i < args.length() {
    let a = args[i]
    if a == "--self-test" {
      self_test = true
    } else if a.has_prefix("--listen=") {
      listen = a[9:].to_owned()
    } else if a.has_prefix("--upstream=") {
      upstream = a[11:].to_owned()
    } else if a.has_prefix("--loss-pct=") {
      loss_pct = clamp_i32(parse_int_or(a[11:], 0), 0, 50)
    } else if a.has_prefix("--rtt-ms=") {
      rtt_ms = clamp_i32(parse_int_or(a[9:], 0), 0, 2000)
    } else if a.has_prefix("--jitter-ms=") {
      jitter_ms = clamp_i32(parse_int_or(a[12:], 0), 0, 500)
    } else if a.has_prefix("--reorder-pct=") {
      reorder_pct = clamp_i32(parse_int_or(a[14:], 0), 0, 50)
    } else if a.has_prefix("--seed=") {
      seed = parse_u64_or(a[7:], seed)
    } else if a.has_prefix("--cycle-ms=") {
      cycle = positive(a[11:])
    } else if a.has_prefix("--burst-ms=") {
      burst = positive(a[11:])
    } else if a.has_prefix("--dip-ms=") {
      dip = positive(a[9:])
    } else if a.has_prefix("--dip-kbps=") {
      rate = positive(a[11:])
    } else if a.has_prefix("--queue-bytes=") {
      capacity = positive(a[14:])
    }
    i += 1
  }
  {
    listen,
    upstream,
    loss_pct,
    rtt_ms,
    jitter_ms,
    reorder_pct,
    seed,
    window: make_window(cycle, burst, dip, rate, capacity),
    self_test,
  }
}

///|
/// Decide impairment for one packet: `None` means drop, `Some(delay_ms)` means forward after delay.
fn decide_impairment(cfg : NetemCfg, rng : Ref[UInt64]) -> Int32? {
  if cfg.loss_pct > 0 {
    let roll = (splitmix64(rng) % 100UL).to_int()
    if roll < cfg.loss_pct {
      return None
    }
  }
  let mut delay = cfg.rtt_ms / 2
  if cfg.jitter_ms > 0 {
    let span = cfg.jitter_ms * 2 + 1
    let delta = (splitmix64(rng) % span.to_uint64()).to_int() - cfg.jitter_ms
    delay += delta
    if delay < 0 {
      delay = 0
    }
  }
  if cfg.reorder_pct > 0 {
    let r = (splitmix64(rng) % 100UL).to_int()
    if r < cfg.reorder_pct {
      delay += 12 + (splitmix64(rng) % 14UL).to_int()
    }
  }
  Some(delay)
}

///|
async fn run_proxy(
  cfg : NetemCfg,
  on_ready~ : (@socket.Addr) -> Unit = _ => (),
) -> Unit {
  if cfg.upstream.is_empty() {
    fail(
      "Usage: udp_netem_proxy --listen=127.0.0.1:0 --upstream=127.0.0.1:4433 [--loss-pct=0..50] [--rtt-ms=0..2000] [--jitter-ms=0..500] [--reorder-pct=0..50] [--seed=N] [--cycle-ms=N (--burst-ms=N | --dip-ms=N --dip-kbps=K [--queue-bytes=B])]",
    )
  }
  let listen_addr = @socket.Addr::parse(cfg.listen[:])
  let upstream_addr = @socket.Addr::parse(cfg.upstream[:])
  let srv = @socket.UdpServer(listen_addr)
  defer srv.close()
  let pool = LanePool::new(cfg, upstream_addr)

  @stdio.stdout.write(
    "NETEM_PROXY_READY listen=\{srv.addr} upstream=\{upstream_addr} loss_pct=\{cfg.loss_pct} rtt_ms=\{cfg.rtt_ms} jitter_ms=\{cfg.jitter_ms} reorder_pct=\{cfg.reorder_pct} seed=\{cfg.seed}\{window_label(cfg.window)}\n",
  )
  on_ready(srv.addr)

  @async.with_task_group(group => {
    // Dedicated serialized sender for `srv.sendto` (never race concurrent writers on one UDP fd).
    group.spawn_bg(no_wait=true, () => {
      while !@async.is_being_cancelled() {
        let reply = pool.replies.get()
        if reply.link is Some(link) {
          link.release(reply.bytes.length())
        }
        if reply.live.val {
          srv.sendto(reply.bytes, reply.dst) catch {
            _ => ()
          }
        }
      }
    })

    let rx_buf = FixedArray::make(65536, b'\x00')
    while !@async.is_being_cancelled() {
      let (n, peer_addr) = srv.recvfrom(rx_buf) catch { _ => break }
      if n <= 0 {
        continue
      }
      let lane = pool.get_lane(group, peer_addr)
      if pool.offer(lane.uplink, n) is Some(due) {
        lane.incoming.put((Bytes::from_array(rx_buf[:n]), due))
      }
    }
  })
}

///|
fn run_self_test() -> Unit {
  let cfg : NetemCfg = {
    listen: "127.0.0.1:0",
    upstream: "127.0.0.1:9",
    loss_pct: 10,
    rtt_ms: 40,
    jitter_ms: 5,
    reorder_pct: 5,
    seed: 42UL,
    window: None,
    self_test: true,
  }
  let rng = Ref(cfg.seed)
  let mut dropped = 0
  let mut delayed = 0
  for _i = 0; _i < 1000; _i = _i + 1 {
    match decide_impairment(cfg, rng) {
      None => dropped += 1
      Some(d) => if d >= 15 { delayed += 1 }
    }
  }
  if dropped < 50 || dropped > 160 || delayed < 800 {
    abort(
      "netem self-test out of expected distribution: dropped=\{dropped} delayed=\{delayed}",
    )
  }
  println("NETEM_PROXY_SELFTEST_OK dropped=\{dropped}/1000 delayed=\{delayed}")
}

///|
async fn main {
  let cfg = parse_args(@env.args()[:]) catch { BadWindow(msg) => abort(msg) }
  if cfg.self_test {
    run_self_test()
    return
  }
  run_proxy(cfg)
}
