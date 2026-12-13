///|
/// QUIC can deliver STOP_SENDING before the first request byte. In addition,
/// both raw and WT request data are dispatched after the uni stream pass.
fn ActivePeerConn::on_peer_stopped(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
  relay : @relay.RelayEngine,
  sid : UInt64,
  code : UInt64,
  now_us : Int64,
) -> Unit {
  // A FETCH reply has its own unidirectional stream outside the pacer.
  if self.repair_replies.search(sid) is Some(i) {
    ignore(self.repair_replies.remove(i))
    sess.reset(sid, code)
    return
  }
  // Remember only peer bidi stream IDs. QUIC never reuses them. Bound
  // stale notifications for already released streams and ignore repeats.
  if (sid & 3UL) == 0UL &&
    self.wt_session_id != Some(sid) &&
    !self.stopped_bidi.contains(sid) {
    if self.stopped_bidi.length() >= max_req_streams_per_conn {
      ignore(self.stopped_bidi.remove(0))
    }
    self.stopped_bidi.push(sid)
  }
  // STOP_SENDING cancels only this subgroup. Drop its pacer mapping
  // before another object can be written to a shut-down stream.
  for i, slot in self.out_uni {
    if slot.quic_sid == sid {
      ignore(self.out_uni.remove(i))
      if self.media_trace is Some(trace) {
        trace.finish(sid, true)
      }
      relay.on_peer_stream_evicted(self.peer_id, slot.pacer_sid)
      sess.reset(sid, code)
      break
    }
  }
  if !self.is_wt {
    self.moqt.on_stop_sending(sid)
  } else if sid == 3UL || sid == 7UL || sid == 11UL {
    // RFC 9114 §6.2.1: STOP_SENDING on server-initiated HTTP/3 critical uni streams (3/7/11).
    sess.close(
      @webtransport_h3.h3_closed_critical_stream,
      b"peer stopped HTTP/3 critical stream",
      now_us,
      application=true,
    )
    self.closed = true
  } else if self.wt_session_id is Some(wsid) && sid != wsid {
    self.moqt.on_stop_sending(sid)
  }
}
