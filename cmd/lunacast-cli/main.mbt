///|
/// `lunacast-cli` — Production Native MOQT `draft-23` Media & Data Pipeline CLI
/// (`publish`, `subscribe`, `fetch`, `probe`) with FFmpeg Annex-B, Len32, Line, and
/// RFC 9605 SFrame E2EE pipe support.

///|
fn cli_help() -> String {
  "Usage: lunacast-cli <publish|subscribe|fetch|probe|agent-stdio> [OPTIONS]\n\n" +
  "Subcommands:\n" +
  "  publish     Publish framed stdin/file stream to a MOQT track (FFmpeg/AI pipe ready)\n" +
  "  subscribe   Subscribe to a MOQT track and write framed frames to stdout/file\n" +
  "  fetch       Fetch cached groups/catalog from a MOQT relay\n" +
  "  probe       Measure QUIC handshake & MOQT SETUP latency + server implementation\n" +
  "  agent-stdio Multiplexed binary Length-Prefixed AI Agent & SDK sidecar loop\n\n" +
  "Common options:\n" +
  "  --addr <ip:port>                Relay UDP endpoint (required)\n" +
  "  --sni <hostname>                TLS SNI hostname (default: localhost)\n" +
  "  --ca-cert <path>                Trusted CA/leaf PEM or DER certificate file\n" +
  "  --quic-cc=newreno|bbr           QUIC congestion control (default: newreno)\n" +
  "  --insecure-dev-cert             Skip cert verify ONLY on loopback endpoints\n" +
  "  --ns <seg1/seg2/...>            MOQT Track Namespace\n" +
  "  --track <name>                  MOQT Track Name\n" +
  "  --token <jwt>                   MOQT Authorization JWT (prefer --token-env/--token-file)\n" +
  "  --token-env <VAR>               Read MOQT JWT from environment variable\n" +
  "  --token-file <path>             Read MOQT JWT from file\n" +
  "  --framing len32|annexb|line|raw Framing mode (raw publishes one object per input chunk)\n" +
  "  --media-kind video|audio|data   Media kind for LOC-05 properties & SFrame AAD\n" +
  "  --sframe-room <room>            Enable RFC 9605 SFrame E2EE for room\n" +
  "  --sframe-passphrase-env <VAR>   Read SFrame passphrase from environment variable\n" +
  "  --sframe-publisher <uid>        SFrame publisher UID AAD (default: cli)\n" +
  "  --sframe-epoch <N>              Initial SFrame epoch (default: 0)\n" +
  "  --input <-|path>                Input path for publish (default: - stdin)\n" +
  "  --output <-|path>               Output path for subscribe/fetch (default: - stdout)\n" +
  "  --max-objects <N>               Stop subscribe after N objects (0 = until EOF/timeout)\n" +
  "                                  A file requires N objects (reorder up to 32 / 8 MiB)\n" +
  "  --timeout-ms <N>                Idle timeout in ms (default: 5000, 0 disables live idle timeout)\n" +
  "  --rendezvous-ms <N>             Publisher wait (default follows timeout, 0 disables, max 30000)\n" +
  "  --data-replay-ms <N>            Data replay lifetime (default 5000, max 60000, 0 disables cache)\n" +
  "  --publish-wait-ms <N>           Retry a busy track for up to N ms (default 0, max 120000)\n" +
  "  --hold-ms <N>                   Hold publisher session open after EOF (default: 400)\n" +
  "  --start-group <N>               FETCH start group (default: 0)\n" +
  "  --end-group <N>                 FETCH inclusive end group (default: start group, open with --from-ms)\n" +
  "  --from-ms <pts>                 Resolve FETCH start group via MSF mediatimeline seek\n" +
  "  --timeline-track <name>         Override the catalog's timeline for --from-ms\n" +
  "  --json                          JSON output for probe\n"
}

///|
priv struct CliOpts {
  mut addr : String
  mut sni : String
  mut ca_cert : String
  mut quic_cc : @client.QuicCongestion
  mut insecure_dev_cert : Bool
  mut ns : String
  mut track : String
  mut token : String
  mut token_env : String
  mut token_file : String
  mut framing : @client.FramingMode
  mut media_kind : @client.MediaKind
  mut sframe_room : String
  mut sframe_pass_env : String
  mut sframe_publisher : String
  mut sframe_epoch : UInt32
  mut input_path : String
  mut output_path : String
  mut max_objects : Int32
  mut timeout_ms : Int32
  mut rendezvous_ms : UInt64?
  mut hold_ms : Int32
  mut data_replay_ms : UInt64
  mut publish_wait_ms : Int32
  mut start_group : UInt64
  mut end_group : UInt64
  mut has_end_group : Bool
  mut from_ms : Int64?
  mut timeline_track : String
  mut json_out : Bool
}

