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
  "  --framing len32|annexb|line|raw Framing mode (publish: len32|annexb|line; sub: len32|raw|line)\n" +
  "  --media-kind video|audio|data   Media kind for LOC-05 properties & SFrame AAD\n" +
  "  --sframe-room <room>            Enable RFC 9605 SFrame E2EE for room\n" +
  "  --sframe-passphrase-env <VAR>   Read SFrame passphrase from environment variable\n" +
  "  --sframe-publisher <uid>        SFrame publisher UID AAD (default: cli)\n" +
  "  --sframe-epoch <N>              Initial SFrame epoch (default: 0)\n" +
  "  --input <-|path>                Input path for publish (default: - stdin)\n" +
  "  --output <-|path>               Output path for subscribe/fetch (default: - stdout)\n" +
  "  --max-objects <N>               Stop subscribe after N objects (0 = until EOF/timeout)\n" +
  "  --timeout-ms <N>                Receive idle timeout in ms (default: 5000)\n" +
  "  --hold-ms <N>                   Hold publisher session open after EOF (default: 400)\n" +
  "  --start-group <N>               FETCH start group (default: 0)\n" +
  "  --end-group <N>                 FETCH end group inclusive (default: 0)\n" +
  "  --from-ms <pts>                 Resolve FETCH start group via MSF mediatimeline seek\n" +
  "  --timeline-track <name>         Timeline track name for --from-ms (default: mediatimeline)\n" +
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
  mut hold_ms : Int32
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
    acc = acc * 10UL + (c - 48).to_uint64()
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
    hold_ms: 400,
    start_group: 0UL,
    end_group: 0UL,
    has_end_group: false,
    from_ms: None,
    timeline_track: "mediatimeline",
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
          Some(v) => opts.max_objects = v.to_int()
          None => return Err("invalid --max-objects: \{val}")
        }
      "timeout-ms" =>
        match parse_u64_flag(val[:]) {
          Some(v) => opts.timeout_ms = v.to_int()
          None => return Err("invalid --timeout-ms: \{val}")
        }
      "hold-ms" =>
        match parse_u64_flag(val[:]) {
          Some(v) => opts.hold_ms = v.to_int()
          None => return Err("invalid --hold-ms: \{val}")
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
          Some(v) => opts.from_ms = Some(v.reinterpret_as_int64())
          None => return Err("invalid --from-ms: \{val}")
        }
      "timeline-track" => opts.timeline_track = val
      _ => return Err("unknown option --\{key}")
    }
    i += 1
  }
  if opts.addr.is_empty() {
    return Err("--addr <ip:port> is required")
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
    implementation=b"lunacast-cli/0.2.0",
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
async fn run_probe(opts : CliOpts) -> Unit {
  let cfg = build_client_config(opts)
  let cli = @client.MoqtClient::connect(cfg)
  defer cli.close()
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
async fn run_publish(opts : CliOpts) -> Unit {
  let track = require_track(opts)
  let sframe_opt = build_sframe_adapter(opts)
  let cfg = build_client_config(opts)
  let cli = @client.MoqtClient::connect(cfg)
  defer cli.close()
  if !cli.wait_established(max_steps=200) {
    raise Failure::Failure("MOQT handshake failed")
  }
  guard cli.publish_track_with_props(track, 0UL, []) is Some(pub_sid) else {
    raise Failure::Failure("failed sending PUBLISH request")
  }
  for _i = 0; _i < 100 && cli.pub_ok_count() == 0; _i = _i + 1 {
    cli.pump_once(wait_ms=10)
    if cli.last_req_error() is Some(code) {
      raise Failure::Failure("PUBLISH rejected with MOQT error code \{code}")
    }
  }
  if cli.pub_ok_count() == 0 {
    raise Failure::Failure("PUBLISH timed out awaiting REQUEST_OK")
  }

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
  if opts.input_path == "-" {
    while true {
      let n = @stdio.stdin.read(scratch, offset=0, max_len=16_384)
      if n <= 0 {
        break
      }
      let view = scratch.unsafe_reinterpret_as_bytes()[0:n]
      for frame in splitter.feed(view) {
        send_one(frame.0, frame.1)
      }
    }
  } else {
    let in_file = @fs.open(opts.input_path, mode=ReadOnly)
    defer in_file.close()
    while true {
      let n = in_file.read(scratch, offset=0, max_len=16_384)
      if n <= 0 {
        break
      }
      let view = scratch.unsafe_reinterpret_as_bytes()[0:n]
      for frame in splitter.feed(view) {
        send_one(frame.0, frame.1)
      }
    }
  }
  for frame in splitter.flush() {
    send_one(frame.0, frame.1)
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
  defer cli.close()
  if !cli.wait_established(max_steps=200) {
    raise Failure::Failure("MOQT handshake failed")
  }
  let rdv_ms = if opts.timeout_ms > 0 {
    opts.timeout_ms.to_uint64()
  } else {
    5000UL
  }
  if !cli.subscribe_track(track, rendezvous_timeout_ms=rdv_ms) {
    raise Failure::Failure("failed sending SUBSCRIBE request")
  }
  let sub_steps = opts.timeout_ms / 10 + 20
  for _i = 0; _i < sub_steps && cli.sub_ok_count() == 0; _i = _i + 1 {
    cli.pump_once(wait_ms=10)
    if cli.last_req_error() is Some(code) {
      raise Failure::Failure("SUBSCRIBE rejected with MOQT error code \{code}")
    }
  }
  if cli.sub_ok_count() == 0 {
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
  let mut rx_count = 0
  let mut idle_ms = 0
  while !cli.is_closed() {
    cli.pump_once(wait_ms=10)
    let objs = cli.take_received_objects()
    if objs.is_empty() {
      idle_ms += 10
      if cli.publish_done_count() > 0 ||
        (opts.timeout_ms > 0 && idle_ms >= opts.timeout_ms) {
        break
      }
      continue
    }
    idle_ms = 0
    // A finite file capture can span several independent QUIC streams.
    // Give an earlier, fragmented object one short receive window to join
    // this sort batch. Keep stdout and open-ended streaming immediate.
    if out_file is Some(_) && opts.max_objects > 0 {
      let until = @async.now() + 10L
      for _ in 0..<8 {
        if rx_count + objs.length() >= opts.max_objects ||
          objs.length() >= 32 ||
          cli.is_closed() ||
          @async.now() >= until {
          break
        }
        cli.pump_once(wait_ms=1)
        for obj in cli.take_received_objects() {
          objs.push(obj)
        }
      }
    }
    for i = 1; i < objs.length(); i = i + 1 {
      let cur = objs[i]
      let mut j = i - 1
      while j >= 0 &&
            (
              objs[j].group_id > cur.group_id ||
              (
                objs[j].group_id == cur.group_id &&
                objs[j].object_id > cur.object_id
              )
            ) {
        objs[j + 1] = objs[j]
        j -= 1
      }
      objs[j + 1] = cur
    }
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
    if opts.max_objects > 0 && rx_count >= opts.max_objects {
      break
    }
  }
}

///|
async fn run_fetch(opts : CliOpts) -> Unit {
  let track = require_track(opts)
  let sframe_opt = build_sframe_adapter(opts)
  let cfg = build_client_config(opts)
  let cli = @client.MoqtClient::connect(cfg)
  defer cli.close()
  if !cli.wait_established(max_steps=200) {
    raise Failure::Failure("MOQT handshake failed")
  }
  let mut eff_start_group = opts.start_group
  if opts.from_ms is Some(target_pts_ms) {
    let tl_track : @wire.FullTrackName = {
      track_ns: track.track_ns,
      name: @utf8.encode(opts.timeline_track[:]),
    }
    let tl_params : Array[@wire.MessageParam] = [
      {
        ptype: @wire.param_location_filter,
        value: @wire.LocFilter({
          filter_type: @wire.loc_filter_absolute_range,
          start_group: 0UL,
          start_object: 0UL,
          end_group_delta: 4UL,
          end_object: 0UL,
        }),
      },
    ]
    let before_fin = cli.fetch_finished_count()
    if cli.send_fetch(tl_track, tl_params) is Some(_) {
      let mut tl_payload : Bytes? = None
      let mut tl_comp = @msf.msf_compression_none
      for _t = 0
          _t < 100 && cli.fetch_finished_count() == before_fin
          _t = _t + 1 {
        cli.pump_once(wait_ms=10)
        for o in cli.take_received_objects() {
          tl_payload = Some(o.payload)
          tl_comp = @msf.compression_from_properties(o.properties[:]) catch {
            _ => @msf.msf_compression_none
          }
        }
      }
      for o in cli.take_received_objects() {
        tl_payload = Some(o.payload)
        tl_comp = @msf.compression_from_properties(o.properties[:]) catch {
          _ => @msf.msf_compression_none
        }
      }
      if tl_payload is Some(raw_tl) {
        if (Some(
            @msf.decode_media_timeline_bytes(raw_tl[:], compression=tl_comp),
          ) catch {
            _ => None
          })
          is Some(mt) {
          if mt.seek_by_media_time_ms(target_pts_ms) is Some(entry) {
            eff_start_group = entry.group_id
          }
        }
      }
    }
  }
  let end_delta = if opts.has_end_group && opts.end_group >= eff_start_group {
    opts.end_group - eff_start_group + 1UL
  } else if !opts.has_end_group && opts.from_ms is Some(_) {
    // Open-ended seek when --end-group was omitted alongside --from-ms.
    0UL
  } else if opts.end_group >= eff_start_group {
    opts.end_group - eff_start_group + 1UL
  } else {
    1UL
  }
  let flt_type = if end_delta == 0UL {
    @wire.loc_filter_absolute_start
  } else {
    @wire.loc_filter_absolute_range
  }
  let params : Array[@wire.MessageParam] = [
    {
      ptype: @wire.param_location_filter,
      value: @wire.LocFilter({
        filter_type: flt_type,
        start_group: eff_start_group,
        start_object: 0UL,
        end_group_delta: end_delta,
        end_object: 0UL,
      }),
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
  @signal.set_global_cancellation_signals([SIGINT, SIGTERM])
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
          println("[lunacast-cli] error: \{e}")
          @env.exit(1)
        }
      }
    }
  }
}
