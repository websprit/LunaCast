///|
/// `lunacast-cli agent-stdio` — Multiplexed Binary Sidecar Loop for Python / Polyglot AI Agent SDKs
/// (Stage 6.1 Option 1A).
///
/// Wire frame layout on `stdin` (Host -> Sidecar) and `stdout` (Sidecar -> Host):
///   `[ u32_be frame_len | u32_be json_len | json_utf8 (json_len B) | raw_binary (rest B) ]`
/// where `frame_len = 4 + json_len + raw_binary.length()` (`<= 8 MiB` hard cap).

///|
let max_agent_stdio_frame_bytes : Int32 = 8_388_608

///|
fn write_u32_be_buf(buf : Buffer, v : Int32) -> Unit {
  let u = v.reinterpret_as_uint()
  buf.write_byte(((u >> 24) & 0xFFU).to_byte())
  buf.write_byte(((u >> 16) & 0xFFU).to_byte())
  buf.write_byte(((u >> 8) & 0xFFU).to_byte())
  buf.write_byte((u & 0xFFU).to_byte())
}

///|
fn read_u32_be_view(v : BytesView, off : Int32) -> Int32 {
  let b0 = v[off].to_uint()
  let b1 = v[off + 1].to_uint()
  let b2 = v[off + 2].to_uint()
  let b3 = v[off + 3].to_uint()
  ((b0 << 24) | (b1 << 16) | (b2 << 8) | b3).reinterpret_as_int()
}

///|
async fn emit_stdio_frame(
  header_obj : Map[String, Json],
  payload : BytesView,
) -> Unit {
  let json_bytes = @utf8.encode(Json::object(header_obj).stringify()[:])
  let frame_len = 4 + json_bytes.length() + payload.length()
  let out = Buffer(capacity=4 + frame_len)
  write_u32_be_buf(out, frame_len)
  write_u32_be_buf(out, json_bytes.length())
  out.write_bytesview(json_bytes[:])
  out.write_bytesview(payload)
  @stdio.stdout.write(out.to_bytes())
}

///|
async fn emit_stdio_ack(
  seq : Int64,
  ok : Bool,
  stream_id~ : UInt64? = None,
  error~ : String = "",
) -> Unit {
  let m : Map[String, Json] = Map([
    ("ev", Json::string("ack")),
    ("seq", Json::number(seq.to_double())),
    ("ok", Json::boolean(ok)),
  ])
  if stream_id is Some(sid) {
    m["stream_id"] = Json::number(sid.to_double())
  }
  if !error.is_empty() {
    m["error"] = Json::string(error)
  }
  emit_stdio_frame(m, b""[:])
}

///|
fn json_get_str(m : Map[String, Json], key : String) -> String {
  match m.get(key) {
    Some(String(s)) => s
    _ => ""
  }
}

///|
fn json_get_u64(m : Map[String, Json], key : String, def : UInt64) -> UInt64 {
  match m.get(key) {
    Some(Number(n, ..)) if !n.is_nan() && !n.is_inf() && n >= 0.0 =>
      n.to_int64().reinterpret_as_uint64()
    _ => def
  }
}

///|
fn json_get_i64(m : Map[String, Json], key : String, def : Int64) -> Int64 {
  match m.get(key) {
    Some(Number(n, ..)) if !n.is_nan() && !n.is_inf() => n.to_int64()
    _ => def
  }
}

///|
fn json_get_bool(m : Map[String, Json], key : String, def : Bool) -> Bool {
  match m.get(key) {
    Some(True) => true
    Some(False) => false
    _ => def
  }
}

///|
fn format_ns_slash(ns : @wire.TrackNamespace) -> String {
  let sb = StringBuilder(capacity=48)
  for i = 0; i < ns.parts.length(); i = i + 1 {
    if i > 0 {
      sb.write_char('/')
    }
    let seg = @utf8.decode(ns.parts[i][:]) catch { _ => "?" }
    sb.write_string(seg)
  }
  sb.to_string()
}

///|
fn full_track_key(tr : @wire.FullTrackName) -> String {
  let ns_s = format_ns_slash(tr.track_ns)
  let nm_s = @utf8.decode(tr.name[:]) catch { _ => "?" }
  "\{ns_s}/\{nm_s}"
}

