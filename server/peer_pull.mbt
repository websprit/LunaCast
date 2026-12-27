///|
priv struct PullWaiter {
  peer : @relay.PeerId
  stream : UInt64
  request : UInt64
  tx_alias : UInt64
  include_props : Bool
  started_ms : UInt64
  // Loopback consumers have no MOQT request stream of their own.
  sibling : @async.Queue[Result[Unit, UInt64]]?
  retry : RetrySubscription?
}

///|
fn add_pull_waiter(pending : UpstreamPull, waiter : PullWaiter) -> Bool {
  if pending.additional {
    return false
  }
  pending.waiters.push(waiter)
  true
}

///|
fn PullWaiter::complete_sibling(
  self : PullWaiter,
  result : Result[Unit, UInt64],
) -> Bool {
  guard self.sibling is Some(channel) else { return false }
  ignore(channel.try_put(result) catch { _ => false })
  true
}

///|
priv struct UpstreamPull {
  additional : Bool
  srv_bsid : UInt64
  track_id : @relay.TrackId
  track : @wire.FullTrackName
  filter : @wire.LocationFilter
  started_ms : UInt64
  deadline_ms : UInt64
  routes : PullRoutes
  waiters : Array[PullWaiter]
}

///|
/// One request per matching publisher, one list of downstream waiters.
/// Store peer IDs, never connection references, so a dropped publisher
/// cannot keep the worker or the rest of a fan-out alive.
priv struct PullRoutes {
  mut primary : @relay.PeerId
  active : Map[@relay.PeerId, UInt64]
  tried : Set[@relay.PeerId]
  mut refusal : UInt64
  mut retry_ms : UInt64
}

///|
/// A negative answer describes one publisher. Report a missing track only
/// when every reachable candidate could be checked and declined it.
fn retryable_pull_error(code : UInt64) -> Bool {
  code == @wire.req_err_does_not_exist ||
  code == @wire.req_err_timeout ||
  code == @wire.req_err_unavailable ||
  code == @wire.req_err_excessive_load
}

///|
fn aggregate_pull_error(previous : UInt64, code : UInt64) -> UInt64 {
  if previous == @wire.req_err_does_not_exist ||
    code == @wire.req_err_unauthorized ||
    (retryable_pull_error(previous) && code == @wire.req_err_excessive_load) {
    code
  } else {
    previous
  }
}

///|
let pull_probe_ms : UInt64 = 500UL

///|
/// All candidates share the same deadline, independent of registration order.
let upstream_pull_timeout_ms : UInt64 = 2500UL

///|
let max_pull_candidates : Int32 = 128

///|
fn PullEndpoint::start_pull(
  self : PullEndpoint,
  tid : @relay.TrackId,
  track : @wire.FullTrackName,
  filter : @wire.LocationFilter,
  now_ms : UInt64,
  additional~ : Bool = false,
  flush~ : Bool = true,
  prior? : UpstreamPull,
  skipped? : @relay.PeerId,
) -> UpstreamPull? {
  guard self.upstream_pulls.length() < max_upstream_pulls_per_conn &&
    self.req_streams.length() < max_req_streams_per_conn &&
    (self.open)() is Some(srv_bsid) else {
    return None
  }
  // The full range is identical to no filter upstream. Some live
  // publishers treat an explicit zero start as a request for group 1.
  let upstream_filter = if filter.filter_type == @wire.loc_filter_absolute_start &&
    filter.start_group == 0UL &&
    filter.start_object == 0UL {
    { ..filter, filter_type: @wire.loc_filter_none, }
  } else {
    filter
  }
  let params : Array[@wire.MessageParam] = [
    {
      ptype: @wire.param_location_filter,
      value: @wire.LocFilter(upstream_filter),
    },
  ]
  if !self.moqt.send_request(
      srv_bsid,
      @wire.ControlMsg::Subscribe(
        request_id=self.moqt.next_request_id(),
        track~,
        params~,
      ),
    ) {
    (self.reset)(srv_bsid)
    return None
  }
  let pull : UpstreamPull = match prior {
    Some(prev) => { ..prev, srv_bsid, }
    None =>
      {
        srv_bsid,
        additional,
        track_id: tid,
        track,
        filter,
        started_ms: now_ms,
        deadline_ms: now_ms + upstream_pull_timeout_ms,
        routes: {
          primary: self.peer_id,
          active: Map([]),
          tried: Set([]),
          refusal: if skipped is Some(_) {
            @wire.req_err_excessive_load
          } else {
            @wire.req_err_does_not_exist
          },
          retry_ms: now_ms + pull_probe_ms,
        },
        waiters: [],
      }
  }
  if skipped is Some(peer) {
    pull.routes.tried.insert(peer)
  }
  pull.routes.tried.insert(self.peer_id)
  pull.routes.active[self.peer_id] = srv_bsid
  self.upstream_pulls.push(pull)
  if flush {
    (self.flush)()
  }
  Some(pull)
}