///|
fn parse_u64_flag(s : StringView) -> UInt64? {
  if s.length() == 0 {
    return None
  }
  let mut acc = 0UL
  for ch in s {
    let c = ch.to_int()
    if c < 48 || c > 57 {
      return None
    }
    let digit = (c - 48).to_uint64()
    if acc > (0xFFFF_FFFF_FFFF_FFFFUL - digit) / 10UL {
      return None
    }
    acc = acc * 10UL + digit
  }
  Some(acc)
}

///|
fn parse_framing(s : String) -> @client.FramingMode? {
  match s.to_lower() {
    "len32" => Some(@client.Len32)
    "annexb" => Some(@client.AnnexB)
    "line" => Some(@client.Line)
    "raw" => Some(@client.Raw)
    _ => None
  }
}

///|
fn parse_media_kind(s : String) -> @client.MediaKind? {
  match s.to_lower() {
    "video" => Some(@client.Video)
    "audio" => Some(@client.Audio)
    "data" => Some(@client.Data)
    _ => None
  }
}

///|
fn parse_cli_opts(args : ArrayView[String]) -> Result[CliOpts, String] {
  let opts : CliOpts = {
    addr: "",
    sni: "",
    ca_cert: "",
    quic_cc: NewReno,
    insecure_dev_cert: false,
    ns: "",
    track: "",
    token: "",
    token_env: "",
    token_file: "",
    framing: @client.Len32,
    media_kind: @client.Data,
    sframe_room: "",
    sframe_pass_env: "",
    sframe_publisher: "cli",
    sframe_epoch: 0U,
    input_path: "-",
    output_path: "-",
    max_objects: 0,
    timeout_ms: 5_000,
    rendezvous_ms: None,
    hold_ms: 400,
    data_replay_ms: 5000UL,
    publish_wait_ms: 0,
    start_group: 0UL,
    end_group: 0UL,
    has_end_group: false,
    from_ms: None,
    timeline_track: "",
    json_out: false,
  }
  let mut i = 0
  while i < args.length() {
    let a = args[i]
    if a == "--insecure-dev-cert" {
      opts.insecure_dev_cert = true
      i += 1
      continue
    }
    if a == "--json" {
      opts.json_out = true
      i += 1
      continue
    }
    let (key, val) = if a.has_prefix("--") {
      let mut eq_idx = -1
      for j = 2; j < a.length(); j = j + 1 {
        if a.code_unit_at(j).to_int() == 61 {
          eq_idx = j
          break
        }
      }
      if eq_idx > 2 {
        (a[2:eq_idx].to_owned(), a[eq_idx + 1:].to_owned())
      } else {
        if i + 1 >= args.length() {
          return Err("missing value for \{a}")
        }
        i += 1
        (a[2:].to_owned(), args[i])
      }
    } else {
      return Err("unexpected argument: \{a}")
    }
    match key {
      "addr" => opts.addr = val
      "sni" => opts.sni = val
      "quic-cc" =>
        opts.quic_cc = @client.QuicCongestion::parse(val) catch {
          _ => return Err("--quic-cc must be newreno or bbr")
        }
      "ca-cert" => opts.ca_cert = val
      "ns" => opts.ns = val
      "track" => opts.track = val
      "token" => opts.token = val
      "token-env" => opts.token_env = val
      "token-file" => opts.token_file = val
      "framing" =>
        match parse_framing(val) {
          Some(f) => opts.framing = f
          None => return Err("invalid --framing: \{val}")
        }
      "media-kind" =>
        match parse_media_kind(val) {
          Some(k) => opts.media_kind = k
          None => return Err("invalid --media-kind: \{val}")
        }
      "sframe-room" => opts.sframe_room = val
      "sframe-passphrase-env" => opts.sframe_pass_env = val
      "sframe-publisher" => opts.sframe_publisher = val
      "sframe-epoch" =>
        match parse_u64_flag(val[:]) {
          Some(v) if v <= 0xFFFF_FFFFUL => opts.sframe_epoch = v.to_uint()
          _ => return Err("invalid --sframe-epoch: \{val}")
        }
      "input" => opts.input_path = val
      "output" => opts.output_path = val
      "max-objects" =>
        match parse_u64_flag(val[:]) {
          Some(v) if v <= 0x7FFF_FFFFUL => opts.max_objects = v.to_int()
          _ => return Err("invalid --max-objects: \{val}")
        }
      "timeout-ms" =>
        match parse_u64_flag(val[:]) {
          Some(v) if v <= 0x7FFF_FFFFUL => opts.timeout_ms = v.to_int()
          _ => return Err("invalid --timeout-ms: \{val}")
        }
      "rendezvous-ms" =>
        match parse_u64_flag(val[:]) {
          Some(ms) if ms <= 30_000UL => opts.rendezvous_ms = Some(ms)
          _ => return Err("invalid --rendezvous-ms: \{val}")
        }
      "data-replay-ms" =>
        match parse_u64_flag(val[:]) {
          Some(ms) if ms <= 60_000UL => opts.data_replay_ms = ms
          _ => return Err("invalid --data-replay-ms: \{val}")
        }
      "publish-wait-ms" =>
        match parse_u64_flag(val[:]) {
          Some(v) if v <= 120_000UL => opts.publish_wait_ms = v.to_int()
          _ => return Err("invalid --publish-wait-ms: \{val}")
        }
      "hold-ms" =>
        match parse_u64_flag(val[:]) {
          Some(v) if v <= 0x7FFF_FFFFUL => opts.hold_ms = v.to_int()
          _ => return Err("invalid --hold-ms: \{val}")
        }
      "start-group" =>
        match parse_u64_flag(val[:]) {
          Some(v) => opts.start_group = v
          None => return Err("invalid --start-group: \{val}")
        }
      "end-group" =>
        match parse_u64_flag(val[:]) {
          Some(v) => {
            opts.end_group = v
            opts.has_end_group = true
          }
          None => return Err("invalid --end-group: \{val}")
        }
      "from-ms" =>
        match parse_u64_flag(val[:]) {
          Some(v) if v <= 0x7FFF_FFFF_FFFF_FFFFUL =>
            opts.from_ms = Some(v.reinterpret_as_int64())
          _ => return Err("invalid --from-ms: \{val}")
        }
      "timeline-track" => opts.timeline_track = val
      _ => return Err("unknown option --\{key}")
    }
    i += 1
  }
  if opts.addr.is_empty() {
    return Err("--addr <ip:port> is required")
  }
  if opts.has_end_group &&
    opts.from_ms is None &&
    opts.end_group < opts.start_group {
    return Err("--end-group must be at least --start-group")
  }
  Ok(opts)
}

