///|
/// SFU Room Governance, MSF Catalog Auto-Aggregation & Webhook Event Engine (`sfu`):
/// - Manages rooms, participant capabilities (`can_publish_sources`, `hidden`, `recorder`),
///   and muted track states
/// - Automatically synthesizes room-wide MSF Catalog snapshots & minimal deltas via
///   `@msf.CatalogAggregator` for the virtual system track `lunacast/v1/room/<id>/catalog`
/// - Enforces strict privacy redlines on Room Admin APIs:
///   * Remote `Kick` removes participant tracks + bumps `min_generation` for instant JWT revocation
///   * Remote `Mute` is strictly ONE-WAY (`allow_remote_unmute = false` by default)
/// - Emits bounded structured `WebhookEvent`s ready for asynchronous HTTP delivery

///|
let max_queued_webhooks : Int32 = 1_024

///|
#derive(Eq, Debug)
pub(all) struct ParticipantCapabilities {
  /// Allowed publish sources (e.g. `["camera", "microphone", "screen"]`); empty = unrestricted.
  can_publish_sources : Array[String]
  /// Hidden observers subscribe silently and are omitted from room rosters & participant events.
  hidden : Bool
  /// Marks recording/egress bots for room-wide compliance visibility (`has_active_recorder`).
  recorder : Bool
  is_admin : Bool
}

///|
pub fn ParticipantCapabilities::standard() -> ParticipantCapabilities {
  { can_publish_sources: [], hidden: false, recorder: false, is_admin: false, }
}

///|
#derive(Eq, Debug)
pub(all) struct RoomParticipant {
  uid : String
  joined_ms : UInt64
  token_generation : Int64
  caps : ParticipantCapabilities
  tracks : Array[@msf.MsfTrack]
  muted_tracks : Array[String]
}

///|
#derive(Eq, Debug)
pub(all) struct CatalogPublishUpdate {
  room_id : String
  catalog_track : @wire.FullTrackName
  group_id : UInt64
  snapshot_json : Bytes
  delta_json : Bytes?
}

///|
#derive(Eq, Debug)
pub(all) struct WebhookEvent {
  event_type : String
  room_id : String
  participant_id : String
  detail : String
  timestamp_ms : UInt64
  webhook_url : String
}

///|
pub fn WebhookEvent::to_json(self : WebhookEvent) -> Json {
  {
    "event": Json::string(self.event_type),
    "room_id": Json::string(self.room_id),
    "participant_id": Json::string(self.participant_id),
    "detail": Json::string(self.detail),
    "timestamp_ms": Json::number(self.timestamp_ms.to_double()),
  }
}

///|
#derive(Eq, Debug)
pub(all) struct KickResult {
  room_id : String
  uid : String
  revoke_below_gen : Int64
  catalog_update : CatalogPublishUpdate?
}

///|
priv struct RoomState {
  room_id : String
  catalog_track : @wire.FullTrackName
  aggregator : @msf.CatalogAggregator
  participants : Map[String, RoomParticipant]
  mut catalog_group_seq : UInt64
  mut webhook_url : String
}

///|
pub struct RoomManager {
  priv rooms : Map[String, RoomState]
  priv webhooks : Array[WebhookEvent]
  /// Monotonic catalog `group_id` floor across room destroy/recreate cycles so returning or
  /// lingering subscribers never see a regressed `(group_id, object_id)` on the same room catalog.
  priv mut catalog_seq_floor : UInt64
}

///|
pub fn RoomManager::new(initial_seq_floor~ : UInt64 = 0UL) -> RoomManager {
  { rooms: Map([]), webhooks: [], catalog_seq_floor: initial_seq_floor, }
}

///|
pub fn RoomManager::has_room(self : RoomManager, room_id : String) -> Bool {
  self.rooms.contains(room_id)
}

///|
pub fn RoomManager::room_ids(self : RoomManager) -> Array[String] {
  let out : Array[String] = []
  for rid, _ in self.rooms {
    out.push(rid)
  }
  out
}

