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
}

///|
pub fn RoomManager::new() -> RoomManager {
  { rooms: Map([]), webhooks: [], }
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
    catalog_group_seq: 0UL,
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
fn source_allowed(
  caps : ParticipantCapabilities,
  track : @msf.MsfTrack,
) -> Bool {
  if caps.can_publish_sources.is_empty() {
    return true
  }
  let role_str = match track.get_string("role") {
    Some(r) => r
    None =>
      if track.get_string("packaging") == Some("loc") {
        if track.name().contains("audio") || track.name().contains("mic") {
          "microphone"
        } else if track.name().contains("screen") {
          "screen"
        } else {
          "camera"
        }
      } else {
        "data"
      }
  }
  for allowed in caps.can_publish_sources {
    if allowed == role_str ||
      (allowed == "camera" && role_str == "video") ||
      (allowed == "microphone" && role_str == "audio") {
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
  push_uniq({
    track_ns: {
      parts: [b"room", string_to_utf8(room_id), string_to_utf8(uid)],
    },
    name: string_to_utf8(track_name),
  })
  if self.rooms.get(room_id) is Some(r) && r.participants.get(uid) is Some(part) {
    let default_ns : @wire.TrackNamespace = {
      parts: [b"room", string_to_utf8(room_id), string_to_utf8(uid)],
    }
    for tr in part.tracks {
      if tr.name() == track_name {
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
