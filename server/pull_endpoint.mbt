///|
/// Borrow a transport only while submitting or completing one request.
/// The request table keeps IDs and shared waiter lists, never sockets.
priv struct PullEndpoint {
  peer_id : @relay.PeerId
  moqt : @session.MoqtSession
  upstream_pulls : Array[UpstreamPull]
  additional_tracks : Set[Bytes]
  req_streams : Array[(UInt64, SubStreamKind)]
  stream_grants : Array[StreamAuthGrant]
  is_mesh : Bool
  auth : AuthVerifier
  open : () -> UInt64?
  reset : (UInt64) -> Unit
  flush : () -> Unit
}

///|
fn ActivePeerConn::pull_endpoint(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
  now_us : Int64,
) -> PullEndpoint {
  {
    peer_id: self.peer_id,
    moqt: self.moqt,
    upstream_pulls: self.upstream_pulls,
    additional_tracks: self.additional_tracks,
    req_streams: self.req_streams,
    stream_grants: self.stream_grants,
    is_mesh: self.is_mesh,
    auth: self.auth,
    open: () => {
      if self.closed || !sess.is_active() {
        None
      } else {
        self.open_app_bidi_stream(sess)
      }
    },
    reset: sid => sess.reset(sid, @wire.err_internal_error),
    flush: () => self.flush_moqt(sess, now_us),
  }
}

///|
fn ActiveWsPeer::pull_endpoint(self : ActiveWsPeer) -> PullEndpoint {
  {
    peer_id: self.peer_id,
    moqt: self.moqt,
    upstream_pulls: self.upstream_pulls,
    additional_tracks: self.additional_tracks,
    req_streams: self.req_streams,
    stream_grants: self.stream_grants,
    is_mesh: false,
    auth: self.auth,
    open: () => {
      if self.moqt.state() != Established ||
        self.next_srv_bidi > 0x3FFF_FFFF_FFFF_FFFCUL {
        return None
      }
      let sid = self.next_srv_bidi
      self.next_srv_bidi += 4UL
      Some(sid)
    },
    // No transport stream is allocated until the first StreamData frame.
    reset: _ => (),
    flush: self.wake_rx_fn,
  }
}

///|
fn pull_endpoint(
  peer : @relay.PeerId,
  now_us : Int64,
  find : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)?,
  sockets : Map[@relay.PeerId, ActiveWsPeer],
) -> PullEndpoint? {
  if find(peer) is Some((pc, sess)) {
    Some(pc.pull_endpoint(sess, now_us))
  } else if sockets.get(peer) is Some(wp) {
    Some(wp.pull_endpoint())
  } else {
    None
  }
}

///|
fn pending_pull(
  tid : @relay.TrackId,
  lookup : (@relay.TrackId) -> (ActivePeerConn, UInt64)?,
  sockets : Map[@relay.PeerId, ActiveWsPeer],
) -> UpstreamPull? {
  if lookup(tid) is Some((pc, sid)) {
    for pull in pc.upstream_pulls {
      if pull.srv_bsid == sid && !pull.additional {
        return Some(pull)
      }
    }
  }
  for _, wp in sockets {
    for pull in wp.upstream_pulls {
      if pull.track_id == tid && !pull.additional {
        return Some(pull)
      }
    }
  }
  None
}
