///|
/// One full snapshot per publisher. The directory still owns all routing.
/// A catalog entry alone never registers a Relay publisher or authorizes a peer.
priv struct RemotePublisher {
  epoch : UInt64
  seq : UInt64
  expires_ms : UInt64
  tracks : Map[String, Int64]
}

///|
priv struct GossipRooms {
  announced : Map[RoomTrackKey, Int64]
  received : Map[(UInt16, String, String), RemotePublisher]
  visible : Map[RoomTrackKey, Int64]
  sent : Map[(String, String), (Bytes, UInt64)]
}

///|
fn GossipRooms::new() -> GossipRooms {
  { announced: Map([]), received: Map([]), visible: Map([]), sent: Map([]), }
}

///|
fn valid_catalog_component(value : String) -> Bool {
  if value.is_empty() || value.length() > 256 || value.contains("/") {
    return false
  }
  for c in value {
    if c.to_int() < 32 || c.to_int() == 127 {
      return false
    }
  }
  true
}

///|
fn encode_room_snapshot(
  room : String,
  uid : String,
  tracks : Map[String, Json],
) -> Bytes {
  let data : Json = {
    "room": Json::string(room),
    "uid": Json::string(uid),
    "tracks": Json::object(tracks),
  }
  @cluster.string_to_utf8_bytes(data.stringify())
}

///|
/// Bind visibility to the actual PUBLISH grant, before any other request
/// can change the connection's current capabilities.
fn GossipRooms::record_publication(
  self : GossipRooms,
  track : RoomTrackKey,
  caps : @sfu.ParticipantCapabilities,
  generation : Int64,
) -> Unit {
  if caps.hidden ||
    caps.recorder ||
    track.name.to_lower() == "e2ee-ctrl" ||
    !valid_catalog_component(track.room) ||
    !valid_catalog_component(track.uid) ||
    !valid_catalog_component(track.name) {
    self.announced.remove(track)
    return
  }
  self.announced[track] = generation
}

///|
fn WorkerRuntime::local_gossip_tracks(
  self : WorkerRuntime,
) -> Map[(String, String), Map[String, Json]] {
  let groups : Map[(String, String), Map[String, Json]] = Map([])
  for track, gen in self.gossip_rooms.announced {
    if self.auth.is_subject_revoked(track.uid, gen, room_id=track.room) {
      continue
    }
    let key = (track.room, track.uid)
    if !groups.contains(key) {
      groups[key] = Map([])
    }
    groups[key][track.name] = Json::number(gen.to_double())
  }
  groups
}

///|
/// Refresh even if nothing changes, so loss of an update or a receiver restart
/// heals without waiting for a publisher to reconnect. No remote tracks echo.
async fn WorkerRuntime::send_gossip_rooms(
  self : WorkerRuntime,
  gossip : @cluster.StaticGossipDirectory,
  now_ms : UInt64,
) -> Unit {
  let publications = self.local_gossip_tracks()
  let sent = self.gossip_rooms.sent
  for key in sent.keys().to_array() {
    if !publications.contains(key) {
      sent.remove(key)
      gossip.broadcast_room_snapshot(
        self.node_epoch,
        encode_room_snapshot(key.0, key.1, Map([])),
      )
    }
  }
  for (room, uid), tracks in publications {
    let body = encode_room_snapshot(room, uid, tracks)
    let key = (room, uid)
    if sent.get(key) is Some((previous, next_ms)) &&
      previous == body &&
      now_ms < next_ms {
      continue
    }
    sent[key] = (body, now_ms + 1000UL)
    gossip.broadcast_room_snapshot(self.node_epoch, body)
  }
}

