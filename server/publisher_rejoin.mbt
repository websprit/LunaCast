///|
let publication_busy : Bytes = b"track already published"

///|
/// A collision never authorizes replacement. An authenticated, same-user
/// request can accelerate liveness detection on the current owner's worker.
/// Admission is retried from scratch after normal peer cleanup.
fn WorkerRuntime::check_publish_admission(
  self : WorkerRuntime,
  track : @wire.FullTrackName,
  sid : UInt64,
  grants : Array[StreamAuthGrant],
  now_us : Int64,
) -> (UInt64, Bytes)? {
  if self.check_sfu_publish_quota(track) is Some(err) {
    return Some(
      (@wire.req_err_excessive_load, @cluster.string_to_utf8_bytes(err)),
    )
  }
  let busy = Some((@wire.req_err_unavailable, publication_busy))
  let bound = self.relay.is_publisher_bound(track)
  guard self.cfg.auto_room_catalog &&
    self.cfg.server_mode == Sfu &&
    parse_room_participant_ns(track.track_ns) is Some((room, uid)) &&
    (Some(@cluster.decode_utf8_strict(track.name[:])) catch { _ => None })
    is Some(name) else {
    return if bound { busy } else { None }
  }
  if !bound && !self.has_room_source(room, uid, name) {
    return None
  }
  guard self.auth.is_enabled() &&
    grants.search_by(g => g.stream_id == sid) is Some(index) &&
    grants[index].claims.subject == uid &&
    grants[index].room_scope is Room(rid) &&
    rid == room else {
    return busy
  }
  let gen = grants[index].claims.generation
  if self.local_room_tracks.get((room, uid, name)) is Some((pid, _)) {
    self.probe_room_publisher(pid, room, uid, name, gen, now_us)
  } else {
    for i in 0..<self.cfg.workers {
      if self.sibling_room_tracks.get((i.to_byte(), room, uid, name))
        is Some(id) &&
        id > 0L {
        self.enqueue_room_sync_json({
          "op": "probe_pub",
          "room": Json::string(room),
          "uid": Json::string(uid),
          "track": Json::string(name),
          "publication": Json::number(id.to_double()),
          "gen": Json::number(gen.to_double()),
        })
        break
      }
    }
  }
  busy
}

///|
fn WorkerRuntime::probe_room_publisher(
  self : WorkerRuntime,
  pid : @relay.PeerId,
  room : String,
  uid : String,
  name : String,
  generation : Int64,
  now_us : Int64,
) -> Unit {
  let target : @wire.FullTrackName = {
    track_ns: {
      parts: [
        b"room",
        @cluster.string_to_utf8_bytes(room),
        @cluster.string_to_utf8_bytes(uid),
      ],
    },
    name: @cluster.string_to_utf8_bytes(name),
  }
  let same_member = fn(
    streams : Array[(UInt64, SubStreamKind)],
    grants : Array[StreamAuthGrant],
  ) {
    for (id, kind) in streams {
      if kind is PubTrack(tr, _) && tr == target {
        return grants.any(g => {
          g.stream_id == id &&
          g.claims.subject == uid &&
          g.room_scope is Room(rid) &&
          rid == room &&
          g.claims.generation <= generation
        })
      }
    }
    false
  }
  if self.ws_peers.get(pid) is Some(wp) {
    if same_member(wp.req_streams, wp.stream_grants) {
      wp.probe_requested = true
    }
    return
  }
  guard self.find_conn_by_peer(pid) is Some((pc, sess)) &&
    !pc.closed &&
    !pc.is_mesh &&
    same_member(pc.req_streams, pc.stream_grants) &&
    sess.probe_activity(now_us) is Some(rx) else {
    return
  }
  if now_us - rx < 250_000L {
    pc.publication_probe_us = None
    return
  }
  guard pc.publication_probe_us is Some(start) && rx < start else {
    pc.publication_probe_us = Some(now_us)
    return
  }
  let sample = sess.sample()
  if now_us - start >= 3_000_000L &&
    now_us - start >= 8L * sample.rtt_us &&
    sample.pto_count >= 2 {
    sess.close(0UL, b"publisher unreachable", now_us, application=true)
    pc.closed = true
  }
}
