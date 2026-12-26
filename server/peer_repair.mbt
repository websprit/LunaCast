///|
/// Only the browser's short, exact FETCH shape can share an upstream
/// response. All other requests keep the general streaming proxy.
priv struct VideoRepair {
  track : @wire.FullTrackName
  tid : @relay.TrackId
  publisher : @relay.PeerId
  group_id : UInt64
  object_id : UInt64
  sub_req : UInt64
}

///|
priv struct RepairWaiter {
  peer : @relay.PeerId
  sid : UInt64
  request_id : UInt64
  sub_req : UInt64
}

///|
priv struct RepairBatch {
  target : VideoRepair
  waiters : Array[RepairWaiter]
  mut params : Array[@wire.MessageParam]
  mut length : Int32
  mut received : Int32
  mut invalid : Bool
}

///|
let repair_payload_cap : Int32 = 16 * 1024

///|
let repair_timeout_ms : UInt64 = 500UL

///|
fn ActivePeerConn::video_repair(
  self : ActivePeerConn,
  relay : @relay.RelayEngine,
  track : @wire.FullTrackName,
  params : Array[@wire.MessageParam],
  filter : @wire.LocationFilter,
) -> VideoRepair? {
  guard self.is_wt &&
    filter.filter_type == @wire.loc_filter_absolute_range &&
    filter.end_group_delta == 0UL &&
    filter.start_object > 0UL &&
    filter.start_object == filter.end_object &&
    track.track_ns.parts.length() == 3 &&
    track.track_ns.parts[0] == b"room" &&
    track.name.has_prefix(b"video-") &&
    track.name.has_suffix(b"-sframe") else {
    return None
  }
  let mut location = false
  let mut short_lived = false
  let mut omit_properties = false
  for p in params {
    if p.ptype == @wire.param_location_filter && !location {
      location = true
    } else if p.ptype == @wire.param_fill_timeout &&
      !short_lived &&
      p.value is @wire.VarInt(t) &&
      t == repair_timeout_ms {
      short_lived = true
    } else if p.ptype == @wire.param_include_properties &&
      !omit_properties &&
      p.value is @wire.U8(b'\x00') {
      omit_properties = true
    } else if p.ptype != @wire.param_authorization_token {
      return None
    }
  }
  let group_id = filter.start_group
  let object_id = filter.start_object
  guard location &&
    short_lived &&
    omit_properties &&
    relay.video_repair_source(self.peer_id, track, group_id, object_id)
    is Some((tid, publisher, sub_req)) else {
    return None
  }
  Some({ track, tid, publisher, sub_req, group_id, object_id, })
}

///|
/// A rate limit alone cannot bound held payloads if the peer stops
/// increasing MAX_STREAMS_UNI. Recheck after a shared upstream wait.
fn ActivePeerConn::has_repair_credit(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
) -> Bool {
  self.repair_replies.retain(sid => sess.buffered(sid) > 0UL)
  self.repair_replies.length() < 16
}

///|
/// The browser also enforces one request per track per 400 ms.
/// Bound aggregate repair work across all subscriptions to a peer.
fn ActivePeerConn::admit_repair(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
  now_ms : UInt64,
) -> Bool {
  let times = self.repair_requests
  while !times.is_empty() && times[0] <= now_ms && now_ms - times[0] >= 1000UL {
    ignore(times.remove(0))
  }
  guard times.length() < 16 && self.has_repair_credit(sess) else {
    return false
  }
  times.push(now_ms)
  true
}

///|
fn VideoRepair::trace(
  self : VideoRepair,
  stage : String,
  req_id : UInt64,
  bytes : Int32,
) -> Unit {
  guard media_trace_enabled else { return }
  let source = benchmark_video_source(self.track)
  guard source != 0 else { return }
  println(
    "LUNA_REPAIR \{@env.now()} \{source} \{self.group_id} \{self.object_id} \{stage} \{req_id} \{bytes}",
  )
}

///|
fn VideoRepair::waiter(
  self : VideoRepair,
  peer : @relay.PeerId,
  sid : UInt64,
  request_id : UInt64,
) -> RepairWaiter {
  { peer, sid, request_id, sub_req: self.sub_req, }
}

///|
fn RepairBatch::new(target : VideoRepair, waiter : RepairWaiter) -> RepairBatch {
  {
    target,
    waiters: [waiter],
    params: [],
    length: 0,
    received: 0,
    invalid: false,
  }
}

///|
/// Each waiter passed its own FETCH permission check. Never share
/// credentials. Only join within the first 100 ms so a late subscriber
/// retains at least 400 ms under the first request's absolute deadline.
fn RepairBatch::join(
  self : RepairBatch,
  target : VideoRepair,
  waiter : RepairWaiter,
  deadline_ms : UInt64,
  now_ms : UInt64,
) -> Bool {
  guard !self.invalid &&
    self.waiters.length() < 32 &&
    self.target.tid == target.tid &&
    self.target.publisher == target.publisher &&
    self.target.group_id == target.group_id &&
    self.target.object_id == target.object_id &&
    now_ms < deadline_ms &&
    deadline_ms - now_ms >= 400UL else {
    return false
  }
  self.waiters.push(waiter)
  true
}