///|
async fn build_client_config(opts : CliOpts) -> @client.MoqtClientConfig {
  let trusted : Array[Bytes] = if !opts.ca_cert.is_empty() {
    let raw = @fs.read_file(opts.ca_cert).binary()
    @client.parse_trusted_certs(raw[:])
  } else {
    []
  }
  let jwt_str = if !opts.token_file.is_empty() {
    @fs.read_file(opts.token_file).text().trim().to_owned()
  } else if !opts.token_env.is_empty() {
    @env.get_env_var(opts.token_env).unwrap_or("")
  } else {
    opts.token
  }
  let jwt_bytes = if jwt_str.is_empty() {
    b""
  } else {
    @utf8.encode(jwt_str[:])
  }
  @client.MoqtClientConfig::new(
    opts.addr,
    server_name=opts.sni,
    trusted_cert_ders=trusted,
    quic_cc=opts.quic_cc,
    insecure_dev_cert=opts.insecure_dev_cert,
    auth_jwt=jwt_bytes,
    high_throughput=true,
    implementation=b"lunacast-cli/0.2.13",
  )
}

///|
fn build_sframe_adapter(opts : CliOpts) -> @client.SFrameMediaAdapter? raise {
  if opts.sframe_room.is_empty() && opts.sframe_pass_env.is_empty() {
    return None
  }
  if opts.sframe_room.is_empty() || opts.sframe_pass_env.is_empty() {
    raise Failure::Failure(
      "both --sframe-room and --sframe-passphrase-env must be specified together",
    )
  }
  let pass = @env.get_env_var(opts.sframe_pass_env).unwrap_or("")
  if pass.is_empty() {
    raise Failure::Failure(
      "environment variable \{opts.sframe_pass_env} is unset or empty",
    )
  }
  Some(
    @client.SFrameMediaAdapter::from_passphrase(
      opts.sframe_room,
      pass,
      opts.sframe_publisher,
      opts.media_kind.as_str(),
      epoch=opts.sframe_epoch,
    ),
  )
}