///|
fn string_to_utf8(s : String) -> Bytes {
  let buf = Buffer(capacity=s.length())
  for ch in s {
    let cp = ch.to_int()
    if cp <= 0x7F {
      buf.write_byte(cp.to_byte())
    } else if cp <= 0x7FF {
      buf.write_byte((0xC0 | (cp >> 6)).to_byte())
      buf.write_byte((0x80 | (cp & 0x3F)).to_byte())
    } else if cp <= 0xFFFF {
      buf.write_byte((0xE0 | (cp >> 12)).to_byte())
      buf.write_byte((0x80 | ((cp >> 6) & 0x3F)).to_byte())
      buf.write_byte((0x80 | (cp & 0x3F)).to_byte())
    } else {
      buf.write_byte((0xF0 | (cp >> 18)).to_byte())
      buf.write_byte((0x80 | ((cp >> 12) & 0x3F)).to_byte())
      buf.write_byte((0x80 | ((cp >> 6) & 0x3F)).to_byte())
      buf.write_byte((0x80 | (cp & 0x3F)).to_byte())
    }
  }
  buf.to_bytes()
}

///|
fn RoomManager::push_webhook(self : RoomManager, ev : WebhookEvent) -> Unit {
  if self.webhooks.length() >= max_queued_webhooks {
    ignore(self.webhooks.remove(0))
  }
  self.webhooks.push(ev)
}

///|
pub fn RoomManager::take_webhooks(self : RoomManager) -> Array[WebhookEvent] {
  if self.webhooks.is_empty() {
    return []
  }
  let out = self.webhooks.copy()
  self.webhooks.clear()
  out
}

///|
fn RoomManager::get_or_create_room(
  self : RoomManager,
  room_id : String,
  now_ms : UInt64,
) -> Result[RoomState, String] {
  if self.rooms.get(room_id) is Some(r) {
    return Ok(r)
  }
  let rid_bytes = string_to_utf8(room_id)
  let ctrack = @msf.room_catalog_track(rid_bytes) catch {
    _ => return Err("invalid room_id for MSF catalog track")
  }
  let r : RoomState = {
    room_id,
    catalog_track: ctrack,
    aggregator: @msf.CatalogAggregator::new(),
    participants: Map([]),
    catalog_group_seq: self.catalog_seq_floor,
    webhook_url: "",
  }
  self.rooms[room_id] = r
  self.push_webhook({
    event_type: "room_started",
    room_id,
    participant_id: "",
    detail: "",
    timestamp_ms: now_ms,
    webhook_url: "",
  })
  Ok(r)
}

///|
pub fn RoomManager::set_room_webhook(
  self : RoomManager,
  room_id : String,
  url : String,
  now_ms : UInt64,
) -> Result[Unit, String] {
  match self.get_or_create_room(room_id, now_ms) {
    Ok(r) => {
      r.webhook_url = url
      Ok(())
    }
    Err(e) => Err(e)
  }
}

///|
pub fn RoomManager::room_webhook_url(
  self : RoomManager,
  room_id : String,
) -> String {
  match self.rooms.get(room_id) {
    Some(r) => r.webhook_url
    None => ""
  }
}

///|
/// Join or refresh a participant in `room_id`.
pub fn RoomManager::join_participant(
  self : RoomManager,
  room_id : String,
  uid : String,
  caps~ : ParticipantCapabilities = ParticipantCapabilities::standard(),
  token_generation~ : Int64 = 1L,
  now_ms~ : UInt64 = 0UL,
) -> Result[Unit, String] {
  if uid.is_empty() {
    return Err("participant uid cannot be empty")
  }
  let r = match self.get_or_create_room(room_id, now_ms) {
    Ok(room) => room
    Err(e) => return Err(e)
  }
  let is_new = !r.participants.contains(uid)
  match r.participants.get(uid) {
    Some(prev) => {
      let next_gen = if token_generation > prev.token_generation {
        token_generation
      } else {
        prev.token_generation
      }
      // Preserve existing published `tracks` and admin-enforced `muted_tracks` across refresh!
      r.participants[uid] = {
        uid,
        joined_ms: prev.joined_ms,
        token_generation: next_gen,
        caps,
        tracks: prev.tracks,
        muted_tracks: prev.muted_tracks,
      }
    }
    None =>
      r.participants[uid] = {
        uid,
        joined_ms: now_ms,
        token_generation,
        caps,
        tracks: [],
        muted_tracks: [],
      }
  }
  if is_new {
    if caps.recorder {
      self.push_webhook({
        event_type: "recorder_joined",
        room_id,
        participant_id: uid,
        detail: "active_recording=true",
        timestamp_ms: now_ms,
        webhook_url: r.webhook_url,
      })
    } else if !caps.hidden {
      self.push_webhook({
        event_type: "participant_joined",
        room_id,
        participant_id: uid,
        detail: "",
        timestamp_ms: now_ms,
        webhook_url: r.webhook_url,
      })
    }
  }
  Ok(())
}

