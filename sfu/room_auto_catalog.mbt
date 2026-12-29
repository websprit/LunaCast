///|
/// Auto-register a live MOQT `PUBLISH` track (`room/<room_id>/<uid>/<track_name>`) into the room's
/// MSF `CatalogAggregator` if not already declared, returning the synthesized catalog update.
pub fn RoomManager::auto_register_published_track(
  self : RoomManager,
  room_id : String,
  uid : String,
  track_name : String,
  caps : ParticipantCapabilities,
  now_ms : UInt64,
  token_generation~ : Int64 = 1L,
) -> CatalogPublishUpdate? {
  if room_id.is_empty() || uid.is_empty() || track_name.is_empty() {
    return None
  }
  let low = track_name.to_lower()
  if caps.hidden || (low == "e2ee-ctrl" && !caps.is_admin) {
    return None
  }
  let previous = if self.rooms.get(room_id) is Some(r) &&
    r.participants.get(uid) is Some(part) {
    part.tracks
  } else {
    []
  }
  for existing in previous {
    if existing.name() == track_name {
      // An overlapping publication can carry fresher claims.
      if source_allowed(caps, existing) {
        ignore(
          self.join_participant(room_id, uid, caps~, token_generation~, now_ms~),
        )
      }
      return None
    }
  }
  let ns_str = "room/\{room_id}/\{uid}"
  let is_sframe = is_sframe_track_name(low)
  let enc_scheme : String? = if is_sframe {
    Some(@msf.msf_encryption_sframe)
  } else {
    None
  }
  let enc_suite : String? = if is_sframe {
    Some("AES_128_GCM_SHA256_128")
  } else {
    None
  }
  let is_event_tl = @relay.is_event_timeline_name(string_to_utf8(track_name))
  let is_audio = !is_event_tl && classify_track_source_role(low) == "microphone"
  let new_mt = if is_event_tl {
    let ev_type = if low == "e2ee-ctrl" {
      "lunacast.e2ee.epoch.v1"
    } else {
      "com.lunacast.events.v1"
    }
    let ev_fields : Map[String, Json] = Map([
      ("name", Json::string(track_name)),
      ("namespace", Json::string(ns_str)),
      ("packaging", Json::string("eventtimeline")),
      ("isLive", Json::boolean(true)),
      ("role", Json::string("eventtimeline")),
      ("eventType", Json::string(ev_type)),
    ])
    if enc_scheme is Some(es) {
      ev_fields["encryptionScheme"] = Json::string(es)
    }
    if enc_suite is Some(cs) {
      ev_fields["cipherSuite"] = Json::string(cs)
    }
    @msf.MsfTrack::from_fields(ev_fields) catch {
      _ => return None
    }
  } else if is_audio {
    let is_stereo = low.contains("stereo") || low.contains("2ch")
    @msf.MsfTrack::audio(
      track_name,
      codec="opus",
      bitrate=if is_stereo { 64_000L } else { 48_000L },
      samplerate=48_000L,
      channel_config=if is_stereo { "2" } else { "1" },
      track_ns=ns_str,
      render_group=1L,
      encryption_scheme?=enc_scheme,
      cipher_suite?=enc_suite,
    ) catch {
      _ => return None
    }
  } else {
    let (br, w, h, alt_id) = infer_simulcast_video_profile(track_name)
    let vid_codec = if low.contains("h265") || low.contains("hevc") {
      "hev1.1.6.L120.B0"
    } else if w >= 1920L || h >= 1080L {
      "avc1.420028"
    } else {
      "avc1.42001f"
    }
    @msf.MsfTrack::video(
      track_name,
      codec=vid_codec,
      bitrate=br,
      framerate=24.0,
      track_ns=ns_str,
      width=w,
      height=h,
      render_group=1L,
      alt_group=alt_id,
      encryption_scheme?=enc_scheme,
      cipher_suite?=enc_suite,
    ) catch {
      _ => return None
    }
  }
  let next_tracks = previous.copy()
  next_tracks.push(new_mt)
  match
    self.join_with_tracks(
      room_id,
      uid,
      next_tracks,
      caps~,
      token_generation~,
      now_ms~,
    ) {
    Ok(upd_opt) => upd_opt
    Err(_) => None
  }
}

///|
/// Remove an unpublished track from `uid`'s MSF catalog tracks (cleaning up the participant if empty).
pub fn RoomManager::auto_unregister_published_track(
  self : RoomManager,
  room_id : String,
  uid : String,
  track_name : String,
  now_ms : UInt64,
) -> CatalogPublishUpdate? {
  guard self.rooms.get(room_id) is Some(r) else { return None }
  guard r.participants.get(uid) is Some(part) else { return None }
  let next_tracks : Array[@msf.MsfTrack] = []
  let mut removed = false
  for tr in part.tracks {
    if tr.name() == track_name {
      removed = true
    } else {
      next_tracks.push(tr)
    }
  }
  if !removed {
    return None
  }
  if next_tracks.is_empty() {
    self.remove_participant(room_id, uid, now_ms)
  } else {
    match self.upsert_participant_tracks(room_id, uid, next_tracks, now_ms) {
      Ok(upd_opt) => upd_opt
      Err(_) => None
    }
  }
}

///|
let recorder_marker_publisher = "__lunacast_recorder__"