///|
fn require_track(opts : CliOpts) -> @wire.FullTrackName raise {
  guard @client.parse_track_namespace(opts.ns) is Some(ns) else {
    raise Failure::Failure("valid --ns <seg1/seg2/...> is required")
  }
  if opts.track.is_empty() {
    raise Failure::Failure("--track <name> is required")
  }
  { track_ns: ns, name: @utf8.encode(opts.track[:]), }
}

///|
fn is_object_keyframe(obj : @client.ReceivedObject) -> Bool {
  if !obj.properties.is_empty() {
    if (Some(@loc.parse_loc_properties(obj.properties[:])) catch { _ => None })
      is Some(meta) {
      if meta.has_video_marking() {
        return meta.is_independent()
      }
    }
  }
  obj.group_id > 0UL && obj.object_id == 0UL
}

///|
/// Release relay state on EOF, ordinary failures and cooperative cancellation.
/// Never mask a failed command with a teardown error or wait indefinitely.
async fn close_cli(cli : @client.MoqtClient) -> Unit noraise {
  ignore(
    @async.with_timeout_opt(300, () => cli.close_graceful()) catch {
      _ => {
        cli.close()
        None
      }
    },
  )
}

///|
async fn run_probe(opts : CliOpts) -> Unit {
  let cfg = build_client_config(opts)
  let cli = @client.MoqtClient::connect(cfg)
  defer @async.protect_from_cancel(() => close_cli(cli))
  if !cli.wait_established(max_steps=200) {
    raise Failure::Failure("MOQT handshake failed or timed out")
  }
  if opts.json_out {
    let j : Json = {
      "ok": Json::boolean(true),
      "addr": Json::string(opts.addr),
      "quic_cc": Json::string(cli.quic_cc().name()),
      "quic_handshake_ms": Json::number(cli.quic_handshake_ms()),
      "moqt_setup_ms": Json::number(cli.moqt_setup_ms()),
      "implementation": Json::string(cli.peer_implementation()),
    }
    @stdio.stdout.write("\{j.stringify()}\n")
  } else {
    @stdio.stdout.write(
      "OK addr=\{opts.addr} quic_ms=\{cli.quic_handshake_ms()} setup_ms=\{cli.moqt_setup_ms()} implementation=\{cli.peer_implementation()}\n",
    )
  }
}

///|
/// Wait only before reading the first byte. Never replay buffered media.
async fn open_publication(
  cli : @client.MoqtClient,
  track : @wire.FullTrackName,
  opts : CliOpts,
) -> UInt64 {
  let until = @async.now() + opts.publish_wait_ms.to_int64()
  let mut backoff = 200
  for ;; {
    guard cli.publish_track_with_props(
        track,
        0UL,
        opts.publication_props(),
        media_kind=opts.media_kind,
      )
      is Some(sid) else {
      raise Failure::Failure("failed sending PUBLISH request")
    }
    for _ in 0..<100 {
      cli.pump_once(wait_ms=10)
      if cli.pub_ok_count() > 0 {
        return sid
      }
      if cli.last_req_error() is Some(_) || cli.is_closed() {
        break
      }
    }
    guard cli.last_req_error() is Some(code) else {
      raise Failure::Failure("PUBLISH timed out awaiting REQUEST_OK")
    }
    if code != @wire.req_err_unavailable {
      raise Failure::Failure("PUBLISH rejected with MOQT error code \{code}")
    }
    if cli.is_closed() || @async.now() + backoff.to_int64() > until {
      raise Failure::Failure(
        "PUBLISH unavailable (MOQT error code \{code}). Another publisher may own the track. Use --publish-wait-ms to wait for release.",
      )
    }
    @async.sleep(backoff)
    if backoff < 1600 {
      backoff *= 2
    }
  }
}

