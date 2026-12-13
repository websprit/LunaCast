///|
/// Diagnostics for the two WebTransport camera publishers in the netem
/// benchmark. Only synthetic numeric labels and transport timings leave
/// the process. No payload, key, namespace, token or address is recorded.
let media_trace_enabled : Bool = @env.get_env_var("LUNACAST_TRACE_MEDIA") ==
  Some("1")

///|
priv struct MediaTrace {
  mut input_sid : UInt64
  // Same lifetime and upper bound as the connection's out_uni slots.
  streams : Map[UInt64, MediaTransfer]
}

///|
priv struct MediaTransfer {
  source : Int32
  group_id : UInt64
  object_id : UInt64
  mut ambiguous : Bool
  mut first_ms : UInt64
  mut last_ms : UInt64
  mut new_bytes : UInt64
  mut repeat_bytes : UInt64
  mut repeats : UInt64
  mut promoted : Bool
}

///|
fn MediaTrace::new() -> MediaTrace {
  { input_sid: 0UL, streams: Map([]), }
}

///|
fn ActivePeerConn::observe_media(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
) -> Unit {
  let trace = self.media_trace
  let keyframe = self.policy.keyframe
  guard keyframe || trace is Some(_) else { return }
  // Share the single transport callback without retaining the peer or
  // session. The bounded slot array also handles resets and eviction.
  let slots = self.out_uni
  sess.observe_streams(
    Some(fn(sid, _, length, fin, repeat) {
      if keyframe && fin && !repeat {
        for slot in slots {
          if slot.quic_sid == sid {
            if slot.recovery is AwaitFin {
              slot.recovery = FinSent
            }
            break
          }
        }
      }
      if trace is Some(t) && t.streams.get(sid) is Some(tx) {
        tx.record(length, repeat, @env.now())
        if tx.promoted && repeat && length > 0 && !tx.ambiguous {
          println(
            "LUNA_IDR_PRIORITY \{tx.source} \{tx.group_id} \{tx.object_id} \{sid} retry",
          )
        }
      }
    }),
  )
}

///|
fn MediaTrace::keyframe_priority(
  self : MediaTrace,
  sid : UInt64,
  promoted : Bool,
) -> Unit {
  guard self.streams.get(sid) is Some(tx) && !tx.ambiguous else { return }
  tx.promoted = promoted
  let stage = if promoted { "promote" } else { "demote" }
  println(
    "LUNA_IDR_PRIORITY \{tx.source} \{tx.group_id} \{tx.object_id} \{sid} \{stage}",
  )
}

///|
fn MediaTransfer::record(
  self : MediaTransfer,
  length : Int32,
  repeat : Bool,
  at : UInt64,
) -> Unit {
  guard !self.ambiguous && length > 0 else { return }
  if self.first_ms == 0UL {
    self.first_ms = at
  }
  self.last_ms = at
  if repeat {
    self.repeat_bytes += length.to_uint64()
    self.repeats += 1UL
  } else {
    self.new_bytes += length.to_uint64()
  }
}

///|
fn MediaTrace::ingest(
  self : MediaTrace,
  session : @session.MoqtSession,
  ch : @wire.ObjectChunk,
) -> Unit {
  guard ch.delivery == @wire.Subgroup &&
    ch.status == @wire.obj_status_normal &&
    (ch.is_first() || ch.is_last()) &&
    session.rx_track_for_alias(ch.track_alias) is Some(track) else {
    return
  }
  let source = benchmark_video_source(track)
  guard source != 0 else { return }
  let at = @env.now()
  if ch.is_first() {
    println(
      "LUNA_MEDIA \{at} \{source} \{ch.group_id} \{ch.object_id} in_first \{self.input_sid}",
    )
  }
  if ch.is_last() {
    println(
      "LUNA_MEDIA \{at} \{source} \{ch.group_id} \{ch.object_id} in_last \{self.input_sid}",
    )
  }
}

///|
/// Only the one-object-per-stream camera path has an unambiguous
/// association between a STREAM frame and a media object. Keep a marker
/// until retirement so a third object cannot be attributed to this SID.
fn MediaTrace::begin_stream(
  self : MediaTrace,
  sid : UInt64,
  source : Int32,
  group_id : UInt64,
  object_id : UInt64,
) -> Bool {
  if self.streams.get(sid) is Some(existing) {
    existing.ambiguous = true
    return false
  }
  self.streams[sid] = {
    source,
    group_id,
    object_id,
    ambiguous: false,
    first_ms: 0UL,
    last_ms: 0UL,
    new_bytes: 0UL,
    repeat_bytes: 0UL,
    repeats: 0UL,
    promoted: false,
  }
  true
}

///|
fn MediaTrace::egress(
  self : MediaTrace,
  relay : @relay.RelayEngine,
  peer : @relay.PeerId,
  slot : OutUniTrack,
  first : Bool,
) -> Unit {
  let sid = slot.quic_sid
  guard relay.peer_stream_info(peer, slot.pacer_sid)
    is Media(sub~, kind=Video, group_id~, object_id~, last_piece~, ..) else {
    return
  }
  if first {
    guard relay.subscription_track(peer, sub.req_id) is Some(track) else {
      return
    }
    let source = benchmark_video_source(track)
    guard source != 0 && self.begin_stream(sid, source, group_id, object_id) else {
      return
    }
    println(
      "LUNA_MEDIA \{@env.now()} \{source} \{group_id} \{object_id} out_first \{sid}",
    )
  }
  if last_piece && self.streams.get(sid) is Some(tx) && !tx.ambiguous {
    println(
      "LUNA_MEDIA \{@env.now()} \{tx.source} \{group_id} \{object_id} out_last \{sid}",
    )
  }
}

///|
fn MediaTrace::retire(self : MediaTrace, sid : UInt64) -> MediaTransfer? {
  guard self.streams.get(sid) is Some(tx) else { return None }
  self.streams.remove(sid)
  if tx.ambiguous {
    None
  } else {
    Some(tx)
  }
}

///|
/// Drain means FIN was submitted and the backend reports no buffered
/// bytes. It does not imply delivery of the FIN or a successful draw.
fn MediaTrace::finish(
  self : MediaTrace,
  sid : UInt64,
  dropped : Bool,
  expired~ : Bool = false,
) -> Unit {
  guard self.retire(sid) is Some(tx) else { return }
  let stage = if expired {
    "expire"
  } else if dropped {
    "drop"
  } else {
    "drain"
  }
  println(
    "LUNA_MEDIA \{@env.now()} \{tx.source} \{tx.group_id} \{tx.object_id} \{stage} \{sid}",
  )
  if tx.first_ms != 0UL {
    println(
      "LUNA_TX \{tx.source} \{tx.group_id} \{tx.object_id} \{sid} \{tx.first_ms} \{tx.last_ms} \{tx.new_bytes} \{tx.repeat_bytes} \{tx.repeats}",
    )
  }
}
