///|
/// `lunacast-recorder` — Decoupled Compliance Recorder & DVR/VOD Replay Binary (`cmd/lunacast-recorder`).
///
/// Subcommands:
/// - `record`: joins a room (with `recorder: true` JWT so SFU activates `has_active_recorder`),
///   streams lossless `.moqa` + incremental MSF `mediatimeline` + optional per-GOP CMAF fMP4 segments
///   (`0600` file permissions) and optional streaming S3 SigV4 Multipart Upload.
/// - `replay`: publishes a recorded `.moqa` + `mediatimeline` archive back onto any MOQT Relay as
///   a standard VOD broadcast (`isLive: false`, `isComplete: true`) supporting `FETCH` & `--from-ms` seek.

///|
fn recorder_help() -> String {
  "Usage: lunacast-recorder <record|replay> [OPTIONS]\n\n" +
  "Subcommands:\n" +
  "  record    Record a live room or track to .moqa + mediatimeline (+ optional CMAF fMP4 & S3)\n" +
  "  replay    Publish a recorded .moqa archive as VOD tracks with mediatimeline & FETCH seek\n\n" +
  "Options:\n" +
  "  --addr <host:port>              Relay/SFU QUIC UDP endpoint (required)\n" +
  "  --sni <hostname>                TLS SNI hostname (default: localhost)\n" +
  "  --ca-cert <path>                Trusted CA/leaf PEM or DER certificate\n" +
  "  --quic-cc=newreno|bbr           QUIC congestion control (default: newreno)\n" +
  "  --insecure-dev-cert             Skip cert verify ONLY on loopback endpoints\n" +
  "  --token-env <VAR>               Read MOQT JWT (with recorder:true for compliance) from env\n" +
  "  --token-file <path>             Read MOQT JWT from file\n" +
  "  --room <room_id>                Record all tracks in room (subscribes to room MSF catalog)\n" +
  "  --ns <seg1/seg2/...>            Explicit namespace (record single track or replay target ns)\n" +
  "  --track <name>                  Explicit track name (optional when --room is set)\n" +
  "  --format moqa|cmaf|both         Output format for record (default: moqa)\n" +
  "  --output-dir <dir>              Local output directory (files written 0600, default: .)\n" +
  "  --prefix <name>                 Archive filename prefix (default: room or 'recording')\n" +
  "  --input <file.moqa>             Input .moqa archive for replay\n" +
  "  --from-ms <pts_ms>              Start replay from media PTS ms via mediatimeline seek\n" +
  "  --sframe-room <room>            Optional SFrame room ID (decrypts for CMAF; .moqa stays lossless)\n" +
  "  --sframe-passphrase-env <VAR>   Read SFrame passphrase from env var\n" +
  "  --s3-endpoint <url>             Optional S3 endpoint (HTTPS + RFC 6890 SSRF enforced)\n" +
  "  --s3-bucket <bucket>            Optional S3 bucket (creds via LUNACAST_S3_ACCESS_KEY/SECRET_KEY)\n" +
  "  --s3-region <region>            Optional S3 region (default: us-east-1)\n" +
  "  --allow-insecure-s3             Allow loopback HTTP MinIO S3 endpoint (local dev only)\n" +
  "  --max-objects <N>               Stop record after N objects (0 = unlimited)\n" +
  "  --max-seconds <N>               Stop record after N seconds (default: 0 = until SIGINT)\n" +
  "  --hold-ms <N>                   Hold replay publisher open after streaming (default: 3000)\n"
}

///|
priv struct RecOpts {
  mut addr : String
  mut sni : String
  mut ca_cert : String
  mut quic_cc : @client.QuicCongestion
  mut insecure_dev_cert : Bool
  mut token_env : String
  mut token_file : String
  mut room : String
  mut ns : String
  mut track : String
  mut format : String
  mut output_dir : String
  mut prefix : String
  mut input_path : String
  mut from_ms : Int64
  mut sframe_room : String
  mut sframe_pass_env : String
  mut s3_endpoint : String
  mut s3_bucket : String
  mut s3_region : String
  mut allow_insecure_s3 : Bool
  mut max_objects : Int32
  mut max_seconds : Int32
  mut hold_ms : Int32
}