///|
async fn run_publish(
  opts : CliOpts,
  stdin~ : &@io.Reader = @stdio.stdin,
) -> Unit {
  let track = require_track(opts)
  let sframe_opt = build_sframe_adapter(opts)
  let cfg = build_client_config(opts)
  let cli = @client.MoqtClient::connect(cfg)
  defer @async.protect_from_cancel(() => close_cli(cli))
  if !cli.wait_established(max_steps=200) {
    raise Failure::Failure("MOQT handshake failed")
  }
  let pub_sid = open_publication(cli, track, opts)
  let splitter = @client.FrameSplitter::new(opts.framing)
  let mut group_id = 0UL
  let mut object_id = 0UL
  let mut ts_us = 0UL

  let send_one = async fn(payload : Bytes, is_kf : Bool) -> Unit {
    if is_kf || group_id == 0UL {
      group_id += 1UL
      object_id = 0UL
    } else {
      object_id += 1UL
    }
    let eff_kf = match opts.media_kind {
      @client.Video => is_kf
      @client.Audio | @client.Data => group_id > 0UL && object_id == 0UL
    }
    let wire_payload = match sframe_opt {
      Some(sf) => sf.encrypt_frame(payload[:], group_id, object_id, eff_kf)
      None => payload
    }
    let props = @client.build_loc_properties(opts.media_kind, ts_us, eff_kf)
    ts_us += 20_000UL
    guard cli.wait_publish_slot(wire_payload.length()) else {
      raise Failure::Failure(
        "publisher closed or stalled awaiting stream credit",
      )
    }
    cli.send_subgroup_object(
      0UL,
      group_id,
      object_id,
      props[:],
      wire_payload[:],
    )
    let flush_steps = 2 + wire_payload.length() / 1000
    for _s = 0; _s < flush_steps; _s = _s + 1 {
      cli.pump_once(wait_ms=3)
      if cli.pending_uni_span() == 0UL {
        break
      }
    }
  }

  let scratch = FixedArray::make(16_384, b'\x00')
  let input = if opts.input_path == "-" {
    None
  } else {
    Some(@fs.open(opts.input_path, mode=ReadOnly))
  }
  defer (if input is Some(f) { f.close() })
  while splitter.input_error() is None {
    let n = match input {
      None => stdin.read(scratch, offset=0, max_len=16_384)
      Some(f) => f.read(scratch, offset=0, max_len=16_384)
    }
    if n <= 0 {
      break
    }
    let view = scratch.unsafe_reinterpret_as_bytes()[0:n]
    for frame in splitter.feed(view) {
      send_one(frame.0, frame.1)
    }
  }
  for frame in splitter.flush() {
    send_one(frame.0, frame.1)
  }
  if splitter.input_error() is Some(problem) {
    // Preserve complete objects already accepted by the transport. Do not
    // keep reading a corrupt pipe or advertise a clean end of publication.
    if group_id > 0UL {
      ignore(cli.wait_publish_drained(hold_ms=100, timeout_ms=2000))
    }
    ignore(
      cli.send_publish_done(pub_sid, status_code=@wire.pub_done_malformed_track),
    )
    cli.pump_once(wait_ms=10)
    raise Failure::Failure(
      "\{problem} (\{group_id} complete frames submitted before error)",
    )
  }

  let hold_ms = if opts.hold_ms > 0 { opts.hold_ms } else { 100 }
  guard cli.wait_publish_drained(hold_ms~) else {
    raise Failure::Failure("publisher closed or timed out draining media")
  }
  ignore(cli.send_publish_done(pub_sid))
  cli.pump_once(wait_ms=10)
}

///|
async fn write_output_bytes(out_file : @fs.File?, chunk : Bytes) -> Unit {
  match out_file {
    Some(f) => f.write(chunk)
    None => @stdio.stdout.write(chunk)
  }
}