///|
/// Canonical track source role classifier shared by JWT auth (`server/auth.mbt`) and SFU room
/// governance (`can_publish_sources`): `"microphone"` | `"screen"` | `"camera"`.
pub fn classify_track_source_role(name : String) -> String {
  let low = name.to_lower()
  if low.contains("audio") || low.contains("mic") {
    "microphone"
  } else if low.contains("screen") || low.contains("share") {
    "screen"
  } else {
    "camera"
  }
}

///|
/// Return canonical video codec family tag (`"hevc"` | `"avc"`) from an MSF codec string or track name.
pub fn codec_family_tag(codec_or_name : String) -> String {
  let low = codec_or_name.to_lower()
  if low.has_prefix("hev1.") ||
    low.has_prefix("hvc1.") ||
    low.contains("h265") ||
    low.contains("hevc") {
    "hevc"
  } else {
    "avc"
  }
}

///|
fn source_allowed(
  caps : ParticipantCapabilities,
  track : @msf.MsfTrack,
) -> Bool {
  if caps.can_publish_sources.is_empty() {
    return true
  }
  let role_str = match track.get_string("role") {
    Some(r) => {
      let rl = r.to_lower()
      if rl == "video" || rl == "audio" {
        classify_track_source_role(track.name())
      } else {
        rl
      }
    }
    None =>
      if track.get_string("packaging") == Some("loc") {
        classify_track_source_role(track.name())
      } else {
        "data"
      }
  }
  for raw_allowed in caps.can_publish_sources {
    let allowed = raw_allowed.to_lower()
    if allowed == "*" ||
      allowed == role_str ||
      (allowed == "video" && role_str == "camera") ||
      (allowed == "audio" && role_str == "microphone") {
      return true
    }
  }
  false
}

///|
/// Replace a participant's published MSF tracks, enforce `can_publish_sources` & `hidden`
/// policies, and synthesize the room's updated `lunacast/v1/room/<id>/catalog` snapshot + delta.
pub fn RoomManager::upsert_participant_tracks(
  self : RoomManager,
  room_id : String,
  uid : String,
  tracks : Array[@msf.MsfTrack],
  now_ms : UInt64,
) -> Result[CatalogPublishUpdate?, String] {
  guard self.rooms.get(room_id) is Some(r) else { return Err("room not found") }
  guard r.participants.get(uid) is Some(part) else {
    return Err("participant not found in room")
  }
  if part.caps.hidden && !tracks.is_empty() {
    return Err("hidden participant cannot publish media tracks")
  }
  for tr in tracks {
    if !source_allowed(part.caps, tr) {
      return Err("track source denied by can_publish_sources capability")
    }
  }
  // Security guardrail: validate against plaintext Catalog rules (`allow_inline_track_base_key=false`)
  // BEFORE mutating room state so raw `trackBaseKey` or invalid E2EE suites can never leak in public catalogs.
  let cand_tracks : Array[@msf.MsfTrack] = []
  for entry in r.participants {
    let (other_uid, other_part) = entry
    if other_uid != uid {
      for t in other_part.tracks {
        cand_tracks.push(t)
      }
    }
  }
  for t in tracks {
    cand_tracks.push(t)
  }
  let cand_cat = @msf.MsfCatalog::new(cand_tracks) catch {
    @msf.MsfError(msg) => return Err("catalog validation failed: \{msg}")
  }
  if @msf.validate_catalog(cand_cat) is Err(errs) {
    return Err("catalog validation failed: \{errs[0]}")
  }
  let delta_opt = r.aggregator.upsert_publisher(
    uid,
    tracks,
    now_ms.reinterpret_as_int64(),
  ) catch {
    @msf.MsfError(msg) => return Err("catalog aggregation failed: \{msg}")
  }
  r.participants[uid] = { ..part, tracks: tracks.copy(), }
  match delta_opt {
    None => Ok(None)
    Some(delta) => {
      let snap = r.aggregator.snapshot(now_ms.reinterpret_as_int64()) catch {
        @msf.MsfError(msg) => return Err("catalog snapshot failed: \{msg}")
      }
      r.catalog_group_seq += 1UL
      if r.catalog_group_seq > self.catalog_seq_floor {
        self.catalog_seq_floor = r.catalog_group_seq
      }
      let snap_bytes = @msf.encode_catalog_bytes(Independent(snap))
      let delta_bytes = @msf.encode_catalog_bytes(Delta(delta))
      self.push_webhook({
        event_type: "tracks_updated",
        room_id,
        participant_id: uid,
        detail: "track_count=\{tracks.length()}",
        timestamp_ms: now_ms,
        webhook_url: r.webhook_url,
      })
      Ok(
        Some({
          room_id,
          catalog_track: r.catalog_track,
          group_id: r.catalog_group_seq,
          snapshot_json: snap_bytes,
          delta_json: Some(delta_bytes),
        }),
      )
    }
  }
}