///|
/// Keep the shared response atomic and bounded even if the upstream
/// sends multiple objects or unrelated data. Never cache proxy bytes.
fn RepairBatch::accept_chunk(
  self : RepairBatch,
  ch : @wire.ObjectChunk,
) -> Bool {
  guard !self.invalid else { return false }
  if (
      ch.status == @wire.fetch_end_of_group ||
      ch.status == @wire.fetch_end_of_track
    ) &&
    self.length > 0 &&
    self.length == self.received {
    return false
  }
  guard ch.status == @wire.obj_status_normal &&
    ch.group_id == self.target.group_id &&
    ch.object_id == self.target.object_id &&
    ch.payload_len > 0 &&
    ch.payload_len <= repair_payload_cap &&
    ch.properties.length() <= 512 &&
    ch.offset == self.received &&
    ch.data.length() <= ch.payload_len - ch.offset &&
    (self.length == 0 || self.length == ch.payload_len) else {
    self.invalid = true
    return false
  }
  self.length = ch.payload_len
  self.received += ch.data.length()
  true
}

///|
fn ActivePeerConn::reply_repair(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
  target : VideoRepair,
  stream_id : UInt64,
  request_id : UInt64,
  ok_params : Array[@wire.MessageParam],
  wire : Bytes,
  now_ms : UInt64,
) -> Unit {
  self.media_rate.refill(self.max_bitrate_bps, now_ms)
  if !self.media_rate.can_send() ||
    wire.length() > repair_payload_cap + 1024 ||
    !self.has_repair_credit(sess) {
    ignore(self.moqt.respond_error(stream_id, @wire.req_err_excessive_load))
    return
  }
  // STOP_SENDING may already have retired this one request.
  guard self.moqt.respond_ok(stream_id, params=ok_params, fin=true) else {
    return
  }
  let (usid, hdr_len) = self.open_app_uni_stream(sess)
  self.repair_replies.push(usid)
  sess.write(usid, wire, fin=true)
  if self.policy.rank {
    sess.set_stream_priority(usid, repair_stream_priority)
  }
  self.media_rate.charge(hdr_len + wire.length())
  target.trace("reply", request_id, wire.length())
}

///|
/// Recheck the grant bound to this specific FETCH while waiting for the
/// publisher. A room kick can also revoke a grant rooted above the room.
fn ActivePeerConn::repair_grant_live(
  self : ActivePeerConn,
  sid : UInt64,
  track : @wire.FullTrackName,
) -> Bool {
  self.is_mesh || fetch_grant_live(self.auth, self.stream_grants, sid, track)
}

///|
fn fetch_grant_live(
  auth : AuthVerifier,
  grants : Array[StreamAuthGrant],
  sid : UInt64,
  track : @wire.FullTrackName,
) -> Bool {
  if !auth.is_enabled() {
    return true
  }
  for g in grants {
    guard g.stream_id == sid else { continue }
    if list_has_expired_or_revoked_grant([g], auth, @async.now() / 1000L) {
      return false
    }
    return !(g.room_scope is BroadRoom &&
      auth.is_subject_revoked(
        g.claims.subject,
        g.claims.generation,
        room_id=extract_room_id_from_ns(track.track_ns).unwrap_or(""),
      ))
  }
  false
}

///|
/// Delivery requires a successful control FIN and a complete FETCH stream,
/// in either order. Rewrite only the FETCH request ID for each subscriber.
fn UpstreamFetchProxy::finish_repair(
  self : UpstreamFetchProxy,
  batch : RepairBatch,
  relay : @relay.RelayEngine,
  now_us : Int64,
  find : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)?,
) -> Unit {
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  let t = batch.target
  let body = self.pending_wire.to_bytes()
  for w in batch.waiters {
    guard find(w.peer) is Some((down, sess)) && !down.closed else { continue }
    if now_ms >= self.deadline_ms {
      ignore(down.moqt.respond_error(w.sid, @wire.req_err_timeout))
    } else if !down.repair_grant_live(w.sid, t.track) {
      ignore(down.moqt.respond_error(w.sid, @wire.req_err_expired_auth_token))
    } else if batch.invalid ||
      batch.length == 0 ||
      batch.received != batch.length ||
      body.is_empty() ||
      relay.video_repair_source(w.peer, t.track, t.group_id, t.object_id) !=
      Some((t.tid, t.publisher, w.sub_req)) {
      ignore(down.moqt.respond_error(w.sid, @wire.req_err_invalid_range))
    } else {
      let out = Buffer(capacity=body.length() + 16)
      @wire.encode_fetch_header(out, w.request_id)
      out.write_bytesview(body[:])
      down.reply_repair(
        sess,
        t,
        w.sid,
        w.request_id,
        batch.params,
        out.to_bytes(),
        now_ms,
      )
    }
    down.flush_moqt(sess, now_us)
  }
}