///|
async fn run_subscribe(opts : CliOpts) -> Unit {
  let track = require_track(opts)
  let sframe_opt = build_sframe_adapter(opts)
  let cfg = build_client_config(opts)
  let cli = @client.MoqtClient::connect(cfg)
  defer @async.protect_from_cancel(() => close_cli(cli))
  if !cli.wait_established(max_steps=200) {
    raise Failure::Failure("MOQT handshake failed")
  }
  let wait_ms = if opts.timeout_ms > 0 { opts.timeout_ms } else { 5000 }
  let rdv_ms = opts.rendezvous_ms.unwrap_or(wait_ms.to_uint64())
  let ack_wait = Int64::max(wait_ms.to_int64(), rdv_ms.reinterpret_as_int64())
  let finite_file = opts.output_path != "-" && opts.max_objects > 0
  let sent = if finite_file {
    cli.subscribe_capture(track, rendezvous_timeout_ms=rdv_ms)
  } else {
    cli.subscribe_track(track, rendezvous_timeout_ms=rdv_ms)
  }
  if !sent {
    raise Failure::Failure("failed sending SUBSCRIBE request")
  }
  let started = @async.now()
  while cli.sub_ok_count() == 0 &&
        !cli.is_closed() &&
        !cli.capture_interrupted() &&
        @async.now() - started < ack_wait + 200L {
    cli.pump_once(wait_ms=10)
    if cli.last_req_error() is Some(code) {
      raise Failure::Failure("SUBSCRIBE rejected with MOQT error code \{code}")
    }
  }
  if cli.sub_ok_count() == 0 {
    if cli.is_closed() || cli.capture_interrupted() {
      raise Failure::Failure("SUBSCRIBE interrupted before SUBSCRIBE_OK")
    }
    raise Failure::Failure("SUBSCRIBE timed out awaiting SUBSCRIBE_OK")
  }

  let out_file : @fs.File? = if opts.output_path == "-" {
    None
  } else {
    Some(
      @fs.open(opts.output_path, mode=WriteOnly, create_mode=CreateOrTruncate),
    )
  }
  defer (if out_file is Some(f) { f.close() })
  let order = SubscriptionOrder::new(
    sequence=finite_file &&
      cli.last_track_properties().contains(cli_data_sequence),
  )
  let mut rx_count = 0
  let mut last_object_ms = @async.now()
  let mut saw_done = false
  while true {
    if !cli.is_closed() {
      cli.pump_once(wait_ms=10)
    }
    let batch = cli.take_received_objects()
    let now = @async.now()
    if !batch.is_empty() {
      last_object_ms = now
    }
    let interrupted = finite_file && cli.capture_interrupted()
    // The receive pump may return immediately on unrelated UDP packets.
    // Bound the final wait even if the caller disabled the live idle timer.
    let done = cli.publish_done_count() > 0
    if finite_file && done && !saw_done && opts.timeout_ms == 0 {
      last_object_ms = now
      saw_done = true
    }
    let timeout = if opts.timeout_ms > 0 {
      opts.timeout_ms
    } else if finite_file && done {
      wait_ms
    } else {
      0
    }
    let eof = if finite_file {
      cli.capture_drained()
    } else {
      batch.is_empty() && done
    }
    let finished = cli.is_closed() ||
      interrupted ||
      eof ||
      (timeout > 0 && now - last_object_ms >= timeout.to_int64())
    let objs = order.take(
      batch,
      remaining=if finite_file {
        Some(opts.max_objects - rx_count)
      } else {
        None
      },
      finished~,
    )
    for obj in objs {
      let plain = match sframe_opt {
        Some(sf) =>
          sf.decrypt_frame(
            obj.payload[:],
            obj.group_id,
            obj.object_id,
            is_object_keyframe(obj),
            now_ms=(@async.now() & 0x7FFF_FFFF_FFFF_FFFFL).reinterpret_as_uint64(),
          )
        None => obj.payload
      }
      let out_bytes = @client.encode_framed_output(opts.framing, plain[:])
      write_output_bytes(out_file, out_bytes)
      rx_count += 1
      if opts.max_objects > 0 && rx_count >= opts.max_objects {
        break
      }
    }
    if finished || (opts.max_objects > 0 && rx_count >= opts.max_objects) {
      let malformed = cli.last_publish_done_status() ==
        Some(@wire.pub_done_malformed_track)
      if finite_file && (rx_count < opts.max_objects || interrupted) {
        let cause = match cli.close_code() {
          Some(code) => "connection closed with code \{code}"
          None if malformed => "malformed publication"
          None if interrupted => "subscription interrupted or subgroup reset"
          None if eof => "end of publication"
          None => "idle timeout or disconnect"
        }
        raise Failure::Failure(
          "incomplete file capture: received \{rx_count} of \{opts.max_objects} objects (\{cause})",
        )
      }
      if malformed {
        raise Failure::Failure(
          "malformed publication after \{rx_count} objects",
        )
      }
      break
    }
  }
}

///|
fn fetch_groups(
  start : UInt64,
  inclusive_end : UInt64?,
) -> @wire.LocationFilter raise {
  if inclusive_end is Some(last) && last < start {
    raise Failure::Failure("--end-group precedes the resolved start group")
  }
  {
    filter_type: if inclusive_end is Some(_) {
      @wire.loc_filter_absolute_group_end
    } else {
      @wire.loc_filter_absolute_start
    },
    start_group: start,
    start_object: 0UL,
    end_group_delta: inclusive_end.unwrap_or(start) - start,
    end_object: 0UL,
  }
}

