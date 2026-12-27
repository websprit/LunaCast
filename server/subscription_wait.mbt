///|
/// Preserve the subscriber's original deadline across local and sibling
/// lookups. A zero timeout permits one lookup of a known remote route.
fn new_subscription_wait(
  stream_id : UInt64,
  request_id : UInt64,
  track : @wire.FullTrackName,
  params : Array[@wire.MessageParam],
  created_ms : UInt64,
  is_cascade_wait : Bool,
) -> PendingRendezvous? {
  let mut timeout = 0UL
  for param in params {
    if param.ptype == @wire.param_rendezvous_timeout &&
      param.value is @wire.VarInt(ms) {
      timeout = UInt64::min(ms, 30_000UL)
    }
  }
  let explicit_wait = timeout != 0UL
  if !explicit_wait && !is_cascade_wait {
    return None
  }
  Some({
    stream_id,
    request_id,
    track,
    params,
    created_ms,
    deadline_ms: created_ms + (if explicit_wait { timeout } else { 5000UL }),
    explicit_wait,
    is_cascade_wait,
    retry_ms: 0UL,
  })
}

///|
/// A publisher's negative reply is authoritative for this candidate. Wait
/// for a new announcement without hammering the same publisher. A route
/// without a track binding is only a hint. Recheck it at a bounded rate in
/// case a notification is lost. Authorization and load failures are final.
fn PendingRendezvous::defer_lookup(
  self : PendingRendezvous,
  code : UInt64,
  now_ms : UInt64,
  authoritative : Bool,
) -> Bool {
  if !self.explicit_wait ||
    now_ms >= self.deadline_ms ||
    (
      code != @wire.req_err_timeout &&
      code != @wire.req_err_unavailable &&
      code != @wire.req_err_does_not_exist
    ) {
    return false
  }
  self.is_cascade_wait = false
  self.retry_ms = if authoritative && code == @wire.req_err_does_not_exist {
    self.deadline_ms
  } else {
    now_ms + 200UL
  }
  true
}

///|
/// Keep just the request tables, without retaining a socket or a worker
/// from an upstream publisher. Revalidation runs through the ordinary
/// rendezvous path for both QUIC and QMUX.
priv struct RetrySubscription {
  wait : PendingRendezvous
  pending : Array[PendingRendezvous]
  streams : Array[(UInt64, SubStreamKind)]
}

///|
fn SubscriptionPeer::retry_subscription(
  self : SubscriptionPeer,
  stream : UInt64,
  request : UInt64,
  track : @wire.FullTrackName,
  params : Array[@wire.MessageParam],
  start : UInt64,
) -> RetrySubscription? {
  guard new_subscription_wait(stream, request, track, params, start, false)
    is Some(wait) else {
    return None
  }
  Some({ wait, pending: self.pending_rendezvous, streams: self.req_streams, })
}

///|
fn RetrySubscription::requeue(
  self : RetrySubscription,
  code : UInt64,
  now_ms : UInt64,
) -> Bool {
  if self.pending.length() >= max_rendezvous_per_conn ||
    !self.wait.defer_lookup(code, now_ms, true) {
    return false
  }
  for i, entry in self.streams {
    if entry.0 == self.wait.stream_id &&
      entry.1 is SubSubscribe(rid) &&
      rid == self.wait.request_id {
      ignore(self.streams.remove(i))
      self.pending.push(self.wait)
      return true
    }
  }
  false
}

///|
fn WorkerRuntime::new_subscription_source(
  self : WorkerRuntime,
  prefix : @wire.TrackNamespace,
) -> Unit {
  self.refresh_subscription_sources(ns => {
    segments_has_prefix(prefix.parts, ns.parts)
  })
}

///|
/// Wake each pending lookup at most once, including when a snapshot repairs
/// many missed announcements at the same time.
fn WorkerRuntime::refresh_subscription_sources(
  self : WorkerRuntime,
  matches : (@wire.TrackNamespace) -> Bool,
) -> Unit {
  for _, (track, changed) in self.selecting_sources {
    if matches(track.track_ns) {
      ignore(changed.try_put(()) catch { _ => false })
    }
  }
  let refresh = fn(queue : Array[PendingRendezvous]) {
    for wait in queue {
      if wait.retry_ms != 0UL && matches(wait.track.track_ns) {
        wait.retry_ms = 0UL
      }
    }
  }
  for _, pc in self.conns {
    refresh(pc.pending_rendezvous)
  }
  for _, pc in self.mesh_conns {
    refresh(pc.pending_rendezvous)
  }
  for _, wp in self.ws_peers {
    refresh(wp.pending_rendezvous)
  }
}