///|
fn parse_u64_dec(s : StringView) -> UInt64? {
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
fn parse_rec_opts(args : ArrayView[String]) -> Result[RecOpts, String] {
  let o : RecOpts = {
    addr: "",
    sni: "",
    ca_cert: "",
    quic_cc: NewReno,
    insecure_dev_cert: false,
    token_env: "",
    token_file: "",
    room: "",
    ns: "",
    track: "",
    format: "moqa",
    output_dir: ".",
    prefix: "",
    input_path: "",
    from_ms: 0L,
    sframe_room: "",
    sframe_pass_env: "",
    s3_endpoint: "",
    s3_bucket: "",
    s3_region: "us-east-1",
    allow_insecure_s3: false,
    max_objects: 0,
    max_seconds: 0,
    hold_ms: 3000,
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
      return Err("unexpected positional argument: \{a}")
    }
    let get_v = fn() -> Result[String, String] {
      match inline_v {
        Some(v) => Ok(v)
        None => next_val()
      }
    }
    match k {
      "--addr" =>
        match get_v() {
          Ok(v) => o.addr = v
          Err(e) => return Err(e)
        }
      "--sni" =>
        match get_v() {
          Ok(v) => o.sni = v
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
      "--room" =>
        match get_v() {
          Ok(v) => o.room = v
          Err(e) => return Err(e)
        }
      "--ns" =>
        match get_v() {
          Ok(v) => o.ns = v
          Err(e) => return Err(e)
        }
      "--track" =>
        match get_v() {
          Ok(v) => o.track = v
          Err(e) => return Err(e)
        }
      "--format" =>
        match get_v() {
          Ok(v) if v == "moqa" || v == "cmaf" || v == "both" => o.format = v
          Ok(v) =>
            return Err("invalid --format '\{v}' (expected moqa|cmaf|both)")
          Err(e) => return Err(e)
        }
      "--output-dir" =>
        match get_v() {
          Ok(v) => o.output_dir = v
          Err(e) => return Err(e)
        }
      "--prefix" =>
        match get_v() {
          Ok(v) => o.prefix = v
          Err(e) => return Err(e)
        }
      "--input" =>
        match get_v() {
          Ok(v) => o.input_path = v
          Err(e) => return Err(e)
        }
      "--from-ms" =>
        match get_v() {
          Ok(v) =>
            match parse_u64_dec(v[:]) {
              Some(n) => o.from_ms = n.reinterpret_as_int64()
              None => return Err("invalid --from-ms: \{v}")
            }
          Err(e) => return Err(e)
        }
      "--sframe-room" =>
        match get_v() {
          Ok(v) => o.sframe_room = v
          Err(e) => return Err(e)
        }
      "--sframe-passphrase-env" =>
        match get_v() {
          Ok(v) => o.sframe_pass_env = v
          Err(e) => return Err(e)
        }
      "--s3-endpoint" =>
        match get_v() {
          Ok(v) => o.s3_endpoint = v
          Err(e) => return Err(e)
        }
      "--s3-bucket" =>
        match get_v() {
          Ok(v) => o.s3_bucket = v
          Err(e) => return Err(e)
        }
      "--s3-region" =>
        match get_v() {
          Ok(v) => o.s3_region = v
          Err(e) => return Err(e)
        }
      "--allow-insecure-s3" =>
        o.allow_insecure_s3 = match inline_v {
          Some(v) => v == "true" || v == "1"
          None => true
        }
      "--max-objects" =>
        match get_v() {
          Ok(v) =>
            match parse_u64_dec(v[:]) {
              Some(n) => o.max_objects = n.to_int()
              None => return Err("invalid --max-objects: \{v}")
            }
          Err(e) => return Err(e)
        }
      "--max-seconds" =>
        match get_v() {
          Ok(v) =>
            match parse_u64_dec(v[:]) {
              Some(n) => o.max_seconds = n.to_int()
              None => return Err("invalid --max-seconds: \{v}")
            }
          Err(e) => return Err(e)
        }
      "--hold-ms" =>
        match get_v() {
          Ok(v) =>
            match parse_u64_dec(v[:]) {
              Some(n) => o.hold_ms = n.to_int()
              None => return Err("invalid --hold-ms: \{v}")
            }
          Err(e) => return Err(e)
        }
      _ => return Err("unknown option: \{k}")
    }
    i += 1
  }
  if o.addr.is_empty() {
    return Err("--addr <host:port> is required")
  }
  Ok(o)
}

///|
async fn build_rec_client_config(o : RecOpts) -> @client.MoqtClientConfig {
  let trusted : Array[Bytes] = if !o.ca_cert.is_empty() {
    let raw = @fs.read_file(o.ca_cert).binary()
    @client.parse_trusted_certs(raw[:])
  } else {
    []
  }
  let jwt_str = if !o.token_file.is_empty() {
    @fs.read_file(o.token_file).text().trim().to_owned()
  } else if !o.token_env.is_empty() {
    @env.get_env_var(o.token_env).unwrap_or("")
  } else {
    ""
  }
  let jwt_bytes = if jwt_str.is_empty() {
    b""
  } else {
    @utf8.encode(jwt_str[:])
  }
  @client.MoqtClientConfig::new(
    o.addr,
    server_name=o.sni,
    trusted_cert_ders=trusted,
    quic_cc=o.quic_cc,
    insecure_dev_cert=o.insecure_dev_cert,
    auth_jwt=jwt_bytes,
    high_throughput=true,
    implementation=b"lunacast-recorder/0.2.0",
  )
}

///|
fn safe_filename_part(s : String) -> String {
  let sb = StringBuilder(capacity=s.length())
  for ch in s {
    let c = ch.to_int()
    let ok = (c >= 48 && c <= 57) ||
      (c >= 65 && c <= 90) ||
      (c >= 97 && c <= 122) ||
      c == 45 ||
      c == 95
    sb.write_char(if ok { ch } else { '_' })
  }
  let out = sb.to_string()
  if out.is_empty() {
    "track"
  } else {
    out
  }
}

///|
fn format_track_key_str(tr : @wire.FullTrackName) -> String {
  let sb = StringBuilder(capacity=64)
  for i = 0; i < tr.track_ns.parts.length(); i = i + 1 {
    if i > 0 {
      sb.write_char('/')
    }
    sb.write_string(@utf8.decode(tr.track_ns.parts[i][:]) catch { _ => "?" })
  }
  sb.write_char('/')
  sb.write_string(@utf8.decode(tr.name[:]) catch { _ => "?" })
  sb.to_string()
}

///|
priv struct TrackCmafState {
  safe_name : String
  is_audio : Bool
  mut init_written : Bool
  mux : @archive.CmafGopMuxer
  mut seg_idx : Int32
  files : Array[String]
}

///|
async fn write_file_0600(path : String, data : Bytes) -> Unit {
  let f = @fs.open(
    path,
    mode=WriteOnly,
    create_mode=CreateOrTruncate,
    permission=0o600,
  )
  defer f.close()
  f.write(data)
}

///|
async fn run_record(o : RecOpts) -> Unit {
  if o.room.is_empty() && (o.ns.is_empty() || o.track.is_empty()) {
    raise Failure::Failure(
      "record requires --room <room_id> or explicit --ns <ns> --track <name>",
    )
  }
  let s3_opt : @archive.S3Config? = if !o.s3_endpoint.is_empty() ||
    !o.s3_bucket.is_empty() {
    match
      @archive.S3Config::from_env(
        o.s3_endpoint,
        o.s3_bucket,
        region=o.s3_region,
        allow_insecure_s3=o.allow_insecure_s3,
      ) {
      Ok(c) => Some(c)
      Err(e) => raise Failure::Failure(e)
    }
  } else {
    None
  }
  let sframe_opt : @client.SFrameMediaAdapter? = if !o.sframe_room.is_empty() &&
    !o.sframe_pass_env.is_empty() {
    let pass = @env.get_env_var(o.sframe_pass_env).unwrap_or("")
    if pass.is_empty() {
      raise Failure::Failure("env var \{o.sframe_pass_env} is unset or empty")
    }
    Some(
      @client.SFrameMediaAdapter::from_passphrase(
        o.sframe_room,
        pass,
        "recorder",
        "video",
      ),
    )
  } else {
    None
  }

  let cfg = build_rec_client_config(o)
  let cli = @client.MoqtClient::connect(cfg)
  defer cli.close()
  if !cli.wait_established(max_steps=250) {
    raise Failure::Failure("MOQT handshake failed")
  }

  let subscribed : Map[String, Bool] = Map([])
  let mut catalog_key = ""
  let mut cur_cat : @msf.MsfCatalog? = None
  let mut last_cat_loc : (UInt64, UInt64)? = None

  if !o.room.is_empty() {
    let cat_tr : @wire.FullTrackName = {
      track_ns: {
        parts: [b"lunacast", b"v1", b"room", @utf8.encode(o.room[:])],
      },
      name: b"catalog",
    }
    catalog_key = format_track_key_str(cat_tr)
    guard cli.subscribe_track(cat_tr, rendezvous_timeout_ms=30_000UL) else {
      raise Failure::Failure("failed subscribing to room catalog")
    }
  }
  if !o.ns.is_empty() && !o.track.is_empty() {
    guard @client.parse_track_namespace(o.ns) is Some(ns) else {
      raise Failure::Failure("invalid --ns '\{o.ns}'")
    }
    let tr : @wire.FullTrackName = {
      track_ns: ns,
      name: @utf8.encode(o.track[:]),
    }
    let tk = format_track_key_str(tr)
    subscribed[tk] = true
    guard cli.subscribe_track(tr, rendezvous_timeout_ms=10_000UL) else {
      raise Failure::Failure("failed subscribing to track \{tk}")
    }
  }

  let base_prefix = if !o.prefix.is_empty() {
    safe_filename_part(o.prefix)
  } else if !o.room.is_empty() {
    safe_filename_part(o.room)
  } else {
    "recording"
  }
  let moqa_path = "\{o.output_dir}/\{base_prefix}.moqa"
  let want_moqa = o.format == "moqa" || o.format == "both"
  let want_cmaf = o.format == "cmaf" || o.format == "both"
  let moqa_writer : @archive.MoqaFileWriter? = if want_moqa {
    Some(@archive.MoqaFileWriter::create(moqa_path))
  } else {
    None
  }
  let cmaf_tracks : Map[String, TrackCmafState] = Map([])
  let mut total_recorded = 0
  let mut finalized = false
  let started_ms = @async.now()
  let deadline_ms = if o.max_seconds > 0 {
    started_ms + o.max_seconds.to_int64() * 1000L
  } else {
    0L
  }

  let finalize_outputs = async fn() -> Array[(String, String)] {
    if finalized {
      return []
    }
    finalized = true
    let upload_files : Array[(String, String)] = []
    if moqa_writer is Some(mw) {
      let tl_path = mw.close_and_finalize()
      upload_files.push((moqa_path, "\{base_prefix}.moqa"))
      upload_files.push((tl_path, "\{base_prefix}.moqa.mediatimeline.json"))
    }
    for _, st in cmaf_tracks {
      if st.init_written && st.mux.flush_segment() is Some(seg_bytes) {
        let spath = "\{o.output_dir}/\{base_prefix}_\{st.safe_name}_seg\{st.seg_idx}.m4s"
        write_file_0600(spath, seg_bytes)
        st.seg_idx += 1
        st.files.push(spath)
      }
      for fp in st.files {
        let fname = {
          let mut slash = -1
          for k = fp.length() - 1; k >= 0; k = k - 1 {
            if fp.code_unit_at(k).to_int() == 47 {
              slash = k
              break
            }
          }
          if slash >= 0 {
            fp[slash + 1:].to_owned()
          } else {
            fp
          }
        }
        upload_files.push((fp, fname))
      }
    }
    upload_files
  }

  // Ensure SIGINT / SIGTERM / errors cleanly close files, flush final CMAF GOP, finalize
  // `.mediatimeline.json`, and transmit QUIC `CONNECTION_CLOSE` before exiting!
  defer @async.protect_from_cancel(() => {
    ignore(Some(finalize_outputs()) catch { _ => None })
    ignore(Some(cli.close_graceful()) catch { _ => None })
  })

  while !cli.is_closed() && !@async.is_being_cancelled() {
    if o.max_objects > 0 && total_recorded >= o.max_objects {
      break
    }
    if deadline_ms > 0L && @async.now() >= deadline_ms {
      break
    }
    cli.pump_once(wait_ms=8)
    if cli.last_req_error() is Some(code) && total_recorded == 0 {
      raise Failure::Failure(
        "recorder SUBSCRIBE rejected with MOQT error code \{code}",
      )
    }
    for obj in cli.take_received_objects() {
      let tk = match obj.track {
        Some(t) => format_track_key_str(t)
        None => "alias-\{obj.track_alias}"
      }
      if !catalog_key.is_empty() && tk == catalog_key {
        let comp = @msf.compression_from_properties(obj.properties[:]) catch {
          _ => @msf.msf_compression_none
        }
        if (Some(@msf.decode_catalog_bytes(obj.payload[:], compression=comp)) catch {
            _ => None
          })
          is Some(doc) {
          let next_cat : @msf.MsfCatalog? = match doc {
            @msf.Independent(c) =>
              if last_cat_loc is Some((pg, po)) &&
                (
                  obj.group_id < pg ||
                  (obj.group_id == pg && obj.object_id <= po)
                ) {
                None
              } else {
                Some(c)
              }
            @msf.Delta(d) =>
              if cur_cat is Some(prev) &&
                last_cat_loc is Some((pg, po)) &&
                obj.group_id == pg &&
                obj.object_id == po + 1UL {
                Some(
                  @msf.apply_delta(
                    prev,
                    d,
                    catalog_ns="lunacast/v1/room/\{o.room}",
                  ),
                ) catch {
                  _ => None
                }
              } else {
                None
              }
          }
          if next_cat is Some(cat) {
            cur_cat = Some(cat)
            last_cat_loc = Some((obj.group_id, obj.object_id))
            for item in cat.tracks() {
              let tns_s = item.track_ns().unwrap_or("")
              let tnm = item.name()
              if tns_s.is_empty() ||
                tnm.is_empty() ||
                tns_s.has_prefix("lunacast/") {
                continue
              }
              let full_k = "\{tns_s}/\{tnm}"
              if !subscribed.contains(full_k) {
                if @client.parse_track_namespace(tns_s) is Some(parsed_ns) {
                  let wtr : @wire.FullTrackName = {
                    track_ns: parsed_ns,
                    name: @utf8.encode(tnm[:]),
                  }
                  let sub_params : Array[@wire.MessageParam] = [
                    {
                      ptype: @wire.param_location_filter,
                      value: @wire.LocFilter({
                        filter_type: @wire.loc_filter_absolute_start,
                        start_group: 0UL,
                        start_object: 0UL,
                        end_group_delta: 0UL,
                        end_object: 0UL,
                      }),
                    },
                    {
                      ptype: @wire.param_rendezvous_timeout,
                      value: @wire.VarInt(5000UL),
                    },
                  ]
                  if cli.subscribe_track_with_params(wtr, sub_params) is Some(_) {
                    subscribed[full_k] = true
                  }
                }
              }
            }
          }
        }
        continue
      }

      let now_ms = (@async.now() & 0x7FFF_FFFF_FFFF_FFFFL).reinterpret_as_uint64()
      if moqa_writer is Some(mw) {
        mw.append_record({
          track_key: tk,
          group_id: obj.group_id,
          subgroup_id: obj.subgroup_id,
          object_id: obj.object_id,
          arrival_ms: now_ms,
          properties: obj.properties,
          payload: obj.payload,
        })
      }
      if want_cmaf {
        let low_tk = tk.to_lower()
        let is_audio = low_tk.contains("audio") || low_tk.contains("mic")
        let is_kf = obj.object_id == 0UL
        let plain_opt : Bytes? = match sframe_opt {
          Some(sf) => {
            let kind_s = if is_audio { "audio" } else { "video" }
            let mut pub_uid = "recorder"
            if tk.has_prefix("room/") {
              let parts : Array[String] = []
              for seg in tk.split("/") {
                if seg.length() > 0 {
                  parts.push(seg.to_owned())
                }
              }
              if parts.length() >= 3 {
                pub_uid = parts[2]
              }
            }
            Some(
              sf.decrypt_frame_for(
                obj.payload[:],
                pub_uid,
                kind_s,
                obj.group_id,
                obj.object_id,
                is_kf,
                now_ms~,
              ),
            ) catch {
              // Never mux undecryptable SFrame ciphertext as cleartext H.264/Opus in CMAF!
              _ => None
            }
          }
          None => Some(obj.payload)
        }
        if plain_opt is Some(plain_media) {
          let st = match cmaf_tracks.get(tk) {
            Some(existing) => existing
            None => {
              let created : TrackCmafState = {
                safe_name: safe_filename_part(tk),
                is_audio,
                init_written: false,
                mux: @archive.CmafGopMuxer::new(track_id=1),
                seg_idx: 1,
                files: [],
              }
              cmaf_tracks[tk] = created
              created
            }
          }
          if !st.init_written {
            let init_opt : Bytes? = if st.is_audio {
              Some(
                @archive.build_cmaf_init_segment(
                  1,
                  48_000,
                  Opus(sample_rate=48_000, channels=1),
                ),
              )
            } else {
              match @archive.extract_h264_sps_pps(plain_media[:]) {
                Some((sps, pps)) =>
                  Some(
                    @archive.build_cmaf_init_segment(
                      1,
                      90_000,
                      H264(sps~, pps~, width=1280, height=720),
                    ),
                  )
                None => None
              }
            }
            if init_opt is Some(init_bytes) {
              let ipath = "\{o.output_dir}/\{base_prefix}_\{st.safe_name}_init.mp4"
              write_file_0600(ipath, init_bytes)
              st.init_written = true
              st.files.push(ipath)
            }
          }
          if st.init_written {
            let sample_data = if st.is_audio {
              plain_media
            } else {
              @archive.annexb_to_avcc_sample(
                plain_media[:],
                strip_param_sets=true,
              )
            }
            let dur : UInt32 = if st.is_audio { 960U } else { 3000U }
            if st.mux.push_sample({
                duration: dur,
                is_keyframe: is_kf,
                data: sample_data,
              })
              is Some(seg_bytes) {
              let spath = "\{o.output_dir}/\{base_prefix}_\{st.safe_name}_seg\{st.seg_idx}.m4s"
              write_file_0600(spath, seg_bytes)
              st.seg_idx += 1
              st.files.push(spath)
            }
          }
        }
      }
      total_recorded += 1
      if o.max_objects > 0 && total_recorded >= o.max_objects {
        break
      }
    }
  }

  let upload_files = finalize_outputs()
  if s3_opt is Some(s3_cfg) {
    for item in upload_files {
      ignore(@archive.s3_upload_file_multipart(s3_cfg, item.0, item.1))
    }
  }
  cli.close_graceful()
  let summary : Json = {
    "ok": Json::boolean(true),
    "recorded_objects": Json::number(total_recorded.to_double()),
    "moqa": Json::string(if want_moqa { moqa_path } else { "" }),
    "cmaf_tracks": Json::number(cmaf_tracks.length().to_double()),
    "s3_uploaded": Json::number(
      if s3_opt is Some(_) {
        upload_files.length().to_double()
      } else {
        0.0
      },
    ),
  }
  @stdio.stdout.write("\{summary.stringify()}\n")
}

///|
async fn main {
  @signal.set_global_cancellation_signals([SIGINT, SIGTERM])
  let raw_args = @env.args()
  if raw_args.length() < 2 || raw_args[1] == "--help" || raw_args[1] == "-h" {
    println(recorder_help())
    return
  }
  let subcmd = raw_args[1]
  match parse_rec_opts(raw_args[2:]) {
    Err(msg) => {
      println("[lunacast-recorder] error: \{msg}")
      @env.exit(2)
    }
    Ok(opts) => {
      let res : Result[Unit, Error] = try {
        match subcmd {
          "record" => Ok(run_record(opts))
          "replay" => Ok(run_replay(opts))
          _ => Err(Failure::Failure("unknown subcommand: \{subcmd}"))
        }
      } catch {
        e => Err(e)
      }
      match res {
        Ok(_) => ()
        Err(e) => {
          println("[lunacast-recorder] error: \{e}")
          @env.exit(1)
        }
      }
    }
  }
}
