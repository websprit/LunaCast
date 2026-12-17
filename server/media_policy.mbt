///|
/// Opt-in experiments. Stream ordering and retirement can be measured
/// independently. The default retains the transport's original policy.
let media_policy : MediaPolicy = MediaPolicy::parse(
  @env.get_env_var("LUNACAST_QUIC_MEDIA_POLICY").unwrap_or("off"),
)

///|
priv struct MediaPolicy {
  rank : Bool
  expire : Bool
  keyframe : Bool
}

///|
fn MediaPolicy::parse(value : String) -> MediaPolicy {
  {
    rank: value == "priority" || value == "both" || value == "keyframe",
    expire: value == "expire" || value == "both",
    keyframe: value == "keyframe",
  }
}

///|
priv enum KeyframeRecovery {
  Inactive
  AwaitFin
  FinSent
  Promoted
}

///|
let repair_stream_priority : Int32 = -4

///|
let keyframe_retry_priority : Int32 = -2

///|
/// Keep reliable request and control streams at their default rank (0).
fn media_stream_priority(
  relay : @relay.RelayEngine,
  peer : @relay.PeerId,
  info : @relay.PeerStreamInfo,
  keyframe~ : Bool = false,
) -> Int32 {
  match info {
    Media(kind=Audio, ..) => -1
    // Interleave new IDR and parity bytes. Reserve the higher video
    // rank for a stream whose last fresh STREAM frame has been built.
    Media(kind=Video, is_keyframe=true, ..) =>
      if keyframe {
        -3
      } else {
        keyframe_retry_priority
      }
    Media(kind=Video, temporal_id=b'\x00', ..) => -5
    Media(kind=Video, temporal_id=b'\x01', ..) => -6
    Media(kind=Video, ..) => -7
    Media(kind=Data, auxiliary_event=true, sub~, object_id~, ..) => {
      // Only the first object of a room IDR parity group can outrank a
      // delta repair. A rebound subscription may still have old streams.
      guard object_id == 0UL &&
        relay.subscription_track(peer, sub.req_id) is Some(track) &&
        (
          track.name == b"events-lc-idr-v1" ||
          track.name == b"events-lc-idr-v2" ||
          track.name == b"events-lc-idr-v1-sframe" ||
          track.name == b"events-lc-idr-v2-sframe"
        ) &&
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
    slot.recovery = Inactive
    slot.single_delta = false
    slot.delta_expiry_ms = 0UL
    return
  }
  let info = relay.peer_stream_info(self.peer_id, slot.pacer_sid)
  if self.policy.rank {
    let keyframe = self.policy.keyframe
    if keyframe && info is Media(kind=Video, is_keyframe=true, ..) {
      slot.recovery = AwaitFin
    }
    let rank = media_stream_priority(relay, self.peer_id, info, keyframe~)
    if rank != 0 {
      sess.set_stream_priority(slot.quic_sid, rank)
    }
  }
  if self.policy.expire {
    slot.single_delta = delta_candidate(info)
    slot.delta_expiry_ms = media_stream_expiry(info)
  }
}

///|
/// A queued FIN alone says nothing about packetization. After the observer
/// sees the first FIN, this stream can only retransmit. Change its rank
/// from the pump, never by re-entering MoonQUIC from the observer.
fn ActivePeerConn::refresh_keyframe(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
  relay : @relay.RelayEngine,
  slot : OutUniTrack,
) -> Unit {
  guard slot.fin_written && slot.unacked_bytes > 0 else { return }
  let info = relay.peer_stream_info(self.peer_id, slot.pacer_sid)
  let current = info
    is Media(
      kind=Video,
      is_keyframe=true,
      last_piece=true,
      newer_keyframe=false,
      ..
    )
  if current && slot.recovery is Promoted {
    return
  }
  // A newer complete keyframe may still be in flight. Keep the old
  // reference reliable, but let it share ordinary video opportunities.
  slot.recovery = if current { Promoted } else { Inactive }
  sess.set_stream_priority(
    slot.quic_sid,
    if current {
      keyframe_retry_priority
    } else {
      -5
    },
  )
  if self.media_trace is Some(trace) {
    trace.keyframe_priority(slot.quic_sid, current)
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
