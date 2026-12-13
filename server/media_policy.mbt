///|
/// Opt-in experiments. Stream ordering and retirement can be measured
/// independently. The default retains the transport's original policy.
let media_policy : String = @env.get_env_var("LUNACAST_QUIC_MEDIA_POLICY").unwrap_or(
  "off",
)

///|
let rank_media : Bool = media_policy == "priority" || media_policy == "both"

///|
let expire_media : Bool = media_policy == "expire" || media_policy == "both"

///|
let repair_stream_priority : Int32 = -4

///|
/// Keep reliable request and control streams at their default rank (0).
fn media_stream_priority(
  relay : @relay.RelayEngine,
  peer : @relay.PeerId,
  info : @relay.PeerStreamInfo,
) -> Int32 {
  match info {
    Media(kind=Audio, ..) => -1
    Media(kind=Video, is_keyframe=true, ..) => -2
    Media(kind=Video, temporal_id=b'\x00', ..) => -5
    Media(kind=Video, temporal_id=b'\x01', ..) => -6
    Media(kind=Video, ..) => -7
    Media(kind=Data, auxiliary_event=true, sub~, object_id~, ..) => {
      // Only the first object of a room IDR parity group can outrank a
      // delta repair. A rebound subscription may still have old streams.
      guard object_id == 0UL &&
        relay.subscription_track(peer, sub.req_id) is Some(track) &&
        track.name == b"events-lc-idr-v1" &&
        track.track_ns.parts.length() == 3 &&
        track.track_ns.parts[0] == b"room" &&
        !track.track_ns.parts[1].is_empty() &&
        !track.track_ns.parts[2].is_empty() &&
        relay.find_track(track) == Some(sub.track) else {
        return -8
      }
      -3
    }
    _ => 0
  }
}

///|
/// Keep unmarked pictures, independent enhancement layers and status
/// objects out of the expiry policy, even if sent on a dedicated stream.
fn delta_candidate(info : @relay.PeerStreamInfo) -> Bool {
  info is Media(kind=Video, is_delta=true, object_id~, ..) && object_id != 0UL
}

///|
fn media_stream_expiry(info : @relay.PeerStreamInfo) -> UInt64 {
  guard delta_candidate(info) &&
    info is Media(arrival_ms~, delivery_timeout_ms~, ..) else {
    return 0UL
  }
  guard delivery_timeout_ms != 0UL &&
    arrival_ms <= 0xFFFF_FFFF_FFFF_FFFFUL - delivery_timeout_ms else {
    return 0UL
  }
  arrival_ms + delivery_timeout_ms
}

///|
fn replaced_delta(info : @relay.PeerStreamInfo) -> Bool {
  info
  is Media(kind=Video, is_delta=true, newer_keyframe=true, last_piece=true, ..)
}

///|
fn ActivePeerConn::delivery_timeouts_changed(
  self : ActivePeerConn,
  relay : @relay.RelayEngine,
) -> Bool {
  let revision = relay.peer_delivery_revision(self.peer_id)
  guard revision != self.delivery_revision else { return false }
  self.delivery_revision = revision
  true
}

///|
/// REQUEST_UPDATE can shorten, extend, add or remove a deadline, including
/// between fragments. In steady state only overdue streams need a lookup.
fn OutUniTrack::delta_due(
  self : OutUniTrack,
  relay : @relay.RelayEngine,
  peer : @relay.PeerId,
  now_ms : UInt64,
  refresh : Bool,
) -> Bool {
  let complete = self.fin_written && self.unacked_bytes > 0
  guard refresh ||
    (complete && self.delta_expiry_ms > 0UL && now_ms >= self.delta_expiry_ms) else {
    return false
  }
  let info = relay.peer_stream_info(peer, self.pacer_sid)
  self.delta_expiry_ms = media_stream_expiry(info)
  complete &&
  self.delta_expiry_ms > 0UL &&
  now_ms >= self.delta_expiry_ms &&
  replaced_delta(info)
}

///|
fn ActivePeerConn::classify_media(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
  relay : @relay.RelayEngine,
  slot : OutUniTrack,
  fresh : Bool,
) -> Unit {
  // A second object on this stream can share earlier reference bytes.
  // Never revoke a multiplexed stream or demote its initial picture.
  if !fresh {
    slot.single_delta = false
    slot.delta_expiry_ms = 0UL
    return
  }
  let info = relay.peer_stream_info(self.peer_id, slot.pacer_sid)
  if rank_media {
    let rank = media_stream_priority(relay, self.peer_id, info)
    if rank != 0 {
      sess.set_stream_priority(slot.quic_sid, rank)
    }
  }
  if expire_media {
    slot.single_delta = delta_candidate(info)
    slot.delta_expiry_ms = media_stream_expiry(info)
  }
}

///|
fn ActivePeerConn::retire_delta(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
  relay : @relay.RelayEngine,
  slot : OutUniTrack,
) -> Unit {
  let code = if self.is_wt {
    @webtransport_h3.wt_app_code_to_h3(@wire.reset_delivery_timeout.to_uint())
  } else {
    @wire.reset_delivery_timeout
  }
  if self.media_trace is Some(trace) {
    trace.finish(slot.quic_sid, true, expired=true)
  }
  relay.on_peer_stream_evicted(self.peer_id, slot.pacer_sid)
  sess.reset(slot.quic_sid, code)
}
