///|
priv struct PullWaiter {
  peer : @relay.PeerId
  stream : UInt64
  request : UInt64
  tx_alias : UInt64
  include_props : Bool
  started_ms : UInt64
}

///|
priv struct UpstreamPull {
  srv_bsid : UInt64
  track_id : @relay.TrackId
  track : @wire.FullTrackName
  filter : @wire.LocationFilter
  started_ms : UInt64
  deadline_ms : UInt64
  mut retry_ms : UInt64
  tried : Array[@relay.PeerId]
  waiters : Array[PullWaiter]
}

///|
/// One outstanding SUBSCRIBE per track, even during failover. Give the
/// original owner a head start. A replacement inherits the original deadline.
let pull_probe_ms : UInt64 = 500UL

///|
let max_pull_replacements : Int32 = 4

///|
/// Bound silent publishers to five response windows across all candidates.
/// Waiting for a missing announcement has its own RENDEZVOUS_TIMEOUT.
let upstream_pull_timeout_ms : UInt64 = pull_probe_ms *
  (max_pull_replacements + 1).to_uint64()

///|
fn ActivePeerConn::start_pull(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
  tid : @relay.TrackId,
  track : @wire.FullTrackName,
  filter : @wire.LocationFilter,
  now_us : Int64,
  now_ms : UInt64,
  prior? : UpstreamPull,
  skipped? : @relay.PeerId,
) -> UInt64? {
  guard !self.closed &&
    sess.is_active() &&
    self.upstream_pulls.length() < max_upstream_pulls_per_conn &&
    self.req_streams.length() < max_req_streams_per_conn &&
    self.open_app_bidi_stream(sess) is Some(srv_bsid) else {
    return None
  }
  let params : Array[@wire.MessageParam] = [
    { ptype: @wire.param_location_filter, value: @wire.LocFilter(filter), },
  ]
  if !self.moqt.send_request(
      srv_bsid,
      @wire.ControlMsg::Subscribe(
        request_id=self.moqt.next_request_id(),
        track~,
        params~,
      ),
    ) {
    sess.reset(srv_bsid, @wire.err_internal_error)
    return None
  }
  let pull : UpstreamPull = match prior {
    Some(prev) => { ..prev, srv_bsid, retry_ms: now_ms + pull_probe_ms, }
    None =>
      {
        srv_bsid,
        track_id: tid,
        track,
        filter,
        started_ms: now_ms,
        deadline_ms: now_ms + upstream_pull_timeout_ms,
        retry_ms: now_ms + pull_probe_ms,
        tried: if skipped is Some(peer) {
          [peer]
        } else {
          []
        },
        waiters: [],
      }
  }
  self.upstream_pulls.push(pull)
  self.flush_moqt(sess, now_us)
  Some(srv_bsid)
}

///|
fn ActivePeerConn::retry_pull(
  self : ActivePeerConn,
  pull : UpstreamPull,
  relay : @relay.RelayEngine,
  now_us : Int64,
  find : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)?,
) -> Bool {
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  if now_ms >= pull.deadline_ms || pull.tried.length() >= max_pull_replacements {
    pull.retry_ms = pull.deadline_ms
    return false
  }
  pull.retry_ms = now_ms + pull_probe_ms
  relay.retry_pending_pull(pull.track_id, self.peer_id, pull.tried, peer => {
    guard find(peer) is Some((next, sess)) &&
      next.find_inflight_pull(pull.track_id) is None &&
      next.start_pull(
        sess,
        pull.track_id,
        pull.track,
        pull.filter,
        now_us,
        now_ms,
        prior=pull,
      )
      is Some(_) else {
      return false
    }
    pull.tried.push(self.peer_id)
    true
  })
}