///|
fn parse_cmd_track(m : Map[String, Json]) -> @wire.FullTrackName? {
  let ns_str = json_get_str(m, "ns")
  let tr_str = json_get_str(m, "track")
  if ns_str.is_empty() || tr_str.is_empty() {
    return None
  }
  guard @client.parse_track_namespace(ns_str) is Some(ns) else { return None }
  Some({ track_ns: ns, name: @utf8.encode(tr_str[:]), })
}

///|
fn parse_cmd_audio_level(m : Map[String, Json]) -> Byte? {
  let has_db = m.contains("audio_level_dbov")
  let has_vad = m.contains("voice_activity")
  if !has_db && !has_vad {
    return None
  }
  let dbov = match m.get("audio_level_dbov") {
    Some(Number(n, ..)) if !n.is_nan() && !n.is_inf() && n >= 0.0 && n <= 127.0 =>
      n.to_int() & 0x7F
    _ => 30
  }
  let vad_bit = if json_get_bool(m, "voice_activity", false) { 0x80 } else { 0 }
  Some((vad_bit | dbov).to_byte())
}

///|
fn infer_remote_sframe_identity(
  ns_s : String,
  tr_s : String,
  fallback_uid : String,
  fallback_kind : String,
) -> (String, String) {
  let mut uid = fallback_uid
  if ns_s.has_prefix("room/") {
    let segs : Array[String] = []
    for seg in ns_s.split("/") {
      if seg.length() > 0 {
        segs.push(seg.to_owned())
      }
    }
    if segs.length() >= 3 {
      uid = segs[2]
    }
  }
  let low = tr_s.to_lower()
  let kind = if low.contains("audio") || low.contains("mic") {
    "audio"
  } else if low.contains("screen") || low.contains("share") {
    "screen"
  } else if low.contains("video") || low.contains("cam") {
    "video"
  } else {
    fallback_kind
  }
  (uid, kind)
}

