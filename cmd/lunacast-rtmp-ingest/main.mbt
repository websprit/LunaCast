///|
/// `lunacast-rtmp-ingest` — Zero-Transcode RTMP / RTMPS -> MOQT `draft-23` Ingest Gateway
/// (`cmd/lunacast-rtmp-ingest`, Stage 7.3 Option 2A):
/// - Accepts standard OBS Studio / FFmpeg RTMP 1.0 & Enhanced RTMP streams (H.264, H.265, AAC-LC, Opus)
/// - Enforces RTMPS TLS on non-loopback addresses by default (fail-closed unless `--allow-insecure-rtmp`)
/// - Hardens handshake timeout (5s), per-IP concurrency cap, AMF0 depth (<=8), chunk size (<=64 KiB),
///   incomplete buffer (<=2 MiB), stream-key JWT redaction, and namespace escape blocking
/// - Publishes MSF Catalog + LOC-05 tracks (with Annex-B `SPS+PPS` & LOC `AUDIO_CONFIG 0x0F`) over
///   native QUIC `moqt-23` directly to LunaCast Relay / SFU!

///|
fn ingest_help() -> String {
  "Usage: lunacast-rtmp-ingest [OPTIONS]\n\n" +
  "Options:\n" +
  "  --rtmp-listen <ip:port>         RTMP/RTMPS TCP bind address (default: 127.0.0.1:1935)\n" +
  "  --tls-cert-file <path>          PEM certificate file to enable native RTMPS TLS\n" +
  "  --tls-key-file <path>           PEM private key file for RTMPS TLS\n" +
  "  --allow-insecure-rtmp           Allow plaintext RTMP on non-loopback address (dev only)\n" +
  "  --relay-addr <host:port>        Upstream LunaCast MOQT QUIC UDP endpoint (required)\n" +
  "  --relay-sni <hostname>          Upstream TLS SNI hostname (default: localhost)\n" +
  "  --ca-cert <path>                Trusted CA/leaf PEM or DER cert for upstream MOQT\n" +
  "  --quic-cc=newreno|bbr           QUIC congestion control (default: newreno)\n" +
  "  --insecure-dev-cert             Skip upstream cert verify ONLY on loopback relay\n" +
  "  --token-env <VAR>               Fallback MOQT JWT env var if stream key omits ?token=\n" +
  "  --token-file <path>             Fallback MOQT JWT file path\n" +
  "  --max-conns-per-ip <N>          Max concurrent RTMP publishers per client IP (default: 8)\n" +
  "  --max-sessions <N>              Exit after serving N RTMP sessions (0 = unlimited)\n"
}

///|
priv struct IngestOpts {
  mut rtmp_listen : String
  mut tls_cert_file : String
  mut tls_key_file : String
  mut allow_insecure_rtmp : Bool
  mut relay_addr : String
  mut relay_sni : String
  mut ca_cert : String
  mut quic_cc : @client.QuicCongestion
  mut insecure_dev_cert : Bool
  mut token_env : String
  mut token_file : String
  mut max_conns_per_ip : Int32
  mut max_sessions : Int32
}

///|
fn parse_u32_flag(s : StringView) -> Int32? {
  if s.length() == 0 {
    return None
  }
  let mut acc = 0
  for ch in s {
    let c = ch.to_int()
    if c < 48 || c > 57 {
      return None
    }
    acc = acc * 10 + (c - 48)
    if acc > 1_000_000 {
      return None
    }
  }
  Some(acc)
}

///|
fn is_loopback_bind(addr : String) -> Bool {
  addr.has_prefix("127.0.0.1:") ||
  addr.has_prefix("[::1]:") ||
  addr.has_prefix("localhost:")
}