///|
/// Try all currently known sources (§7.7), at most once per publisher.
/// Losing one request must not tear down another candidate's waiters.
fn UpstreamPull::ask_publishers(
  self : UpstreamPull,
  relay : @relay.RelayEngine,
  now_us : Int64,
  find : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)?,
  sockets : Map[@relay.PeerId, ActiveWsPeer],
) -> Unit {
  let routes = self.routes
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  if now_ms >= self.deadline_ms {
    return
  }
  for peer in relay.pending_pull_publishers(self.track_id) {
    if routes.tried.contains(peer) {
      continue
    }
    if routes.tried.length() >= max_pull_candidates {
      routes.refusal = @wire.req_err_excessive_load
      break
    }
    routes.tried.insert(peer)
    guard pull_endpoint(peer, now_us, find, sockets) is Some(other) &&
      !other.upstream_pulls.any(p => {
        p.track_id == self.track_id && !p.additional
      }) &&
      other.start_pull(
        self.track_id,
        self.track,
        self.filter,
        now_ms,
        prior=self,
      )
      is Some(_) else {
      routes.refusal = @wire.req_err_excessive_load
      continue
    }
  }
}

///|
/// Shared branches keep one waiter list. A timer for the last viewer must
/// release every publisher lane without waiting for the upstream deadline.
fn UpstreamPull::orphaned(
  self : UpstreamPull,
  relay : @relay.RelayEngine,
) -> Bool {
  !self.waiters.is_empty() &&
  !self.waiters.any(w => {
    relay.subscription_track(w.peer, w.request) == Some(self.track)
  })
}

///|
/// The caller has removed its own request. Cancel outstanding contenders
/// before releasing replies to the viewers. Late responses find no entry.
fn UpstreamPull::cancel_remaining(
  self : UpstreamPull,
  now_us : Int64,
  find : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)?,
  sockets : Map[@relay.PeerId, ActiveWsPeer],
  shutdown~ : Bool = false,
) -> Unit {
  for peer, sid in self.routes.active {
    guard pull_endpoint(peer, now_us, find, sockets) is Some(other) else {
      continue
    }
    for i, record in other.upstream_pulls {
      if record.srv_bsid == sid && record.track_id == self.track_id {
        ignore(other.upstream_pulls.remove(i))
        if !shutdown {
          ignore(other.moqt.cancel_request(sid))
          (other.flush)()
        }
        break
      }
    }
  }
  self.routes.active.clear()
}

///|
fn ActivePeerConn::retry_pull(
  self : ActivePeerConn,
  pull : UpstreamPull,
  relay : @relay.RelayEngine,
  now_us : Int64,
  find : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)?,
  silent~ : Bool = false,
  refusal~ : UInt64 = @wire.req_err_unavailable,
) -> Bool {
  pull.retry(
    self.peer_id,
    self.ws_peers,
    relay,
    now_us,
    find,
    silent~,
    refusal~,
  )
}

///|
fn UpstreamPull::retry(
  pull : UpstreamPull,
  source : @relay.PeerId,
  sockets : Map[@relay.PeerId, ActiveWsPeer],
  relay : @relay.RelayEngine,
  now_us : Int64,
  find : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)?,
  silent~ : Bool = false,
  refusal~ : UInt64 = @wire.req_err_unavailable,
) -> Bool {
  if pull.additional {
    return false
  }
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  let routes = pull.routes
  if now_ms >= pull.deadline_ms {
    return false
  }
  if silent && source != routes.primary {
    return false
  }
  if !silent {
    routes.refusal = aggregate_pull_error(routes.refusal, refusal)
  }
  let count = routes.active.length()
  routes.retry_ms = now_ms + pull_probe_ms
  pull.ask_publishers(relay, now_us, find, sockets)
  // Keep concurrently solicited publishers alive. Retire a silent sole
  // source only when a newly announced replacement actually opened.
  if silent && (count != 1 || routes.active.length() == count) {
    return false
  }
  if source != routes.primary {
    routes.active.remove(source)
    return !routes.active.is_empty()
  }
  let moved = relay.retry_pending_pull(pull.track_id, source, [], peer => {
    if !routes.active.contains(peer) {
      return false
    }
    routes.primary = peer
    true
  })
  if moved {
    routes.active.remove(source)
  }
  moved
}
