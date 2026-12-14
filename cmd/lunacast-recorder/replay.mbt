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

  // A mixed v1 sidecar contains no track IDs. Use its object records to
  // reconstruct each track's index, with one shared recording time origin.
  let timelines = @archive.moqa_track_timelines(all_records)
  if timelines.length() == 1 {
    let path = "\{o.input_path}.mediatimeline.json"
    if (Some(@archive.read_media_timeline_file(path)) catch { _ => None })
      is Some(tl) {
      timelines[all_records[0].track_key] = tl
    }
  }
  let starts : Map[String, UInt64] = Map([])
  for key, timeline in timelines {
    starts[key] = if o.from_ms > 0L &&
      timeline.seek_by_media_time_ms(o.from_ms) is Some(e) {
      e.group_id
    } else {
      0UL
    }
  }
  let replay_records = all_records.filter(r => r.group_id >= starts[r.track_key])
  let start_group = starts[all_records[0].track_key]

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
      let base = if orig_name == "catalog" ||
        orig_name == "mediatimeline" ||
        orig_name.has_prefix("mediatimeline-") {
        "media-\{orig_name}"
      } else {
        orig_name
      }
      let mut suffix = 1
      let mut candidate : @wire.FullTrackName = {
        track_ns: wns,
        name: @utf8.encode(base[:]),
      }
      while used_wire_names.contains(format_track_key_str(candidate)) {
        suffix += 1
        candidate = { ..candidate, name: @utf8.encode("\{base}_\{suffix}"[:]), }
      }
      used_wire_names[format_track_key_str(candidate)] = suffix
      wire_tracks[r.track_key] = candidate
    }
  }

  let groups : Map[String, Array[String]] = Map([])
  let sources : Map[String, Array[@client.FetchObject]] = Map([])
  let dvr_props : Array[@wire.KeyValuePair] = [
    @wire.IntPair(@wire.prop_max_cache_duration, 600_000UL),
  ]
  let pub_sids : Array[UInt64] = []
  let publish = fn(track : @wire.FullTrackName, track_alias : UInt64) raise {
    guard cli.publish_track_with_props(track, track_alias, dvr_props)
      is Some(sid) else {
      raise Failure::Failure("cannot publish \{format_track_key_str(track)}")
    }
    pub_sids.push(sid)
  }
  for tk in track_order {
    let tr = wire_tracks[tk]
    let (ns, _) = split_track_key(format_track_key_str(tr))
    let keys = groups.get(ns).unwrap_or([])
    keys.push(tk)
    groups[ns] = keys
    sources[format_track_key_str(tr)] = []
    publish(tr, track_aliases[tk])
  }
  // Index historical objects once. FETCH can reach earlier groups even when
  // the live replay was started in the middle of the recording.
  let by_key : Map[String, Array[@client.FetchObject]] = Map([])
  for key, tr in wire_tracks {
    by_key[key] = sources[format_track_key_str(tr)]
  }
  for r in all_records {
    by_key[r.track_key].push({
      group_id: r.group_id,
      subgroup_id: r.subgroup_id,
      object_id: r.object_id,
      properties: r.properties,
      payload: r.payload,
    })
  }
  let metadata : Array[(UInt64, Bytes)] = []
  let register_metadata = fn(tr : @wire.FullTrackName, bytes : Bytes) raise {
    let track_alias = next_alias
    next_alias += 1UL
    publish(tr, track_alias)
    metadata.push((track_alias, bytes))
    sources[format_track_key_str(tr)] = [
      {
        group_id: 1UL,
        subgroup_id: 0UL,
        object_id: 0UL,
        properties: b"",
        payload: bytes,
      },
    ]
  }
  for ns, keys in groups {
    let root_ns = wire_tracks[keys[0]].track_ns
    let tracks : Array[@msf.MsfTrack] = []
    for index, key in keys {
      let tr = wire_tracks[key]
      let name = @utf8.decode(tr.name[:])
      let low = name.to_lower()
      let is_audio = low.contains("audio") || low.contains("mic")
      let media = if is_audio {
        @msf.MsfTrack::audio(
          name,
          codec="opus",
          bitrate=48000L,
          samplerate=48000L,
          channel_config="1",
          track_ns=ns,
          is_live=false,
        )
      } else {
        @msf.MsfTrack::video(
          name,
          codec="avc1.42e01e",
          bitrate=1200000L,
          framerate=30.0,
          track_ns=ns,
          is_live=false,
        )
      }
      tracks.push(media)
      // Leave the default name available to legacy single-track clients.
      let tl_name = if index == 0 {
        "mediatimeline"
      } else {
        "mediatimeline-\{index+1}"
      }
      tracks.push(
        @msf.MsfTrack::from_fields({
          "name": Json::string(tl_name),
          "namespace": Json::string(ns),
          "packaging": Json::string("mediatimeline"),
          "isLive": Json::boolean(false),
          "role": Json::string("mediatimeline"),
          "depends": Json::array([Json::string(name)]),
        }),
      )
      register_metadata(
        { track_ns: root_ns, name: @utf8.encode(tl_name[:]), },
        @msf.encode_media_timeline_bytes(timelines[key]),
      )
    }
    let catalog = @msf.MsfCatalog::new(tracks, is_complete=true)
    register_metadata(
      { track_ns: root_ns, name: b"catalog", },
      @msf.encode_catalog_bytes(Independent(catalog)),
    )
  }
  cli.set_fetch_object_responder((tr, _, _) => {
    sources.get(format_track_key_str(tr)).unwrap_or([])
  })

  for _i = 0; _i < 100 && cli.pub_ok_count() < pub_sids.length(); _i = _i + 1 {
    cli.pump_once(wait_ms=10)
  }
  if cli.pub_ok_count() != pub_sids.length() {
    raise Failure::Failure("replay publications were not accepted")
  }
  for (track_alias, data) in metadata {
    cli.send_subgroup_object(track_alias, 1UL, 0UL, b""[:], data[:])
  }
  for _p = 0; _p < 8; _p = _p + 1 {
    cli.pump_once(wait_ms=5)
  }

  // Each track starts at its own group for this media time.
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
        subgroup_id=r.subgroup_id,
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
