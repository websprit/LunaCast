///|
/// Dynamic WebTransport session-level flow-control credit replenishment
/// (`draft-ietf-webtrans-http3-17` §5.3: `WT_MAX_DATA`, `WT_MAX_STREAMS`).
///
/// Only active when `self.max_sessions > 1UL` (when `max_sessions == 1UL`, flow-control capsules
/// are disabled per §5.1 and zero capsules are emitted). Replenishment fires automatically once
/// half of the advertised window has been consumed, or immediately upon `WT_*_BLOCKED` when
/// headroom exists.

///|
fn H3WebTransportServer::replenish_wt_credits(
  self : H3WebTransportServer,
  session_id : UInt64,
  consumed_bytes : Int32,
  closed_uni : Bool,
  closed_bidi : Bool,
) -> Unit {
  if self.closed || self.max_sessions <= 1UL || !self.peer_wt_flow_control {
    return
  }
  guard self.stream_get(session_id) is Some(WtConnectActive(st)) else { return }
  if consumed_bytes > 0 {
    let add = consumed_bytes.to_uint64()
    if MAX_VARINT - st.local_rx_data_consumed >= add {
      st.local_rx_data_consumed += add
    } else {
      st.local_rx_data_consumed = MAX_VARINT
    }
    let half_win = default_wt_initial_max_data / 2UL
    if st.local_rx_data_consumed + half_win >= st.local_max_data_sent &&
      st.local_max_data_sent < MAX_VARINT {
      let next_lim = if MAX_VARINT - st.local_rx_data_consumed >=
        default_wt_initial_max_data {
        st.local_rx_data_consumed + default_wt_initial_max_data
      } else {
        MAX_VARINT
      }
      if next_lim > st.local_max_data_sent {
        st.local_max_data_sent = next_lim
        ignore(self.send_wt_max_data(session_id, next_lim))
      }
    }
  }
  if closed_uni {
    if st.local_closed_uni_streams < MAX_WT_STREAMS {
      st.local_closed_uni_streams += 1UL
    }
    let half_uni = default_wt_initial_max_streams_uni / 2UL
    if st.local_closed_uni_streams + half_uni >= st.local_max_streams_uni_sent &&
      st.local_max_streams_uni_sent < MAX_WT_STREAMS {
      let next_uni = if MAX_WT_STREAMS - st.local_closed_uni_streams >=
        default_wt_initial_max_streams_uni {
        st.local_closed_uni_streams + default_wt_initial_max_streams_uni
      } else {
        MAX_WT_STREAMS
      }
      if next_uni > st.local_max_streams_uni_sent {
        st.local_max_streams_uni_sent = next_uni
        ignore(self.send_wt_max_streams(session_id, is_bidi=false, next_uni))
      }
    }
  }
  if closed_bidi {
    if st.local_closed_bidi_streams < MAX_WT_STREAMS {
      st.local_closed_bidi_streams += 1UL
    }
    let half_bidi = default_wt_initial_max_streams_bidi / 2UL
    if st.local_closed_bidi_streams + half_bidi >=
      st.local_max_streams_bidi_sent &&
      st.local_max_streams_bidi_sent < MAX_WT_STREAMS {
      let next_bidi = if MAX_WT_STREAMS - st.local_closed_bidi_streams >=
        default_wt_initial_max_streams_bidi {
        st.local_closed_bidi_streams + default_wt_initial_max_streams_bidi
      } else {
        MAX_WT_STREAMS
      }
      if next_bidi > st.local_max_streams_bidi_sent {
        st.local_max_streams_bidi_sent = next_bidi
        ignore(self.send_wt_max_streams(session_id, is_bidi=true, next_bidi))
      }
    }
  }
}

///|
/// Respond to peer `WT_DATA_BLOCKED` / `WT_STREAMS_BLOCKED_*` capsules when un-sent credit exists.
fn H3WebTransportServer::on_wt_peer_blocked(
  self : H3WebTransportServer,
  st : ConnectStreamState,
  ctype : UInt64,
) -> Unit {
  if self.closed || self.max_sessions <= 1UL || !self.peer_wt_flow_control {
    return
  }
  if ctype == capsule_wt_data_blocked {
    let target = if MAX_VARINT - st.local_rx_data_consumed >=
      default_wt_initial_max_data {
      st.local_rx_data_consumed + default_wt_initial_max_data
    } else {
      MAX_VARINT
    }
    if target > st.local_max_data_sent {
      st.local_max_data_sent = target
      ignore(self.send_wt_max_data(st.session_id, target))
    }
  } else if ctype == capsule_wt_streams_blocked_uni {
    let target = if MAX_WT_STREAMS - st.local_closed_uni_streams >=
      default_wt_initial_max_streams_uni {
      st.local_closed_uni_streams + default_wt_initial_max_streams_uni
    } else {
      MAX_WT_STREAMS
    }
    if target > st.local_max_streams_uni_sent {
      st.local_max_streams_uni_sent = target
      ignore(self.send_wt_max_streams(st.session_id, is_bidi=false, target))
    }
  } else if ctype == capsule_wt_streams_blocked_bidi {
    let target = if MAX_WT_STREAMS - st.local_closed_bidi_streams >=
      default_wt_initial_max_streams_bidi {
      st.local_closed_bidi_streams + default_wt_initial_max_streams_bidi
    } else {
      MAX_WT_STREAMS
    }
    if target > st.local_max_streams_bidi_sent {
      st.local_max_streams_bidi_sent = target
      ignore(self.send_wt_max_streams(st.session_id, is_bidi=true, target))
    }
  }
}
