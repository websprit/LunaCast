///|
/// Reconcile `sess.buffered(quic_sid)` against `OutUniTrack.unacked_bytes` and pump ready objects
/// out of `RelayEngine::poll_peer_next` into `sess`!
fn ActivePeerConn::pump_media_out(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
  relay : @relay.RelayEngine,
  now_ms : UInt64,
) -> Unit {
  if self.closed || self.moqt.state() != @session.Established {
    return
  }
  // 1. Feed back real QUIC send-buffer drain progress to `PeerPacer`!
  let refresh_deadlines = self.policy.expire &&
    !self.out_uni.is_empty() &&
    self.delivery_timeouts_changed(relay)
  let mut refresh_keyframes = false
  let mut idx = 0
  while idx < self.out_uni.length() {
    let slot = self.out_uni[idx]
    let cur_buf = sess.buffered(slot.quic_sid).to_int()
    if cur_buf < slot.unacked_bytes {
      let drained = slot.unacked_bytes - cur_buf
      slot.unacked_bytes = cur_buf
      relay.on_peer_stream_acked(self.peer_id, slot.pacer_sid, drained)
    }
    if slot.single_delta &&
      slot.delta_due(relay, self.peer_id, now_ms, refresh_deadlines) {
      self.retire_delta(sess, relay, slot)
      ignore(self.out_uni.remove(idx))
    } else if slot.fin_written && slot.unacked_bytes == 0 {
      if self.media_trace is Some(trace) {
        trace.finish(slot.quic_sid, false)
      }
      ignore(self.out_uni.remove(idx))
    } else {
      if slot.recovery is (FinSent | Promoted) {
        refresh_keyframes = true
      }
      idx += 1
    }
  }
  // A newer IDR can leave the pacer during this same pump. Decide
  // after draining it, but still before the transport polls again.
  defer (if refresh_keyframes {
    for slot in self.out_uni {
      if slot.recovery is (FinSent | Promoted) {
        self.refresh_keyframe(sess, relay, slot)
      }
    }
  })

  // 2. Enforce optional JWT `rate` token-bucket cap before pumping media onto QUIC.
  self.media_rate.refill(self.max_bitrate_bps, now_ms)
  if !self.media_rate.can_send() {
    let mut r_ops = 0
    while r_ops < 32 {
      match relay.poll_peer_reset_only(self.peer_id, now_ms~) {
        ResetStream(stream_id=psid, code~) => {
          r_ops += 1
          let mut s_i = 0
          while s_i < self.out_uni.length() {
            if self.out_uni[s_i].pacer_sid == psid {
              let slot = self.out_uni.remove(s_i)
              if self.media_trace is Some(trace) {
                trace.finish(slot.quic_sid, true)
              }
              let wire_code = if self.is_wt {
                @webtransport_h3.wt_app_code_to_h3(code.to_uint())
              } else {
                code
              }
              sess.reset(slot.quic_sid, wire_code)
              break
            }
            s_i += 1
          }
        }
        _ => break
      }
    }
    return
  }

  // 3. Pull zero-alloc `PacerOp`s from `RelayEngine` and emit onto QUIC / WebTransport!
  let mut ops = 0
  while ops < 64 {
    if !self.media_rate.can_send() {
      break
    }
    match relay.poll_peer_next(self.peer_id, now_ms) {
      Idle => break
      SendDatagram(dg_view) => {
        ops += 1
        self.media_rate.charge(dg_view.length())
        if self.is_wt {
          if self.wt_session_id is Some(wsid) &&
            (Some(@webtransport_h3.encode_datagram(wsid, dg_view)) catch {
              _ => None
            })
            is Some(wt_dg) {
            ignore(sess.send_datagram(wt_dg))
          }
        } else {
          ignore(sess.send_datagram(shared_or_owned_bytes(dg_view)))
        }
      }
      ResetStream(stream_id=psid, code~) => {
        ops += 1
        let mut s_i = 0
        while s_i < self.out_uni.length() {
          if self.out_uni[s_i].pacer_sid == psid {
            let slot = self.out_uni.remove(s_i)
            if self.media_trace is Some(trace) {
              trace.finish(slot.quic_sid, true)
            }
            let wire_code = if self.is_wt {
              @webtransport_h3.wt_app_code_to_h3(code.to_uint())
            } else {
              code
            }
            sess.reset(slot.quic_sid, wire_code)
            break
          }
          s_i += 1
        }
      }
      SendSubgroupObject(stream_id=psid, prefix~, payload~, fin~) => {
        ops += 1
        let mut slot_idx = -1
        for k = 0; k < self.out_uni.length(); k = k + 1 {
          if self.out_uni[k].pacer_sid == psid {
            slot_idx = k
            break
          }
        }
        let fresh = slot_idx < 0
        if fresh {
          if self.out_uni.length() >= max_out_uni_per_conn {
            let evicted = self.out_uni.remove(0)
            if self.media_trace is Some(trace) {
              trace.finish(evicted.quic_sid, true)
            }
            relay.on_peer_stream_evicted(self.peer_id, evicted.pacer_sid)
            let wire_code = if self.is_wt {
              @webtransport_h3.wt_app_code_to_h3(
                @wire.reset_delivery_timeout.to_uint(),
              )
            } else {
              @wire.reset_delivery_timeout
            }
            sess.reset(evicted.quic_sid, wire_code)
          }
          let (qsid, hdr_bytes) = self.open_app_uni_stream(sess)
          self.out_uni.push({
            pacer_sid: psid,
            quic_sid: qsid,
            unacked_bytes: hdr_bytes,
            fin_written: false,
            recovery: Inactive,
            single_delta: false,
            delta_expiry_ms: 0UL,
          })
          slot_idx = self.out_uni.length() - 1
        }
        let slot = self.out_uni[slot_idx]
        let total_w = prefix.length() + payload.length()
        self.media_rate.charge(total_w)
        // Zero-copy shared payload queueing: `moonquic` `Sender::queue_stream` stores immutable
        // `Bytes` references in `held.parts` and coalesces adjacent parts into full-MTU `STREAM`
        // frames during `materialize`, so all `N` subscribers share the exact same `payload`
        // buffer without `N` per-subscriber payload copies!
        if prefix.length() > 0 {
          sess.write(
            slot.quic_sid,
            prefix.to_owned(),
            fin=fin && payload.length() == 0,
          )
        }
        if payload.length() > 0 || (fin && prefix.length() == 0) {
          sess.write(slot.quic_sid, shared_or_owned_bytes(payload), fin~)
        }
        if (self.policy.rank || self.policy.expire) && prefix.length() > 0 {
          self.classify_media(sess, relay, slot, fresh)
        }
        if self.media_trace is Some(trace) && total_w > 0 {
          trace.egress(relay, self.peer_id, slot, prefix.length() > 0)
        }
        if fin {
          slot.fin_written = true
        }
        let cur_buf = sess.buffered(slot.quic_sid).to_int()
        let prev_unacked = slot.unacked_bytes
        let expected_unacked = prev_unacked + total_w
        if cur_buf < expected_unacked {
          relay.on_peer_stream_acked(
            self.peer_id,
            psid,
            expected_unacked - cur_buf,
          )
          slot.unacked_bytes = cur_buf
        } else {
          slot.unacked_bytes = expected_unacked
        }
        if slot.fin_written && slot.unacked_bytes == 0 {
          if self.media_trace is Some(trace) {
            trace.finish(slot.quic_sid, false)
          }
          ignore(self.out_uni.remove(slot_idx))
        }
      }
    }
  }
}