///|
fn parse_ingest_opts(args : ArrayView[String]) -> Result[IngestOpts, String] {
  let o : IngestOpts = {
    rtmp_listen: "127.0.0.1:1935",
    tls_cert_file: "",
    tls_key_file: "",
    allow_insecure_rtmp: false,
    relay_addr: "",
    relay_sni: "",
    ca_cert: "",
    quic_cc: NewReno,
    insecure_dev_cert: false,
    token_env: "",
    token_file: "",
    max_conns_per_ip: 8,
    max_sessions: 0,
  }
  let mut i = 0
  while i < args.length() {
    let a = args[i]
    let next_val = fn() -> Result[String, String] {
      if i + 1 >= args.length() {
        return Err("missing value for \{a}")
      }
      i += 1
      Ok(args[i])
    }
    let (k, inline_v) : (String, String?) = if a.has_prefix("--") {
      let mut eq = -1
      for j = 2; j < a.length(); j = j + 1 {
        if a.code_unit_at(j).to_int() == 61 {
          eq = j
          break
        }
      }
      if eq > 2 {
        (a[:eq].to_owned(), Some(a[eq + 1:].to_owned()))
      } else {
        (a, None)
      }
    } else {
      return Err("unexpected argument: \{a}")
    }
    let get_v = fn() -> Result[String, String] {
      match inline_v {
        Some(v) => Ok(v)
        None => next_val()
      }
    }
    match k {
      "--rtmp-listen" =>
        match get_v() {
          Ok(v) => o.rtmp_listen = v
          Err(e) => return Err(e)
        }
      "--tls-cert-file" =>
        match get_v() {
          Ok(v) => o.tls_cert_file = v
          Err(e) => return Err(e)
        }
      "--tls-key-file" =>
        match get_v() {
          Ok(v) => o.tls_key_file = v
          Err(e) => return Err(e)
        }
      "--allow-insecure-rtmp" =>
        o.allow_insecure_rtmp = match inline_v {
          Some(v) => v == "true" || v == "1"
          None => true
        }
      "--relay-addr" =>
        match get_v() {
          Ok(v) => o.relay_addr = v
          Err(e) => return Err(e)
        }
      "--relay-sni" =>
        match get_v() {
          Ok(v) => o.relay_sni = v
          Err(e) => return Err(e)
        }
      "--ca-cert" =>
        match get_v() {
          Ok(v) => o.ca_cert = v
          Err(e) => return Err(e)
        }
      "--quic-cc" =>
        match get_v() {
          Ok(v) =>
            o.quic_cc = @client.QuicCongestion::parse(v) catch {
              _ => return Err("--quic-cc must be newreno or bbr")
            }
          Err(e) => return Err(e)
        }
      "--insecure-dev-cert" =>
        o.insecure_dev_cert = match inline_v {
          Some(v) => v == "true" || v == "1"
          None => true
        }
      "--token-env" =>
        match get_v() {
          Ok(v) => o.token_env = v
          Err(e) => return Err(e)
        }
      "--token-file" =>
        match get_v() {
          Ok(v) => o.token_file = v
          Err(e) => return Err(e)
        }
      "--max-conns-per-ip" =>
        match get_v() {
          Ok(v) =>
            match parse_u32_flag(v[:]) {
              Some(n) if n >= 1 && n <= 1024 => o.max_conns_per_ip = n
              _ => return Err("--max-conns-per-ip must be in 1..1024")
            }
          Err(e) => return Err(e)
        }
      "--max-sessions" =>
        match get_v() {
          Ok(v) =>
            match parse_u32_flag(v[:]) {
              Some(n) => o.max_sessions = n
              None => return Err("invalid --max-sessions: \{v}")
            }
          Err(e) => return Err(e)
        }
      _ => return Err("unknown option: \{k}")
    }
    i += 1
  }
  if o.relay_addr.is_empty() {
    return Err("--relay-addr <host:port> is required")
  }
  if o.validate_listener(rtmps_accept is Some(_)) is Err(message) {
    return Err(message)
  }
  Ok(o)
}