///|
/// Remove a participant (voluntary leave or admin kick) and synthesize the catalog removal delta.
pub fn RoomManager::remove_participant(
  self : RoomManager,
  room_id : String,
  uid : String,
  now_ms : UInt64,
) -> CatalogPublishUpdate? {
  guard self.rooms.get(room_id) is Some(r) else { return None }
  let part_opt = r.participants.get(uid)
  r.participants.remove(uid)
  let delta_opt = r.aggregator.remove_publisher(
    uid,
    now_ms.reinterpret_as_int64(),
  )
  if part_opt is Some(p) && !p.caps.hidden {
    self.push_webhook({
      event_type: "participant_left",
      room_id,
      participant_id: uid,
      detail: "",
      timestamp_ms: now_ms,
      webhook_url: r.webhook_url,
    })
  }
  let update_opt = match delta_opt {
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
  if r.participants.is_empty() {
    let wh_url = r.webhook_url
    self.rooms.remove(room_id)
    self.push_webhook({
      event_type: "room_finished",
      room_id,
      participant_id: "",
      detail: "",
      timestamp_ms: now_ms,
      webhook_url: wh_url,
    })
  }
  update_opt
}

///|
/// Admin Kick: removes participant, synthesizes Catalog removal delta, and computes the exact
/// `revoke_below_gen` generation threshold for `AuthVerifier::revoke_subject_below`.
pub fn RoomManager::kick_participant(
  self : RoomManager,
  room_id : String,
  uid : String,
  now_ms : UInt64,
) -> Result[KickResult, String] {
  guard self.rooms.get(room_id) is Some(r) else { return Err("room not found") }
  guard r.participants.get(uid) is Some(part) else {
    return Err("participant not found")
  }
  let revoke_below_gen = if part.token_generation == 0x7FFF_FFFF_FFFF_FFFFL {
    0x7FFF_FFFF_FFFF_FFFFL
  } else {
    part.token_generation + 1L
  }
  self.push_webhook({
    event_type: "participant_kicked",
    room_id,
    participant_id: uid,
    detail: "revoke_below_gen=\{revoke_below_gen}",
    timestamp_ms: now_ms,
    webhook_url: r.webhook_url,
  })
  let cat_upd = self.remove_participant(room_id, uid, now_ms)
  Ok({ room_id, uid, revoke_below_gen, catalog_update: cat_upd, })
}

///|
/// Admin Track Mute control. Strictly enforces the privacy redline: remote **unmute** is FORBIDDEN
/// by default (`allow_remote_unmute=false`) so servers cannot silently activate user microphones/cameras!
pub fn RoomManager::set_track_muted(
  self : RoomManager,
  room_id : String,
  uid : String,
  track_name : String,
  muted : Bool,
  now_ms : UInt64,
  allow_remote_unmute~ : Bool = false,
) -> Result[Unit, String] {
  if !muted && !allow_remote_unmute {
    return Err("remote unmute is forbidden by privacy policy")
  }
  guard self.rooms.get(room_id) is Some(r) else { return Err("room not found") }
  guard r.participants.get(uid) is Some(part) else {
    return Err("participant not found")
  }
  if muted {
    if !part.muted_tracks.contains(track_name) {
      part.muted_tracks.push(track_name)
    }
    self.push_webhook({
      event_type: "track_muted",
      room_id,
      participant_id: uid,
      detail: track_name,
      timestamp_ms: now_ms,
      webhook_url: r.webhook_url,
    })
  } else {
    match part.muted_tracks.search(track_name) {
      Some(i) => ignore(part.muted_tracks.remove(i))
      None => ()
    }
  }
  Ok(())
}

///|
/// Resolve all concrete MOQT `FullTrackName`s belonging to `(room_id, uid, track_name)`
/// (including both catalog-registered namespaces and canonical `room/<room_id>/<uid>/<track_name>`).
pub fn RoomManager::resolve_participant_tracks(
  self : RoomManager,
  room_id : String,
  uid : String,
  track_name : String,
) -> Array[@wire.FullTrackName] {
  let out : Array[@wire.FullTrackName] = []
  let push_uniq = fn(ft : @wire.FullTrackName) -> Unit {
    if !out.contains(ft) {
      out.push(ft)
    }
  }
  let default_ns : @wire.TrackNamespace = {
    parts: [b"room", string_to_utf8(room_id), string_to_utf8(uid)],
  }
  if !track_name.is_empty() {
    push_uniq({ track_ns: default_ns, name: string_to_utf8(track_name), })
  }
  if self.rooms.get(room_id) is Some(r) && r.participants.get(uid) is Some(part) {
    for tr in part.tracks {
      if track_name.is_empty() || tr.name() == track_name {
        if (Some(tr.to_wire_track(default_ns)) catch { _ => None }) is Some(ft) {
          push_uniq(ft)
        }
      }
    }
  }
  out
}

///|
/// Return `true` when at least one `recorder == true` participant is present in `room_id`.
pub fn RoomManager::has_active_recorder(
  self : RoomManager,
  room_id : String,
) -> Bool {
  match self.rooms.get(room_id) {
    Some(r) => {
      for _, p in r.participants {
        if p.caps.recorder {
          return true
        }
      }
      false
    }
    None => false
  }
}

///|
/// Return `true` when `track_name` of `uid` is muted by admin policy.
pub fn RoomManager::is_track_muted(
  self : RoomManager,
  room_id : String,
  uid : String,
  track_name : String,
) -> Bool {
  match self.rooms.get(room_id) {
    Some(r) =>
      match r.participants.get(uid) {
        Some(p) => p.muted_tracks.contains(track_name)
        None => false
      }
    None => false
  }
}

///|
/// Render room overview JSON (omitting `hidden` participants from public roster counts unless requested).
pub fn RoomManager::room_summary_json(
  self : RoomManager,
  room_id : String,
  include_hidden~ : Bool = false,
) -> Json? {
  guard self.rooms.get(room_id) is Some(r) else { return None }
  let parts_json : Array[Json] = []
  let mut has_rec = false
  for _, p in r.participants {
    if p.caps.recorder {
      has_rec = true
    }
    if p.caps.hidden && !include_hidden {
      continue
    }
    parts_json.push({
      "uid": Json::string(p.uid),
      "recorder": Json::boolean(p.caps.recorder),
      "track_count": Json::number(p.tracks.length().to_double()),
      "muted_tracks": Json::array(p.muted_tracks.map(s => Json::string(s))),
    })
  }
  Some({
    "room_id": Json::string(r.room_id),
    "has_active_recorder": Json::boolean(has_rec),
    "catalog_group_seq": Json::number(r.catalog_group_seq.to_double()),
    "participants": Json::array(parts_json),
  })
}

///|
pub fn RoomManager::list_rooms_json(self : RoomManager) -> Json {
  let arr : Array[Json] = []
  for rid, _ in self.rooms {
    if self.room_summary_json(rid) is Some(j) {
      arr.push(j)
    }
  }
  { "rooms": Json::array(arr) }
}

///|
/// Return `true` when `track_name` declares RFC 9605 SFrame media payload protection (`*-sframe`).
pub fn is_sframe_track_name(track_name : String) -> Bool {
  let low = track_name.to_lower()
  low == "sframe" || low.has_suffix("-sframe") || low.has_suffix("_sframe")
}

///|
/// Infer `(bitrate_bps, width, height, alt_group_id)` from a standard video track name convention
/// (`video-180p` / `video-360p` / `video-720p` / `video-1080p` / `video_low` / `video_mid` / `video_high`).
pub fn infer_simulcast_video_profile(
  track_name : String,
) -> (Int64, Int64, Int64, Int64) {
  let raw_low = track_name.to_lower()
  let is_sframe = is_sframe_track_name(raw_low)
  let low = if raw_low.has_suffix("-sframe") || raw_low.has_suffix("_sframe") {
    raw_low[0:raw_low.length() - 7].to_owned()
  } else {
    raw_low
  }
  let is_hevc = codec_family_tag(low) == "hevc"
  let is_scr = classify_track_source_role(low) == "screen"
  let base_alt_id = if is_scr {
    if is_hevc {
      12L
    } else {
      2L
    }
  } else if is_hevc {
    11L
  } else {
    1L
  }
  let alt_id = if is_sframe { base_alt_id + 100L } else { base_alt_id }
  if low.contains("180") ||
    low.contains("low") ||
    low.has_suffix("-q") ||
    low.has_suffix("_q") {
    (180_000L, 320L, 180L, alt_id)
  } else if low.contains("360") ||
    low.contains("mid") ||
    low.has_suffix("-h") ||
    low.has_suffix("_h") {
    (500_000L, 640L, 360L, alt_id)
  } else if low.contains("1080") {
    (2_500_000L, 1920L, 1080L, alt_id)
  } else if low.contains("720") ||
    low.contains("high") ||
    low.has_suffix("-f") ||
    low.has_suffix("_f") {
    (1_200_000L, 1280L, 720L, alt_id)
  } else if is_scr {
    (1_800_000L, 1920L, 1080L, alt_id)
  } else {
    (800_000L, 640L, 360L, alt_id)
  }
}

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
  if self.join_participant(room_id, uid, caps~, token_generation~, now_ms~)
    is Err(_) {
    return None
  }
  guard self.rooms.get(room_id) is Some(r) else { return None }
  guard r.participants.get(uid) is Some(part) else { return None }
  for existing in part.tracks {
    if existing.name() == track_name {
      return None
    }
  }
  let ns_str = "room/\{room_id}/\{uid}"
  let low = track_name.to_lower()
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
  let is_audio = classify_track_source_role(low) == "microphone"
  let new_mt = if is_audio {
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
  let next_tracks = part.tracks.copy()
  next_tracks.push(new_mt)
  match self.upsert_participant_tracks(room_id, uid, next_tracks, now_ms) {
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

///|
pub fn RoomManager::room_count(self : RoomManager) -> Int32 {
  self.rooms.length()
}

///|
pub fn RoomManager::participant_count(
  self : RoomManager,
  room_id : String,
) -> Int32 {
  match self.rooms.get(room_id) {
    Some(rm) => rm.participants.length()
    None => 0
  }
}

///|
pub fn RoomManager::has_participant(
  self : RoomManager,
  room_id : String,
  uid : String,
) -> Bool {
  match self.rooms.get(room_id) {
    Some(rm) => rm.participants.contains(uid)
    None => false
  }
}

///|
pub fn RoomManager::total_participants(self : RoomManager) -> Int32 {
  let mut total = 0
  for _, rm in self.rooms {
    total += rm.participants.length()
  }
  total
}