///|
/// Synchronize the room-wide MSF Catalog compliance recording indicator track
/// (`lunacast/v1/room/<room_id>` / `"recording-status"`, `eventType = "com.lunacast.recording.active.v1"`)
/// whenever `has_active_recorder(room_id)` changes, returning `Some(CatalogPublishUpdate)` if mutated.
pub fn RoomManager::sync_recorder_catalog_marker(
  self : RoomManager,
  room_id : String,
  now_ms : UInt64,
) -> CatalogPublishUpdate? {
  guard self.rooms.get(room_id) is Some(r) else { return None }
  let active = self.has_active_recorder(room_id)
  let tracks : Array[@msf.MsfTrack] = if active {
    let fields : Map[String, Json] = Map([
      ("name", Json::string("recording-status")),
      ("namespace", Json::string("lunacast/v1/room/\{room_id}")),
      ("packaging", Json::string("eventtimeline")),
      ("isLive", Json::boolean(true)),
      ("role", Json::string("eventtimeline")),
      ("eventType", Json::string("com.lunacast.recording.active.v1")),
    ])
    match (Some(@msf.MsfTrack::from_fields(fields)) catch { _ => None }) {
      Some(t) => [t]
      None => []
    }
  } else {
    []
  }
  let delta_opt = r.aggregator.upsert_publisher(
    recorder_marker_publisher,
    tracks,
    now_ms.reinterpret_as_int64(),
  ) catch {
    _ => return None
  }
  match delta_opt {
    None => None
    Some(delta) => {
      let snap = r.aggregator.snapshot(now_ms.reinterpret_as_int64()) catch {
        _ => return None
      }
      r.catalog_group_seq += 1UL
      if r.catalog_group_seq > self.catalog_seq_floor {
        self.catalog_seq_floor = r.catalog_group_seq
      }
      Some({
        room_id,
        catalog_track: r.catalog_track,
        group_id: r.catalog_group_seq,
        snapshot_json: @msf.encode_catalog_bytes(Independent(snap)),
        delta_json: Some(@msf.encode_catalog_bytes(Delta(delta))),
      })
    }
  }
}

///|
/// Resolve MSF `altGroup` Simulcast renditions for `uid` in `room_id` matching `track_name`,
/// returning `(alt_group_key, sorted_layers_low_to_high)` when declared in the room catalog.
pub fn RoomManager::resolve_alt_group_layers(
  self : RoomManager,
  room_id : String,
  uid : String,
  track_name : String,
) -> (String, Array[SimulcastLayer])? {
  guard self.rooms.get(room_id) is Some(r) else { return None }
  guard r.participants.get(uid) is Some(part) else { return None }
  let default_ns : @wire.TrackNamespace = {
    parts: [b"room", string_to_utf8(room_id), string_to_utf8(uid)],
  }
  let mut target_alt : Int64? = None
  let mut target_family = codec_family_tag(track_name)
  let mut target_enc_scheme : String? = None
  let mut target_cipher_suite : String? = None
  let target_is_sframe = is_sframe_track_name(track_name)
  for tr in part.tracks {
    if tr.name() == track_name {
      if tr.get_number("altGroup") is Some(ag_num) {
        target_alt = Some(ag_num.to_int64())
      }
      if tr.get_string("codec") is Some(c) {
        target_family = codec_family_tag(c)
      }
      target_enc_scheme = tr.get_string("encryptionScheme")
      target_cipher_suite = tr.get_string("cipherSuite")
      break
    }
  }
  guard target_alt is Some(alt_id) else { return None }
  let cands : Array[SimulcastLayer] = []
  for tr in part.tracks {
    if tr.get_number("altGroup") is Some(ag_num) && ag_num.to_int64() == alt_id {
      let cand_family = match tr.get_string("codec") {
        Some(c) => codec_family_tag(c)
        None => codec_family_tag(tr.name())
      }
      if cand_family != target_family ||
        is_sframe_track_name(tr.name()) != target_is_sframe ||
        tr.get_string("encryptionScheme") != target_enc_scheme ||
        tr.get_string("cipherSuite") != target_cipher_suite {
        continue
      }
      guard (Some(tr.to_wire_track(default_ns)) catch { _ => None }) is Some(ft) else {
        continue
      }
      // Enforce same-namespace confinement: ignore cross-namespace tracks inside altGroup ladders.
      if ft.track_ns != default_ns {
        continue
      }
      let (fallback_br, _, _, _) = infer_simulcast_video_profile(tr.name())
      let br = match tr.get_number("bitrate") {
        Some(b) if b > 0.0 => b.to_int64()
        _ => fallback_br
      }
      cands.push({
        layer_id: tr.name(),
        track: ft,
        bitrate_bps: br,
        max_tid: b'\x07',
      })
    }
  }
  if cands.length() < 2 {
    return None
  }
  // Sort renditions strictly ascending by `bitrate_bps` (`low -> mid -> high`).
  for i = 1; i < cands.length(); i = i + 1 {
    let cur = cands[i]
    let mut j = i - 1
    while j >= 0 && cands[j].bitrate_bps > cur.bitrate_bps {
      cands[j + 1] = cands[j]
      j -= 1
    }
    cands[j + 1] = cur
  }
  Some(("room/\{room_id}/\{uid}#alt\{alt_id}", cands))
}