///|
fn IngestOpts::validate_listener(
  o : IngestOpts,
  tls_available : Bool,
) -> Result[Unit, String] {
  if o.tls_cert_file.is_empty() != o.tls_key_file.is_empty() {
    return Err("--tls-cert-file and --tls-key-file must both be specified")
  }
  let has_tls = !o.tls_cert_file.is_empty()
  if has_tls && !tls_available {
    return Err(
      "Native RTMPS requires server TLS, which is unavailable on Windows",
    )
  }
  if !has_tls && !is_loopback_bind(o.rtmp_listen) && !o.allow_insecure_rtmp {
    return Err(
      "plaintext RTMP on non-loopback address (\{o.rtmp_listen}) is blocked by default; configure --tls-cert-file/--tls-key-file for RTMPS or pass --allow-insecure-rtmp",
    )
  }
  Ok(())
}

///|
fn build_ingest_client_config(
  o : IngestOpts,
  trusted_certs : Array[Bytes],
  eff_jwt : String,
) -> @client.MoqtClientConfig {
  @client.MoqtClientConfig::new(
    o.relay_addr,
    server_name=o.relay_sni,
    trusted_cert_ders=trusted_certs,
    quic_cc=o.quic_cc,
    insecure_dev_cert=o.insecure_dev_cert,
    auth_jwt=if eff_jwt.is_empty() { b"" } else { @utf8.encode(eff_jwt[:]) },
    high_throughput=true,
    implementation=b"lunacast-rtmp-ingest/0.2.2",
  )
}

///|
fn token_fingerprint(tok : String) -> String {
  if tok.is_empty() {
    return "none"
  }
  let digest = @sha2.hash(@utf8.encode(tok[:])[:], kind=@sha2.Kind::Sha256)
  let lut = b"0123456789abcdef"
  let sb = StringBuilder(capacity=16)
  sb.write_string("sha256:")
  for i = 0; i < 4; i = i + 1 {
    let v = digest[i].to_int()
    sb.write_char(lut[(v >> 4) & 0xF].to_int().unsafe_to_char())
    sb.write_char(lut[v & 0xF].to_int().unsafe_to_char())
  }
  sb.to_string()
}

///|
fn extract_peer_ip(addr_str : String) -> String {
  if addr_str.has_prefix("[") {
    for i = 1; i < addr_str.length(); i = i + 1 {
      if addr_str.code_unit_at(i).to_int() == 93 {
        return addr_str[1:i].to_owned()
      }
    }
  }
  for i = addr_str.length() - 1; i >= 0; i = i - 1 {
    if addr_str.code_unit_at(i).to_int() == 58 {
      return addr_str[:i].to_owned()
    }
  }
  addr_str
}

///|
async fn[R : @io.Reader] read_exact_bytes(r : R, n : Int32) -> Bytes? {
  let buf = Buffer(capacity=n)
  let scratch = FixedArray::make(4096, b'\x00')
  while buf.length() < n {
    let want = n - buf.length()
    let step = if want < 4096 { want } else { 4096 }
    let got = r.read(scratch, offset=0, max_len=step) catch { _ => 0 }
    if got <= 0 {
      return None
    }
    buf.write_bytesview(scratch.unsafe_reinterpret_as_bytes()[0:got])
  }
  Some(buf.to_bytes())
}

///|
fn format_ns_string(ns : @wire.TrackNamespace) -> String {
  let sb = StringBuilder(capacity=48)
  for i = 0; i < ns.parts.length(); i = i + 1 {
    if i > 0 {
      sb.write_char('/')
    }
    sb.write_string(@utf8.decode(ns.parts[i][:]) catch { _ => "?" })
  }
  sb.to_string()
}

///|
fn build_video_loc_props(vf : @rtmp.DemuxedVideoFrame) -> Bytes {
  let b0 = @loc.frame_marking_byte0(
    start_of_frame=true,
    end_of_frame=true,
    independent=vf.is_keyframe,
    discardable=!vf.is_keyframe,
    base_layer_sync=vf.is_keyframe,
    temporal_id=b'\x00',
  )
  let mark = Bytes::from_array([b0])
  let buf = Buffer(capacity=48 + vf.config_bytes.length())
  if (Some(
      @loc.LocFastMeta::build(
        timescale=1_000_000UL,
        timestamp=vf.pts_us,
        marking=mark[:],
      ),
    ) catch {
      _ => None
    })
    is Some(meta) {
    let cfgs : @loc.LocConfigRefs = {
      video_config: vf.config_bytes[:],
      audio_config: b""[:],
      codec_string: b""[:],
    }
    ignore(
      Some(@loc.encode_loc_properties(buf, meta, configs=cfgs)) catch {
        _ => None
      },
    )
  }
  buf.to_bytes()
}