///|
/// A late packet cannot undo a newer empty snapshot. Retain the high-water
/// mark for the lifetime of the lease even when all tracks have disappeared.
fn GossipRooms::receive(
  self : GossipRooms,
  node : UInt16,
  epoch : UInt64,
  seq : UInt64,
  payload : Bytes,
  now_ms : UInt64,
) -> Unit {
  let txt = @cluster.decode_utf8_strict(payload[:]) catch { _ => return }
  guard (Some(@json.parse(txt[:])) catch { _ => None }) is Some(Object(obj)) else {
    return
  }
  let room = json_str_field(obj, "room")
  let uid = json_str_field(obj, "uid")
  let key = (node, room, uid)
  guard valid_catalog_component(room) &&
    valid_catalog_component(uid) &&
    obj.get("tracks") is Some(Object(names)) &&
    names.length() <= 64 else {
    return
  }
  match self.received.get(key) {
    Some(old) if old.epoch > epoch || (old.epoch == epoch && old.seq >= seq) =>
      return
    None if self.received.length() >= 1024 => return
    _ => ()
  }
  let tracks : Map[String, Int64] = Map([])
  for name, _ in names {
    guard valid_catalog_component(name) &&
      name.to_lower() != "e2ee-ctrl" &&
      json_i64_field(names, name) is Some(gen) else {
      return
    }
    tracks[name] = gen
  }
  self.received[key] = { epoch, seq, expires_ms: now_ms + 5000UL, tracks, }
}

///|
/// Only the authenticated owner of an exact, live participant route can
/// contribute to the local catalog. Recheck after withdrawals and revocation.
fn WorkerRuntime::gossip_visible_tracks(
  self : WorkerRuntime,
  dir : &@cluster.ClusterDirectory,
  now_ms : UInt64,
) -> Map[RoomTrackKey, Int64] {
  let active : Map[RoomTrackKey, Int64] = Map([])
  let received = self.gossip_rooms.received
  let local_members : Set[(String, String)] = Set([])
  for track, _ in self.local_room_tracks {
    local_members.insert((track.room, track.uid))
  }
  for key in received.keys().to_array() {
    let (node, room, uid) = key
    let state = received[key]
    guard state.expires_ms + 30000UL > now_ms &&
      dir.get_node(node, now_ms~) is Some(nd) &&
      nd.node_epoch == state.epoch else {
      received.remove(key)
      continue
    }
    // Do not overwrite the capabilities of a local publisher. After expiry,
    // keep the sequence floor until the Gossip clock-skew window has elapsed.
    if state.expires_ms <= now_ms ||
      state.tracks.is_empty() ||
      local_members.contains((room, uid)) {
      continue
    }
    let ns : @wire.TrackNamespace = {
      parts: [
        b"room",
        @cluster.string_to_utf8_bytes(room),
        @cluster.string_to_utf8_bytes(uid),
      ],
    }
    let routes = dir.lookup_route_origins(
      ns,
      exclude_node=self.cfg.node_id,
      now_ms~,
    )
    // StaticGossipDirectory increments the hop count on receipt.
    guard routes.any(r => {
      r.origin_node == node &&
      r.namespace_prefix == ns &&
      r.origin_epoch == state.epoch &&
      r.hop_count == b'\x01'
    }) else {
      continue
    }
    for name, gen in state.tracks {
      let track : RoomTrackKey = { room, uid, name, }
      if !self.auth.is_subject_revoked(uid, gen, room_id=room) &&
        gen > active.get(track).unwrap_or(-1L) {
        active[track] = gen
      }
    }
  }
  active
}

///|
fn WorkerRuntime::merge_gossip_rooms(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  gossip : @cluster.StaticGossipDirectory,
  now_us : Int64,
) -> Unit {
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  for item in gossip.take_room_snapshots() {
    self.gossip_rooms.receive(
      item.node_id,
      item.node_epoch,
      item.seq,
      item.payload,
      now_ms,
    )
  }
  let active = self.gossip_visible_tracks(ctx.dir, now_ms)
  let visible = self.gossip_rooms.visible
  for track in visible.keys().to_array() {
    if !active.contains(track) {
      visible.remove(track)
      if !self.has_room_source(track) {
        self.cleanup_sfu_track(track.to_track(), now_ms)
      }
    }
  }
  let mut wake = false
  for track, gen in active {
    let { room, uid, name, } = track
    if visible.get(track) == Some(gen) ||
      check_room_participant_quota(self.rooms, self.cfg, room, uid) is Some(_) {
      continue
    }
    if self.rooms.auto_register_published_track(
        room,
        uid,
        name,
        @sfu.ParticipantCapabilities::standard(),
        now_ms,
        token_generation=gen,
      )
      is Some(upd) {
      self.publish_room_catalog_update(upd, now_ms)
      self.enqueue_pending_room_webhooks()
      wake = true
    }
    if self.rooms
      .resolve_participant_tracks(room, uid, "")
      .contains(track.to_track()) {
      visible[track] = gen
    }
  }
  if wake {
    self.wake_all_rendezvous(ctx, now_us)
  }
}