///|
async fn run_agent_stdio(opts : CliOpts) -> Unit {
  if opts.addr.is_empty() {
    raise Failure::Failure("--addr <host:port> is required for agent-stdio")
  }
  let sframe_opt = build_sframe_adapter(opts)
  let cfg = build_client_config(opts)
  let cli = @client.MoqtClient::connect(cfg)
  defer @async.protect_from_cancel(() => close_cli(cli))
  if !cli.wait_established(max_steps=250) {
    raise Failure::Failure("MOQT handshake failed or timed out")
  }

  emit_stdio_frame(
    Map([
      ("ev", Json::string("ready")),
      ("track_media_kind", Json::boolean(true)),
      ("addr", Json::string(opts.addr)),
      ("quic_handshake_ms", Json::number(cli.quic_handshake_ms())),
      ("moqt_setup_ms", Json::number(cli.moqt_setup_ms())),
      ("implementation", Json::string(cli.peer_implementation())),
    ]),
    b""[:],
  )

  let cmd_q : @async.Queue[(Bytes, Bytes)?] = @async.Queue(kind=Blocking(256))
  let catalog_tracks : Map[String, Bool] = Map([])
  let event_tracks : Map[String, Bool] = Map([])
  let mut cur_catalog : @msf.MsfCatalog? = None
  let mut last_catalog_loc : (UInt64, UInt64)? = None

  @async.with_task_group(group => {
    // Dedicated O(N) stdin frame reader coroutine (never wrapped in `with_timeout`).
    group.spawn_bg(no_wait=true, () => {
      let scratch = FixedArray::make(16_384, b'\x00')
      let acc_buf = Buffer(capacity=16_384)
      let mut read_pos = 0
      while true {
        let n = @stdio.stdin.read(scratch, offset=0, max_len=16_384) catch {
          _ => 0
        }
        if n <= 0 {
          ignore(cmd_q.put(None) catch { _ => () })
          break
        }
        let chunk = scratch.unsafe_reinterpret_as_bytes()[0:n]
        acc_buf.write_bytesview(chunk)
        let buf_bytes = acc_buf.to_bytes()
        let total_len = buf_bytes.length()
        let mut off = read_pos
        let mut malformed = false
        while total_len - off >= 4 {
          let flen = read_u32_be_view(buf_bytes[:], off)
          if flen < 4 || flen > max_agent_stdio_frame_bytes {
            malformed = true
            break
          }
          if total_len - off < 4 + flen {
            break
          }
          let jlen = read_u32_be_view(buf_bytes[:], off + 4)
          if jlen < 0 || 4 + jlen > flen {
            malformed = true
            break
          }
          let jstart = off + 8
          let bstart = jstart + jlen
          let bend = off + 4 + flen
          let jbytes = buf_bytes[jstart:bstart].to_owned()
          let bbytes = buf_bytes[bstart:bend].to_owned()
          cmd_q.put(Some((jbytes, bbytes))) catch {
            _ => ()
          }
          off = bend
        }
        if malformed {
          ignore(cmd_q.put(None) catch { _ => () })
          break
        }
        if off == total_len {
          acc_buf.reset()
          read_pos = 0
        } else if off >= 65_536 {
          let rem = buf_bytes[off:total_len].to_owned()
          acc_buf.reset()
          acc_buf.write_bytesview(rem[:])
          read_pos = 0
        } else {
          read_pos = off
        }
      }
    })

    let mut running = true
    let mut awaiting_host_reply = false
    while running && !cli.is_closed() {
      // 1. Drain all queued host commands without blocking UDP pumping.
      while (cmd_q.try_get() catch { _ => None }) is Some(cmd_opt) {
        guard cmd_opt is Some((jbytes, bbytes)) else {
          running = false
          break
        }
        let jtext = @utf8.decode(jbytes[:]) catch { _ => "" }
        let parsed = Some(@json.parse(jtext[:])) catch { _ => None }
        guard parsed is Some(Object(m)) else {
          emit_stdio_ack(0L, false, error="invalid command JSON object")
          continue
        }
        let seq = json_get_i64(m, "seq", 0L)
        let op = json_get_str(m, "op")
        match op {
          "close" => {
            emit_stdio_ack(seq, true)
            running = false
            break
          }
          "publish_track" =>
            match parse_cmd_track(m) {
              None => emit_stdio_ack(seq, false, error="missing valid ns/track")
              Some(tr) => {
                let track_alias = json_get_u64(m, "alias", 0UL)
                let hdr_str = json_get_str(m, "event_header")
                let kind = parse_media_kind(json_get_str(m, "media_kind"))
                if (kind is None && m.contains("media_kind")) ||
                  (!hdr_str.is_empty() && kind is Some(k) && k != Data) {
                  emit_stdio_ack(
                    seq,
                    false,
                    error="invalid media_kind for track",
                  )
                  continue
                }
                let media_kind = if hdr_str.is_empty() {
                  kind
                } else {
                  Some(@client.Data)
                }
                let props : Array[@wire.KeyValuePair] = if !hdr_str.is_empty() {
                  let hb = @utf8.encode(hdr_str[:])
                  [@msf.encode_event_timeline_header_prop(hb[:])]
                } else {
                  []
                }
                match
                  cli.publish_track_with_props(
                    tr,
                    track_alias,
                    props,
                    media_kind?,
                  ) {
                  Some(bsid) => emit_stdio_ack(seq, true, stream_id=Some(bsid))
                  None =>
                    emit_stdio_ack(seq, false, error="publish_track failed")
                }
              }
            }
          "unpublish_track" => {
            let bsid = json_get_u64(m, "stream_id", 0UL)
            let code = json_get_u64(
              m, "status_code", @wire.pub_done_track_ended,
            )
            let ok = cli.send_publish_done(bsid, status_code=code)
            ignore(cli.close_request_stream(bsid))
            emit_stdio_ack(seq, ok)
          }
          "subscribe_track" =>
            match parse_cmd_track(m) {
              None => emit_stdio_ack(seq, false, error="missing valid ns/track")
              Some(tr) => {
                let rdv = json_get_u64(m, "rdv_ms", 5000UL)
                let is_ev = json_get_bool(m, "is_event_timeline", false)
                let is_cat = json_get_bool(m, "is_catalog", false)
                let tkey = full_track_key(tr)
                if is_ev {
                  event_tracks[tkey] = true
                }
                if is_cat {
                  catalog_tracks[tkey] = true
                }
                let params : Array[@wire.MessageParam] = if rdv > 0UL {
                  [
                    {
                      ptype: @wire.param_rendezvous_timeout,
                      value: @wire.VarInt(rdv),
                    },
                  ]
                } else {
                  []
                }
                match cli.subscribe_track_with_params(tr, params) {
                  Some(bsid) => emit_stdio_ack(seq, true, stream_id=Some(bsid))
                  None =>
                    emit_stdio_ack(seq, false, error="subscribe_track failed")
                }
              }
            }
          "unsubscribe_track" => {
            let bsid = json_get_u64(m, "stream_id", 0UL)
            let ok = cli.cancel_request_stream(bsid)
            emit_stdio_ack(seq, ok)
          }
          "open_subgroup" => {
            let track_alias = json_get_u64(m, "alias", 0UL)
            let gid = json_get_u64(m, "group_id", 1UL)
            let sgid = json_get_u64(m, "subgroup_id", 0UL)
            let prio = (json_get_u64(m, "priority", 128UL) & 0xFFUL).to_byte()
            let usid = cli.open_subgroup_stream(
              track_alias,
              gid,
              subgroup_id=sgid,
              priority=prio,
            )
            emit_stdio_ack(seq, true, stream_id=Some(usid))
          }
          "send_object" | "write_subgroup_object" => {
            let writing = op == "write_subgroup_object"
            let usid = json_get_u64(m, "stream_id", 0UL)
            let track_alias = json_get_u64(m, "alias", 0UL)
            let gid = json_get_u64(m, "group_id", 1UL)
            let oid = json_get_u64(m, "object_id", 0UL)
            let media_kind = parse_media_kind(json_get_str(m, "media_kind"))
            if media_kind is None && m.contains("media_kind") {
              emit_stdio_ack(seq, false, error="invalid media_kind")
              continue
            }
            let ts_us = json_get_u64(m, "timestamp_us", 0UL)
            let is_kf = json_get_bool(m, "is_keyframe", oid == 0UL)
            let fin = json_get_bool(m, "fin", false)
            let audio_level = parse_cmd_audio_level(m)
            let props = if writing {
              cli.media_object_properties(
                ts_us,
                is_kf,
                subgroup_stream=usid,
                media_kind?,
                audio_level?,
              )
            } else {
              cli.media_object_properties(
                ts_us,
                is_kf,
                track_alias~,
                media_kind?,
                audio_level?,
              )
            }
            guard props is Some(props) else {
              emit_stdio_ack(
                seq,
                false,
                error="invalid publication or inconsistent media_kind",
              )
              continue
            }
            let enc_res : Result[Bytes, Error] = try {
              match sframe_opt {
                Some(sf) => Ok(sf.encrypt_frame(bbytes[:], gid, oid, is_kf))
                None => Ok(bbytes)
              }
            } catch {
              e => Err(e)
            }
            match enc_res {
              Err(e) =>
                emit_stdio_ack(seq, false, error="sframe encrypt failed: \{e}")
              Ok(wire_pay) if !writing => {
                cli.send_subgroup_object(
                  track_alias,
                  gid,
                  oid,
                  props[:],
                  wire_pay[:],
                )
                emit_stdio_ack(seq, true)
              }
              Ok(wire_pay) => {
                let ok = cli.write_subgroup_object(
                  usid,
                  oid,
                  props[:],
                  wire_pay[:],
                  fin~,
                )
                emit_stdio_ack(
                  seq,
                  ok,
                  error=if ok { "" } else { "write_subgroup_object failed" },
                )
              }
            }
          }
          "finish_subgroup" => {
            let usid = json_get_u64(m, "stream_id", 0UL)
            let ok = cli.finish_subgroup_stream(usid)
            emit_stdio_ack(seq, ok)
          }
          "abort_subgroup" => {
            let usid = json_get_u64(m, "stream_id", 0UL)
            let code = json_get_u64(m, "code", @wire.reset_cancelled)
            let ok = cli.abort_subgroup_stream(usid, code~)
            emit_stdio_ack(seq, ok)
          }
          "publish_event_timeline" => {
            let track_alias = json_get_u64(m, "alias", 0UL)
            let gid = json_get_u64(m, "group_id", 1UL)
            let oid = json_get_u64(m, "object_id", 0UL)
            let gz = json_get_bool(m, "gzip", false)
            let recs_json_str = match m.get("records") {
              Some(arr_j) => arr_j.stringify()
              None => @utf8.decode(bbytes[:]) catch { _ => "[]" }
            }
            let recs_opt = Some(@msf.decode_event_timeline(recs_json_str)) catch {
              _ => None
            }
            match recs_opt {
              None =>
                emit_stdio_ack(
                  seq,
                  false,
                  error="invalid eventtimeline records",
                )
              Some(recs) => {
                // The timeline encoder supplies its own properties. Use the
                // same publication binding as the other object commands.
                guard cli.media_object_properties(
                    0UL,
                    true,
                    track_alias~,
                    media_kind=Data,
                  )
                  is Some(_) else {
                  emit_stdio_ack(
                    seq,
                    false,
                    error="invalid event timeline media_kind",
                  )
                  continue
                }
                let pay = @msf.encode_event_timeline_bytes(recs, gzip=gz)
                let props = if gz {
                  @msf.encode_compression_property(@msf.msf_compression_gzip) catch {
                    _ => b""
                  }
                } else {
                  b""
                }
                cli.send_subgroup_object(
                  track_alias,
                  gid,
                  oid,
                  props[:],
                  pay[:],
                )
                emit_stdio_ack(seq, true)
              }
            }
          }
          _ => emit_stdio_ack(seq, false, error="unknown op: \{op}")
        }
      }
      if !running {
        break
      }

      // A media or timeline event can trigger an immediate host command
      // (e.g. abort the current utterance). Give stdin a shorter turn after
      // dispatch, then restore the usual idle interval.
      cli.pump_once(wait_ms=if awaiting_host_reply { 1 } else { 4 })
      awaiting_host_reply = false

      // 3. Emit received objects (Catalog, EventTimeline, or Media/Data frames).
      for obj in cli.take_received_objects() {
        awaiting_host_reply = true
        let (ns_s, tr_s, tkey) = match obj.track {
          Some(t) =>
            (
              format_ns_slash(t.track_ns),
              @utf8.decode(t.name[:]) catch {
                _ => ""
              },
              full_track_key(t),
            )
          None => ("", "", "")
        }
        let comp = @msf.compression_from_properties(obj.properties[:]) catch {
          _ => @msf.msf_compression_none
        }
        if catalog_tracks.contains(tkey) {
          if (Some(@msf.decode_catalog_bytes(obj.payload[:], compression=comp)) catch {
              _ => None
            })
            is Some(doc) {
            let next_cat_opt : @msf.MsfCatalog? = match doc {
              @msf.Independent(c) =>
                if last_catalog_loc is Some((prev_g, prev_o)) &&
                  (
                    obj.group_id < prev_g ||
                    (obj.group_id == prev_g && obj.object_id <= prev_o)
                  ) {
                  None
                } else {
                  Some(c)
                }
              @msf.Delta(d) =>
                if cur_catalog is Some(prev) &&
                  last_catalog_loc is Some((prev_g, prev_o)) &&
                  obj.group_id == prev_g &&
                  obj.object_id == prev_o + 1UL {
                  Some(@msf.apply_delta(prev, d, catalog_ns=ns_s)) catch {
                    _ => None
                  }
                } else {
                  None
                }
            }
            if next_cat_opt is Some(cat) {
              cur_catalog = Some(cat)
              last_catalog_loc = Some((obj.group_id, obj.object_id))
              let tracks_j : Array[Json] = []
              for item in cat.tracks() {
                if item.get_string("packaging") is Some("eventtimeline") &&
                  obj.track is Some(cat_tr) {
                  if (Some(item.to_wire_track(cat_tr.track_ns)) catch {
                      _ => None
                    })
                    is Some(ev_wtr) {
                    event_tracks[full_track_key(ev_wtr)] = true
                  }
                }
                tracks_j.push(Json::object(item.fields()))
              }
              emit_stdio_frame(
                Map([
                  ("ev", Json::string("rx_catalog")),
                  ("ns", Json::string(ns_s)),
                  ("track", Json::string(tr_s)),
                  ("group_id", Json::number(obj.group_id.to_double())),
                  ("object_id", Json::number(obj.object_id.to_double())),
                  ("tracks", Json::array(tracks_j)),
                ]),
                b""[:],
              )
            }
          }
        } else if event_tracks.contains(tkey) {
          if (Some(
              @msf.decode_event_timeline_bytes(obj.payload[:], compression=comp),
            ) catch {
              _ => None
            })
            is Some(recs) {
            let recs_parsed = @json.parse(@msf.encode_event_timeline(recs)[:]) catch {
              _ => Json::array([])
            }
            emit_stdio_frame(
              Map([
                ("ev", Json::string("rx_event_timeline")),
                ("ns", Json::string(ns_s)),
                ("track", Json::string(tr_s)),
                ("group_id", Json::number(obj.group_id.to_double())),
                ("object_id", Json::number(obj.object_id.to_double())),
                ("records", recs_parsed),
              ]),
              b""[:],
            )
          }
        } else {
          let meta = @loc.parse_loc_properties(obj.properties[:]) catch {
            _ => @loc.LocFastMeta::empty()
          }
          let is_kf = is_object_keyframe(obj)
          let plain_opt : Bytes? = match sframe_opt {
            Some(sf) => {
              let (rem_uid, rem_kind) = infer_remote_sframe_identity(
                ns_s,
                tr_s,
                opts.sframe_publisher,
                opts.media_kind.as_str(),
              )
              Some(
                sf.decrypt_frame_for(
                  obj.payload[:],
                  rem_uid,
                  rem_kind,
                  obj.group_id,
                  obj.object_id,
                  is_kf,
                  now_ms=(@async.now() & 0x7FFF_FFFF_FFFF_FFFFL).reinterpret_as_uint64(),
                ),
              ) catch {
                _ => None
              }
            }
            None => Some(obj.payload)
          }
          if plain_opt is Some(plain) {
            let ts_us = meta.timestamp_us().unwrap_or(0UL)
            let hdr_m : Map[String, Json] = Map([
              ("ev", Json::string("rx_object")),
              ("ns", Json::string(ns_s)),
              ("track", Json::string(tr_s)),
              ("track_alias", Json::number(obj.track_alias.to_double())),
              ("group_id", Json::number(obj.group_id.to_double())),
              ("subgroup_id", Json::number(obj.subgroup_id.to_double())),
              ("object_id", Json::number(obj.object_id.to_double())),
              ("timestamp_us", Json::number(ts_us.to_double())),
              ("is_keyframe", Json::boolean(is_kf)),
            ])
            if meta.has_audio_level() {
              hdr_m["audio_level_dbov"] = Json::number(
                meta.audio_level_dbov().to_int().to_double(),
              )
              hdr_m["voice_activity"] = Json::boolean(meta.voice_activity())
            }
            emit_stdio_frame(hdr_m, plain[:])
          }
        }
      }

      // 4. Emit received Subgroup RESET_STREAM notifications (Barge-In / interruption).
      for rst in cli.take_subgroup_resets() {
        let (ns_s, tr_s) = match rst.track {
          Some(t) =>
            (
              format_ns_slash(t.track_ns),
              @utf8.decode(t.name[:]) catch {
                _ => ""
              },
            )
          None => ("", "")
        }
        emit_stdio_frame(
          Map([
            ("ev", Json::string("rx_subgroup_reset")),
            ("ns", Json::string(ns_s)),
            ("track", Json::string(tr_s)),
            ("track_alias", Json::number(rst.track_alias.to_double())),
            ("group_id", Json::number(rst.group_id.to_double())),
            ("subgroup_id", Json::number(rst.subgroup_id.to_double())),
            ("code", Json::number(rst.code.to_double())),
          ]),
          b""[:],
        )
      }
    }
  })
}