///|
fn build_audio_loc_props(af : @rtmp.DemuxedAudioFrame) -> Bytes {
  let buf = Buffer(capacity=32 + af.audio_config.length())
  if (Some(@loc.LocFastMeta::build(timescale=1_000_000UL, timestamp=af.pts_us)) catch {
      _ => None
    })
    is Some(meta) {
    let cfgs : @loc.LocConfigRefs = {
      video_config: b""[:],
      audio_config: af.audio_config[:],
      codec_string: b""[:],
    }
    ignore(
      Some(@loc.encode_loc_properties(buf, meta, configs=cfgs)) catch {
        _ => None
      },
    )
  }
  buf.to_bytes()
}

///|
async fn[S : @io.Writer] write_all_stream(s : S, data : Bytes) -> Bool {
  @io.Writer::write(s, data) catch {
    _ => return false
  }
  true
}

///|
async fn[S : @io.Reader] read_chunk_stream(
  s : S,
  buf : FixedArray[Byte],
  max_len : Int32,
) -> Int32 {
  @io.Reader::read(s, buf, offset=0, max_len~) catch {
    _ => 0
  }
}

///|
async fn[S : @io.Reader + @io.Writer] handle_rtmp_stream(
  stream : S,
  peer_ip : String,
  o : IngestOpts,
  trusted_certs : Array[Bytes],
  fallback_jwt : String,
) -> Unit {
  // 1. RTMP 1.0 Handshake with strict 5s timeout (C0+C1 -> S0+S1+S2 -> C2).
  let hs_ok = @async.with_timeout_opt(5_000, () => {
    guard read_exact_bytes(stream, 1 + @rtmp.rtmp_handshake_packet_len)
      is Some(c01) else {
      return false
    }
    if c01[0] != @rtmp.rtmp_version {
      return false
    }
    let s012 = @rtmp.build_rtmp_s0_s1_s2(c01[1:]) catch { _ => return false }
    if !write_all_stream(stream, s012) {
      return false
    }
    read_exact_bytes(stream, @rtmp.rtmp_handshake_packet_len) is Some(_)
  }) catch {
    _ => None
  }
  guard hs_ok is Some(true) else { return }

  let reader = @rtmp.RtmpChunkReader::new()
  let vdemux = @rtmp.FlvVideoDemuxer::new()
  let ademux = @rtmp.FlvAudioDemuxer::new()

  let mut app_name = ""
  let mut moqt_cli : @client.MoqtClient? = None
  let mut pub_ns_str = ""
  let mut vid_pub_sid : UInt64? = None
  let mut aud_pub_sid : UInt64? = None
  let mut cat_pub_sid : UInt64? = None
  let mut vid_group = 0UL
  let mut vid_obj = 0UL
  let mut aud_group = 0UL
  let mut cat_group = 0UL
  let mut catalog_sent = false
  let mut last_vid_codec = ""
  let mut last_aud_codec = ""

  defer @async.protect_from_cancel(() => {
    if moqt_cli is Some(c) {
      if vid_pub_sid is Some(s) {
        ignore(c.send_publish_done(s))
      }
      if aud_pub_sid is Some(s) {
        ignore(c.send_publish_done(s))
      }
      if cat_pub_sid is Some(s) {
        ignore(c.send_publish_done(s))
      }
      ignore(Some(c.close_graceful()) catch { _ => None })
    }
  })

  let emit_catalog = fn(c : @client.MoqtClient) -> Unit {
    if pub_ns_str.is_empty() {
      return
    }
    let tracks : Array[@msf.MsfTrack] = []
    if !last_vid_codec.is_empty() {
      if (Some(
          @msf.MsfTrack::video(
            "video",
            codec=last_vid_codec,
            bitrate=2_500_000L,
            framerate=30.0,
            track_ns=pub_ns_str,
          ),
        ) catch {
          _ => None
        })
        is Some(vt) {
        tracks.push(vt)
      }
    }
    if !last_aud_codec.is_empty() {
      if (Some(
          @msf.MsfTrack::audio(
            "audio",
            codec=last_aud_codec,
            bitrate=128_000L,
            samplerate=ademux.sample_rate().to_int64(),
            channel_config="\{ademux.channels()}",
            track_ns=pub_ns_str,
          ),
        ) catch {
          _ => None
        })
        is Some(at) {
        tracks.push(at)
      }
    }
    if !tracks.is_empty() {
      if (Some(@msf.MsfCatalog::new(tracks)) catch { _ => None }) is Some(cat) {
        cat_group += 1UL
        let cb = @msf.encode_catalog_bytes(Independent(cat))
        c.send_subgroup_object(3UL, cat_group, 0UL, b""[:], cb[:])
        catalog_sent = true
      }
    }
  }

  let scratch = FixedArray::make(16_384, b'\x00')
  let msg_batch : Array[@rtmp.RtmpMessage] = []
  let mut running = true
  while running && !@async.is_being_cancelled() {
    let n_opt = @async.with_timeout_opt(60_000, () => {
      read_chunk_stream(stream, scratch, 16_384)
    }) catch {
      _ => None
    }
    let n = match n_opt {
      Some(v) => v
      None => 0
    }
    if n <= 0 {
      break
    }
    msg_batch.clear()
    let feed_ok = try {
      reader.feed(scratch.unsafe_reinterpret_as_bytes()[0:n], fn(m) {
        msg_batch.push(m)
      })
      true
    } catch {
      _ => false
    }
    if !feed_ok {
      break
    }

    for msg in msg_batch {
      if msg.msg_type_id == @rtmp.rtmp_msg_command_amf0 {
        let vals = @rtmp.decode_amf0_values(msg.payload[:]) catch {
          _ => continue
        }
        if vals.is_empty() {
          continue
        }
        let cmd = match vals[0] {
          @rtmp.Str(s) => s
          _ => ""
        }
        let txn = if vals.length() >= 2 {
          match vals[1] {
            @rtmp.Number(x) => x
            _ => 0.0
          }
        } else {
          0.0
        }
        if cmd == "connect" {
          if vals.length() >= 3 && vals[2] is @rtmp.Obj(props) {
            if props.get("app") is Some(@rtmp.Str(a)) {
              app_name = a
            }
          }
          if !write_all_stream(stream, @rtmp.build_window_ack_size(2_500_000)) ||
            !write_all_stream(stream, @rtmp.build_set_peer_bandwidth(2_500_000)) ||
            !write_all_stream(stream, @rtmp.build_set_chunk_size(4_096)) ||
            !write_all_stream(stream, @rtmp.build_stream_begin(0)) ||
            !write_all_stream(stream, @rtmp.build_connect_result(txn)) {
            running = false
          }
        } else if cmd == "createStream" {
          if !write_all_stream(stream, @rtmp.build_create_stream_result(txn, 1)) {
            running = false
          }
        } else if cmd == "releaseStream" ||
          cmd == "FCPublish" ||
          cmd == "_checkbw" {
          if txn != 0.0 &&
            !write_all_stream(stream, @rtmp.build_simple_result(txn)) {
            running = false
          }
        } else if cmd == "publish" {
          if moqt_cli is Some(_) {
            // Reject duplicate `publish` commands on the same RTMP connection to avoid client leaks.
            running = false
            break
          }
          let raw_key = if vals.length() >= 4 {
            match vals[3] {
              @rtmp.Str(s) => s
              _ => ""
            }
          } else {
            ""
          }
          let target_res = Ok(
            @rtmp.parse_rtmp_publish_target(app_name, raw_key),
          ) catch {
            e => Err(e)
          }
          match target_res {
            Err(_) => {
              running = false
              break
            }
            Ok((target_ns, key_jwt_opt)) => {
              let eff_jwt = match key_jwt_opt {
                Some(t) => t
                None => fallback_jwt
              }
              pub_ns_str = format_ns_string(target_ns)
              @stdio.stdout.write(
                "[rtmp-ingest] publisher ip=\{peer_ip} ns=\{pub_ns_str} token=\{token_fingerprint(eff_jwt)}\n",
              )
              let ccfg = build_ingest_client_config(o, trusted_certs, eff_jwt)
              let cli_res : Result[@client.MoqtClient, Error] = Ok(
                @client.MoqtClient::connect(ccfg),
              ) catch {
                e => Err(e)
              }
              match cli_res {
                Err(_) => {
                  running = false
                  break
                }
                Ok(c) => {
                  if !c.wait_established(max_steps=200) {
                    c.close()
                    running = false
                    break
                  }
                  vid_pub_sid = c.publish_track_with_props(
                    { track_ns: target_ns, name: b"video", },
                    1UL,
                    [],
                  )
                  aud_pub_sid = c.publish_track_with_props(
                    { track_ns: target_ns, name: b"audio", },
                    2UL,
                    [],
                  )
                  cat_pub_sid = c.publish_track_with_props(
                    { track_ns: target_ns, name: b"catalog", },
                    3UL,
                    [],
                  )
                  for _w = 0; _w < 60 && c.pub_ok_count() < 3; _w = _w + 1 {
                    c.pump_once(wait_ms=5)
                  }
                  if c.last_req_error() is Some(_) {
                    c.close()
                    running = false
                    break
                  }
                  moqt_cli = Some(c)
                  if !write_all_stream(stream, @rtmp.build_stream_begin(1)) ||
                    !write_all_stream(
                      stream,
                      @rtmp.build_on_status_publish_start(1),
                    ) {
                    running = false
                  }
                }
              }
            }
          }
        } else if cmd == "deleteStream" || cmd == "FCUnpublish" {
          running = false
          break
        }
      } else if msg.msg_type_id == @rtmp.rtmp_msg_video {
        if moqt_cli is Some(c) {
          if (vdemux.demux(msg.timestamp, msg.payload[:]) catch { _ => None })
            is Some(vf) {
            if vf.is_keyframe || vid_group == 0UL {
              vid_group += 1UL
              vid_obj = 0UL
            } else {
              vid_obj += 1UL
            }
            let props = build_video_loc_props(vf)
            guard c.wait_publish_slot(vf.annexb_payload.length()) else {
              raise Failure::Failure(
                "video publisher closed or stalled awaiting stream credit",
              )
            }
            c.send_subgroup_object(
              1UL,
              vid_group,
              vid_obj,
              props[:],
              vf.annexb_payload[:],
            )
            if vf.codec != last_vid_codec {
              last_vid_codec = vf.codec
              emit_catalog(c)
            }
            c.pump_once(wait_ms=1)
          }
        }
      } else if msg.msg_type_id == @rtmp.rtmp_msg_audio {
        if moqt_cli is Some(c) {
          if (ademux.demux(msg.timestamp, msg.payload[:]) catch { _ => None })
            is Some(af) {
            aud_group += 1UL
            let props = build_audio_loc_props(af)
            guard c.wait_publish_slot(af.payload.length()) else {
              raise Failure::Failure(
                "audio publisher closed or stalled awaiting stream credit",
              )
            }
            c.send_subgroup_object(2UL, aud_group, 0UL, props[:], af.payload[:])
            if af.codec != last_aud_codec || !catalog_sent {
              last_aud_codec = af.codec
              emit_catalog(c)
            }
            c.pump_once(wait_ms=1)
          }
        }
      }
    }
  }
}

