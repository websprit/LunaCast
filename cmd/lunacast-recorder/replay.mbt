///|
/// VOD / DVR Replay Publisher (`cmd/lunacast-recorder/replay.mbt`):
/// Reads a `.moqa` archive + MSF `mediatimeline`, publishes a standard VOD MSF Catalog
/// (`isLive: false`, `isComplete: true`), `mediatimeline` track, and all archived tracks onto a
/// MOQT Relay, and serves arbitrary `FETCH` queries + `--from-ms` time-seek replay!

///|
fn split_track_key(tk : String) -> (String, String) {
  let mut slash = -1
  for i = tk.length() - 1; i >= 0; i = i - 1 {
    if tk.code_unit_at(i).to_int() == 47 {
      slash = i
      break
    }
  }
  if slash <= 0 || slash + 1 >= tk.length() {
    ("vod", safe_filename_part(tk))
  } else {
    (tk[:slash].to_owned(), tk[slash + 1:].to_owned())
  }
}

///|
async fn run_replay(o : RecOpts) -> Unit {
  if o.input_path.is_empty() {
    raise Failure::Failure("replay requires --input <archive.moqa>")
  }
  let all_records = @archive.read_moqa_file(o.input_path)
  if all_records.is_empty() {
    raise Failure::Failure("MOQA archive contains 0 records")
  }

  // Load `.mediatimeline.json` if present alongside `.moqa`, otherwise synthesize one from records.
  let tl_path = "\{o.input_path}.mediatimeline.json"
  let timeline : @msf.MediaTimeline = @archive.read_media_timeline_file(tl_path) catch {
    _ => {
      let entries : Array[@msf.MediaTimelineEntry] = []
      let mut prev_g = 0UL
      let mut has_prev = false
      let base_ms = all_records[0].arrival_ms
      for r in all_records {
        if !has_prev || r.group_id > prev_g {
          has_prev = true
          prev_g = r.group_id
          let pts = if r.arrival_ms >= base_ms {
            (r.arrival_ms - base_ms).reinterpret_as_int64()
          } else {
            0L
          }
          entries.push({
            media_pts_ms: pts,
            group_id: r.group_id,
            object_id: r.object_id,
            wallclock_ms: r.arrival_ms.reinterpret_as_int64(),
          })
        }
      }
      @msf.Explicit(entries)
    }
  }

  let start_group : UInt64 = if o.from_ms > 0L {
    match timeline.seek_by_media_time_ms(o.from_ms) {
      Some(e) => e.group_id
      None => 0UL
    }
  } else {
    0UL
  }
  let replay_records = @archive.filter_moqa_records_from_group(
    all_records,
    start_group~,
  )

  let cfg = build_rec_client_config(o)
  let cli = @client.MoqtClient::connect(cfg)
  defer cli.close()
  if !cli.wait_established(max_steps=250) {
    raise Failure::Failure("MOQT handshake failed")
  }

  // Discover distinct archived tracks and bind track aliases.
  let track_order : Array[String] = []
  let track_aliases : Map[String, UInt64] = Map([])
  let wire_tracks : Map[String, @wire.FullTrackName] = Map([])
  let mut next_alias = 10UL

  let replay_ns_override = if !o.ns.is_empty() {
    match @client.parse_track_namespace(o.ns) {
      Some(ns) => Some(ns)
      None => raise Failure::Failure("invalid --ns '\{o.ns}'")
    }
  } else {
    None
  }

  let used_wire_names : Map[String, Int32] = Map([])
  for r in all_records {
    if !track_aliases.contains(r.track_key) {
      track_order.push(r.track_key)
      let al = next_alias
      next_alias += 1UL
      track_aliases[r.track_key] = al
      let (orig_ns_s, orig_name) = split_track_key(r.track_key)
      let wns = match replay_ns_override {
        Some(ns) => ns
        None =>
          @client.parse_track_namespace(orig_ns_s).unwrap_or({
            parts: [b"vod"],
          })
      }
      // Disambiguate colliding track names when `--ns` collapses multiple publisher namespaces.
      let base_key = "\{format_track_key_str({ track_ns: wns, name: @utf8.encode(orig_name[:]) })}"
      let dup_cnt = used_wire_names.get(base_key).unwrap_or(0)
      used_wire_names[base_key] = dup_cnt + 1
      let final_name = if dup_cnt == 0 {
        orig_name
      } else {
        "\{orig_name}_\{dup_cnt + 1}"
      }
      let wtr : @wire.FullTrackName = {
        track_ns: wns,
        name: @utf8.encode(final_name[:]),
      }
      wire_tracks[r.track_key] = wtr
    }
  }

  let root_ns : @wire.TrackNamespace = match replay_ns_override {
    Some(ns) => ns
    None =>
      if !track_order.is_empty() {
        wire_tracks.get(track_order[0]).unwrap().track_ns
      } else {
        { parts: [b"vod"], }
      }
  }
  let root_ns_str = {
    let sb = StringBuilder(capacity=32)
    for i = 0; i < root_ns.parts.length(); i = i + 1 {
      if i > 0 {
        sb.write_char('/')
      }
      sb.write_string(@utf8.decode(root_ns.parts[i][:]) catch { _ => "vod" })
    }
    sb.to_string()
  }

  // Publish VOD `catalog` (alias 1) and `mediatimeline` (alias 2).
  let cat_tr : @wire.FullTrackName = { track_ns: root_ns, name: b"catalog", }
  let mtl_tr : @wire.FullTrackName = {
    track_ns: root_ns,
    name: b"mediatimeline",
  }
  let dvr_props : Array[@wire.KeyValuePair] = [
    @wire.KeyValuePair::IntPair(@wire.prop_max_cache_duration, 600_000UL),
  ]
  let pub_sids : Array[UInt64] = []
  if cli.publish_track_with_props(cat_tr, 1UL, dvr_props) is Some(sid) {
    pub_sids.push(sid)
  }
  if cli.publish_track_with_props(mtl_tr, 2UL, dvr_props) is Some(sid) {
    pub_sids.push(sid)
  }

  let msf_tracks : Array[@msf.MsfTrack] = []
  let dep_names : Array[Json] = []
  for tk in track_order {
    let wtr = wire_tracks.get(tk).unwrap()
    let al = track_aliases.get(tk).unwrap()
    if cli.publish_track_with_props(wtr, al, dvr_props) is Some(sid) {
      pub_sids.push(sid)
    }
    let tr_name = @utf8.decode(wtr.name[:]) catch { _ => "track" }
    dep_names.push(Json::string(tr_name))
    let low = tr_name.to_lower()
    let is_aud = low.contains("audio") || low.contains("mic")
    let fields : Map[String, Json] = Map([
      ("name", Json::string(tr_name)),
      ("namespace", Json::string(root_ns_str)),
      ("packaging", Json::string("loc")),
      ("isLive", Json::boolean(false)),
      ("role", Json::string(if is_aud { "audio" } else { "video" })),
      ("codec", Json::string(if is_aud { "opus" } else { "avc1.42e01e" })),
      ("bitrate", Json::number(if is_aud { 48000.0 } else { 1200000.0 })),
    ])
    if is_aud {
      fields["samplerate"] = Json::number(48000.0)
      fields["channelConfig"] = Json::string("1")
    } else {
      fields["framerate"] = Json::number(30.0)
    }
    if (Some(@msf.MsfTrack::from_fields(fields)) catch { _ => None })
      is Some(mt) {
      msf_tracks.push(mt)
    }
  }
  if (Some(
      @msf.MsfTrack::from_fields(
        Map([
          ("name", Json::string("mediatimeline")),
          ("namespace", Json::string(root_ns_str)),
          ("packaging", Json::string("mediatimeline")),
          ("isLive", Json::boolean(false)),
          ("role", Json::string("mediatimeline")),
          ("depends", Json::array(dep_names)),
        ]),
      ),
    ) catch {
      _ => None
    })
    is Some(mtl_meta) {
    msf_tracks.push(mtl_meta)
  }

  let vod_cat = @msf.MsfCatalog::new(msf_tracks, is_complete=true)
  let cat_bytes = @msf.encode_catalog_bytes(Independent(vod_cat))
  let mtl_bytes = @msf.encode_media_timeline_bytes(timeline)

  // Register FETCH responder so subscribers can FETCH catalog, mediatimeline, or any media track!
  cli.set_fetch_responder(fn(req_tr, _rid) {
    if req_tr == cat_tr {
      return [(1UL, 0UL, cat_bytes)]
    }
    if req_tr == mtl_tr {
      return [(1UL, 0UL, mtl_bytes)]
    }
    let out : Array[(UInt64, UInt64, Bytes)] = []
    for r in all_records {
      if wire_tracks.get(r.track_key) == Some(req_tr) {
        out.push((r.group_id, r.object_id, r.payload))
      }
    }
    out
  })

  // Wait for PUBLISH REQUEST_OKs before publishing objects.
  for _i = 0; _i < 100 && cli.pub_ok_count() < pub_sids.length(); _i = _i + 1 {
    cli.pump_once(wait_ms=10)
  }

  // Publish VOD catalog + mediatimeline objects (so Relay caches them for direct FETCH too!).
  cli.send_subgroup_object(1UL, 1UL, 0UL, b""[:], cat_bytes[:])
  cli.send_subgroup_object(2UL, 1UL, 0UL, b""[:], mtl_bytes[:])
  for _p = 0; _p < 8; _p = _p + 1 {
    cli.pump_once(wait_ms=5)
  }

  // Stream all archived objects from `start_group` onward.
  for r in replay_records {
    if track_aliases.get(r.track_key) is Some(al) {
      guard cli.wait_publish_slot(r.payload.length()) else {
        raise Failure::Failure(
          "replay closed or stalled awaiting stream credit",
        )
      }
      cli.send_subgroup_object(
        al,
        r.group_id,
        r.object_id,
        r.properties[:],
        r.payload[:],
      )
      cli.pump_once(wait_ms=3)
    }
  }

  // Hold session open so subscribers & FETCH clients finish draining.
  guard cli.wait_publish_drained(hold_ms=o.hold_ms) else {
    raise Failure::Failure("replay closed or timed out draining media")
  }
  for sid in pub_sids {
    ignore(cli.send_publish_done(sid))
  }
  for _f = 0; _f < 8; _f = _f + 1 {
    cli.pump_once(wait_ms=5)
  }
  cli.close_graceful()
  let summary : Json = {
    "ok": Json::boolean(true),
    "replayed_objects": Json::number(replay_records.length().to_double()),
    "start_group": Json::number(start_group.to_double()),
    "tracks": Json::number(track_order.length().to_double()),
  }
  @stdio.stdout.write("\{summary.stringify()}\n")
}