///|
/// Both loopback server and local candidate use the same bounded wait.
async fn WorkerRuntime::wait_for_sibling_owner(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  track : @wire.FullTrackName,
  req : UInt64,
) -> Result[Unit, UInt64] {
  match self.subscribe_sibling(track, req, ctx.clock.now_us()) {
    Ok(None) => Ok(())
    Ok(Some(reply)) =>
      queue_get_timeout(reply, upstream_pull_timeout_ms.to_int() + 200).unwrap_or(
        Err(@wire.req_err_timeout),
      )
    Err(code) => Err(code)
  }
}

///|
/// A slow upstream request can have several viewers with different budgets.
/// Remove only the expired viewer, leaving other waiters and their aliases.
fn UpstreamPull::expire_waiters(
  self : UpstreamPull,
  relay : @relay.RelayEngine,
  now_us : Int64,
  find : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)?,
  sockets : Map[@relay.PeerId, ActiveWsPeer],
) -> Unit {
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  for w in self.waiters {
    guard w.retry is Some(retry) &&
      now_ms >= retry.wait.deadline_ms &&
      relay.subscription_track(w.peer, w.request) == Some(self.track) &&
      relay.unsubscribe(w.peer, w.request) else {
      continue
    }
    if find(w.peer) is Some((pc, sess)) {
      ignore(pc.remove_req_stream(w.stream))
      ignore(pc.moqt.respond_error(w.stream, @wire.req_err_timeout))
      pc.flush_moqt(sess, now_us)
    } else if sockets.get(w.peer) is Some(wp) {
      (wp.pull_waiter_err_fn)(
        w.stream,
        @wire.req_err_timeout,
        b"rendezvous expired",
        [],
      )
      (wp.wake_rx_fn)()
    }
  }
}

///|
/// A sibling refusal only completes the viewers without remaining wait
/// budget. No viewer may extend a different viewer's deadline.
fn WorkerRuntime::fail_all_cascade_waits(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  tr : @wire.FullTrackName,
  code : UInt64,
  reason : Bytes,
  l2_refusal? : Bool,
) -> Unit {
  let now_us = ctx.clock.now_us()
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  let finish = fn(
    queue : Array[PendingRendezvous],
    reply : (UInt64, UInt64, Bytes) -> Unit,
  ) {
    let mut i = 0
    let mut changed = false
    while i < queue.length() {
      let rv = queue[i]
      if rv.track != tr ||
        !rv.is_cascade_wait ||
        (
          l2_refusal is Some(authoritative) &&
          rv.defer_lookup(code, now_ms, authoritative)
        ) {
        i += 1
        continue
      }
      ignore(queue.remove(i))
      if now_ms >= rv.deadline_ms && rv.explicit_wait {
        reply(rv.stream_id, rv.timeout_code(), b"rendezvous expired")
      } else {
        reply(rv.stream_id, code, reason)
      }
      changed = true
    }
    changed
  }
  let fail_peer = fn(pc : ActivePeerConn, sess : @driver.QuicPeer) {
    if !pc.closed &&
      finish(pc.pending_rendezvous, (sid, err, msg) => {
        ignore(pc.moqt.respond_error(sid, err, reason=msg))
      }) {
      pc.flush_moqt(sess, now_us)
    }
  }
  for cid, pc in self.conns {
    if self.sess_refs.get(cid) is Some(s) {
      fail_peer(pc, s)
    }
  }
  for cid, pc in self.mesh_conns {
    if self.mesh_sess_refs.get(cid) is Some(s) {
      fail_peer(pc, s)
    }
  }
  for _, wp in self.ws_peers {
    ignore(finish(wp.pending_rendezvous, wp.cascade_err_fn))
  }
}
