///|
/// A logical room track is shared by multiple publication instances. A
/// sibling slot identifies its source, while the instance ID orders updates.
#derive(Eq, Hash)
priv struct RoomTrackKey {
  room : String
  uid : String
  name : String
}

///|
fn RoomTrackKey::from_track(track : @wire.FullTrackName) -> RoomTrackKey? {
  guard parse_room_participant_ns(track.track_ns) is Some((room, uid)) &&
    (Some(@cluster.decode_utf8_strict(track.name[:])) catch { _ => None })
    is Some(name) else {
    return None
  }
  Some({ room, uid, name, })
}

///|
fn RoomTrackKey::to_track(self : RoomTrackKey) -> @wire.FullTrackName {
  let { room, uid, name, } = self
  {
    track_ns: {
      parts: [
        b"room",
        @cluster.string_to_utf8_bytes(room),
        @cluster.string_to_utf8_bytes(uid),
      ],
    },
    name: @cluster.string_to_utf8_bytes(name),
  }
}

///|
/// The supervisor binds a worker incarnation to its loop address. A frame
/// already queued by a replaced worker must not affect its successor.
fn WorkerRuntime::room_sync_bytes(self : WorkerRuntime, msg : Json) -> Bytes {
  if !self.room_sync_origin.is_empty() && msg is Object(obj) {
    obj["origin"] = Json::string(self.room_sync_origin)
  }
  @cluster.string_to_utf8_bytes(msg.stringify())
}

///|
fn WorkerRuntime::announce_retired_track(
  self : WorkerRuntime,
  track : RoomTrackKey,
  publication : Int64,
) -> Unit {
  let { room, uid, name, } = track
  self.enqueue_room_sync_json({
    "op": "unpub",
    "room": Json::string(room),
    "uid": Json::string(uid),
    "track": Json::string(name),
    "publication": Json::number(publication.to_double()),
  })
}

///|
/// Keep a bounded high-water mark per source. A duplicate unpublish, a late
/// announcement, or an unversioned legacy frame cannot undo a newer grant.
fn WorkerRuntime::retire_sibling_publication(
  self : WorkerRuntime,
  key : (Byte, RoomTrackKey),
  publication : Int64,
  now_ms : UInt64,
) -> Unit {
  if publication > 0L &&
    self.retired_room_tracks.get(key).unwrap_or(0L) < publication {
    if self.retired_room_tracks.length() >= 8192 &&
      !self.retired_room_tracks.contains(key) {
      if self.retired_room_tracks.keys().next() is Some(oldest) {
        self.retired_room_tracks.remove(oldest)
      }
    }
    self.retired_room_tracks[key] = publication
  }
  if self.sibling_room_tracks.get(key) == Some(publication) {
    self.forget_sibling_room_track(key, now_ms)
  }
}

///|
/// Each chunk covers (after, through] independently. No receiver infers
/// absence from a missing chunk, a namespace withdrawal, or a failed link.
/// Publication ids are unique and monotonic within a worker incarnation.
fn WorkerRuntime::snapshot_live_room_ids(self : WorkerRuntime) -> Array[Bytes] {
  if !self.cfg.auto_room_catalog ||
    self.cfg.server_mode != Sfu ||
    self.cfg.workers <= 1 {
    return []
  }
  let ids = self.local_room_tracks.values().map(pair => pair.1).to_array()
  ids.sort()
  let out = []
  let mut start = 0
  let mut after = 0L
  while true {
    let end = Int32::min(start + 256, ids.length())
    let through = if end == ids.length() {
      self.publication_seq
    } else {
      ids[end - 1]
    }
    let live = Array::makei(end - start, i => {
      Json::number(ids[start + i].to_double())
    })
    out.push(
      self.room_sync_bytes({
        "op": "live_publications",
        "after": Json::number(after.to_double()),
        "through": Json::number(through.to_double()),
        "live": Json::array(live),
      }),
    )
    if end == ids.length() {
      break
    }
    start = end
    after = through
  }
  out
}

///|
fn WorkerRuntime::reconcile_room_ids(
  self : WorkerRuntime,
  slot : Byte,
  obj : Map[String, Json],
  now_ms : UInt64,
) -> Unit {
  guard json_i64_field(obj, "after") is Some(after) &&
    json_i64_field(obj, "through") is Some(through) &&
    after < through &&
    obj.get("live") is Some(Array(ids)) &&
    ids.length() <= 256 else {
    return
  }
  let live : Set[Int64] = Set([])
  let mut previous = after
  for item in ids {
    guard item is Number(n, ..) &&
      n > previous.to_double() &&
      n <= through.to_double() &&
      n.to_int64().to_double() == n else {
      return
    }
    previous = n.to_int64()
    live.insert(previous)
  }
  let missing = []
  for key, publication in self.sibling_room_tracks {
    if key.0 == slot &&
      publication > after &&
      publication <= through &&
      !live.contains(publication) {
      missing.push((key, publication))
    }
  }
  for (key, publication) in missing {
    self.retire_sibling_publication(key, publication, now_ms)
  }
}