///|
// The Windows backend of moonbitlang/async supports TLS clients only.
#cfg(platform="windows")
let rtmps_accept : (async (@socket.Tcp, String, String) -> @tls.Tls?)? = None

///|
#cfg(not(platform="windows"))
let rtmps_accept : (async (@socket.Tcp, String, String) -> @tls.Tls?)? = Some(
  accept_rtmps_tls,
)

///|
#cfg(not(platform="windows"))
#warnings("-alert_internal")
async fn accept_rtmps_tls(
  tcp : @socket.Tcp,
  cert_file : String,
  key_file : String,
) -> @tls.Tls? {
  @async.with_timeout_opt(5_000, () => {
    @tls.Tls::server(
      tcp,
      private_key_file=key_file,
      private_key_type=PEM,
      certificate_file=cert_file,
      certificate_type=PEM,
    )
  }) catch {
    _ => None
  }
}

///|
async fn run_ingest_server(o : IngestOpts) -> Unit {
  let trusted : Array[Bytes] = if !o.ca_cert.is_empty() {
    let raw = @fs.read_file(o.ca_cert).binary()
    @client.parse_trusted_certs(raw[:])
  } else {
    []
  }
  let fallback_jwt = if !o.token_file.is_empty() {
    @fs.read_file(o.token_file).text().trim().to_owned()
  } else if !o.token_env.is_empty() {
    @env.get_env_var(o.token_env).unwrap_or("")
  } else {
    ""
  }
  let bind_addr = @socket.Addr::parse(o.rtmp_listen[:])
  let server = @socket.TcpServer(bind_addr, reuse_addr=true)
  defer server.close()
  let has_tls = !o.tls_cert_file.is_empty()
  @stdio.stdout.write(
    "LUNACAST_RTMP_READY listen=\{server.addr} tls=\{has_tls} relay=\{o.relay_addr}\n",
  )

  let ip_conns : Map[String, Int32] = Map([])
  let mut served = 0

  @async.with_task_group(group => {
    while !@async.is_being_cancelled() {
      if o.max_sessions > 0 && served >= o.max_sessions {
        break
      }
      let (tcp, peer_addr) = server.accept()
      let peer_ip = extract_peer_ip(peer_addr.to_string())
      let cur = ip_conns.get(peer_ip).unwrap_or(0)
      if cur >= o.max_conns_per_ip {
        tcp.close()
        continue
      }
      ip_conns[peer_ip] = cur + 1
      served += 1
      group.spawn_bg(() => {
        defer {
          tcp.close()
          let next_c = ip_conns.get(peer_ip).unwrap_or(1) - 1
          if next_c <= 0 {
            ip_conns.remove(peer_ip)
          } else {
            ip_conns[peer_ip] = next_c
          }
        }
        if has_tls {
          guard rtmps_accept is Some(accept) else { return }
          if accept(tcp, o.tls_cert_file, o.tls_key_file) is Some(tls_s) {
            defer tls_s.close()
            handle_rtmp_stream(tls_s, peer_ip, o, trusted, fallback_jwt)
          }
        } else {
          handle_rtmp_stream(tcp, peer_ip, o, trusted, fallback_jwt)
        }
      })
    }
  })
}

///|
async fn main {
  @signal.set_global_cancellation_signals([SIGINT, SIGTERM])
  let raw_args = @env.args()
  if raw_args.length() >= 2 && (raw_args[1] == "--help" || raw_args[1] == "-h") {
    println(ingest_help())
    return
  }
  match parse_ingest_opts(raw_args[1:]) {
    Err(msg) => {
      println("[lunacast-rtmp-ingest] error: \{msg}")
      @env.exit(2)
    }
    Ok(opts) => {
      let res : Result[Unit, Error] = Ok(run_ingest_server(opts)) catch {
        e => Err(e)
      }
      match res {
        Ok(_) => ()
        Err(e) => {
          println("[lunacast-rtmp-ingest] error: \{e}")
          @env.exit(1)
        }
      }
    }
  }
}