///|
async fn run_fetch(opts : CliOpts) -> Unit {
  let track = require_track(opts)
  let sframe_opt = build_sframe_adapter(opts)
  let cfg = build_client_config(opts)
  let cli = @client.MoqtClient::connect(cfg)
  defer @async.protect_from_cancel(() => close_cli(cli))
  if !cli.wait_established(max_steps=200) {
    raise Failure::Failure("MOQT handshake failed")
  }
  let eff_start_group = match opts.from_ms {
    Some(ms) => seek_media_group(cli, track, opts, ms)
    None => opts.start_group
  }
  let end_group = if opts.has_end_group {
    Some(opts.end_group)
  } else if opts.from_ms is Some(_) {
    None
  } else {
    Some(eff_start_group)
  }
  let params : Array[@wire.MessageParam] = [
    {
      ptype: @wire.param_location_filter,
      value: @wire.LocFilter(fetch_groups(eff_start_group, end_group)),
    },
  ]
  let fetch_fin_base = cli.fetch_finished_count()
  guard cli.send_fetch(track, params) is Some(_) else {
    raise Failure::Failure("failed sending FETCH request")
  }
  let out_file : @fs.File? = if opts.output_path == "-" {
    None
  } else {
    Some(
      @fs.open(opts.output_path, mode=WriteOnly, create_mode=CreateOrTruncate),
    )
  }
  defer (if out_file is Some(f) { f.close() })
  let max_steps = opts.timeout_ms / 10 + 20
  for _i = 0
      _i < max_steps && cli.fetch_finished_count() == fetch_fin_base
      _i = _i + 1 {
    cli.pump_once(wait_ms=10)
    if cli.last_req_error() is Some(code) {
      raise Failure::Failure("FETCH rejected with MOQT error code \{code}")
    }
    for obj in cli.take_received_objects() {
      let plain = match sframe_opt {
        Some(sf) =>
          sf.decrypt_frame(
            obj.payload[:],
            obj.group_id,
            obj.object_id,
            is_object_keyframe(obj),
            now_ms=(@async.now() & 0x7FFF_FFFF_FFFF_FFFFL).reinterpret_as_uint64(),
          )
        None => obj.payload
      }
      let out_bytes = @client.encode_framed_output(opts.framing, plain[:])
      write_output_bytes(out_file, out_bytes)
    }
  }
  for obj in cli.take_received_objects() {
    let plain = match sframe_opt {
      Some(sf) =>
        sf.decrypt_frame(
          obj.payload[:],
          obj.group_id,
          obj.object_id,
          is_object_keyframe(obj),
          now_ms=(@async.now() & 0x7FFF_FFFF_FFFF_FFFFL).reinterpret_as_uint64(),
        )
      None => obj.payload
    }
    let out_bytes = @client.encode_framed_output(opts.framing, plain[:])
    write_output_bytes(out_file, out_bytes)
  }
  if cli.fetch_finished_count() == fetch_fin_base {
    raise Failure::Failure("FETCH ended before the data stream finished")
  }
}

///|
async fn main {
  @signal.set_global_cancellation_signals([SIGINT, SIGTERM, SIGBREAK])
  let raw_args = @env.args()
  if raw_args.length() < 2 || raw_args[1] == "--help" || raw_args[1] == "-h" {
    println(cli_help())
    return
  }
  let subcmd = raw_args[1]
  match parse_cli_opts(raw_args[2:]) {
    Err(msg) => {
      println("[lunacast-cli] error: \{msg}")
      @env.exit(2)
    }
    Ok(opts) => {
      let res : Result[Unit, Error] = try {
        match subcmd {
          "probe" => Ok(run_probe(opts))
          "publish" => Ok(run_publish(opts))
          "subscribe" => Ok(run_subscribe(opts))
          "fetch" => Ok(run_fetch(opts))
          "agent-stdio" => Ok(run_agent_stdio(opts))
          _ => Err(Failure::Failure("unknown subcommand: \{subcmd}"))
        }
      } catch {
        e => Err(e)
      }
      match res {
        Ok(_) => ()
        Err(e) => {
          @stdio.stderr.write("[lunacast-cli] error: \{e}\n")
          @env.exit(1)
        }
      }
    }
  }
}
