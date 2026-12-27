///|
/// An L2 consumer shares a normal upstream request with local viewers. Its
/// completion is delivered only after the publisher's grant and alias bind.
fn WorkerRuntime::subscribe_sibling(
  self : WorkerRuntime,
  track : @wire.FullTrackName,
  req : UInt64,
  now_us : Int64,
) -> Result[@async.Queue[Result[Unit, UInt64]]?, UInt64] {
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  let mut opened = None
  let mut failed = false
  let result = self.relay.subscribe(self.loop_sub_peer, req, track, now_ms~, on_upstream=action => {
    dispatch_upstream_action(
      action,
      now_us,
      now_ms,
      peer => self.find_conn_by_peer(peer),
      self.relay,
      ws_peers=self.ws_peers,
      on_opened_pull=pull => opened = Some(pull),
      on_open_failed=() => failed = true,
    )
  })
  match result {
    @relay.Rejected(code~, ..) => Err(code)
    @relay.ProtocolError(..) => Err(@wire.req_err_internal_error)
    @relay.Ok(track_id=tid, tx_alias~, ..) => {
      if failed {
        return Err(@wire.req_err_excessive_load)
      }
      if self.relay.is_publisher_bound(track) {
        return Ok(None)
      }
      let pending = match opened {
        Some(owner) => Some(owner)
        None =>
          pending_pull(
            tid,
            t => self.find_inflight_pull_by_track(t),
            self.ws_peers,
          )
      }
      let channel = @async.Queue(kind=Blocking(1))
      guard pending is Some(owner) &&
        add_pull_waiter(owner, {
          peer: self.loop_sub_peer,
          stream: 0UL,
          request: req,
          tx_alias,
          include_props: true,
          started_ms: now_ms,
          sibling: Some(channel),
          retry: None,
        }) else {
        return Err(@wire.req_err_unavailable)
      }
      Ok(Some(channel))
    }
  }
}

///|
fn WorkerRuntime::release_sibling_subscription(
  self : WorkerRuntime,
  req : UInt64,
  now_us : Int64,
  cancelled~ : Bool = false,
) -> Unit {
  ignore(
    self.relay.unsubscribe(self.loop_sub_peer, req, on_upstream=action => {
      dispatch_upstream_action(
        action,
        now_us,
        (now_us / 1000L).reinterpret_as_uint64(),
        peer => self.find_conn_by_peer(peer),
        self.relay,
        ws_peers=self.ws_peers,
        shutdown=self.stop_flag || cancelled,
      )
    }),
  )
}

///|
/// A direct PUBLISH needs only a sink. An upstream pulled on demand needs
/// a reference for each sink, even when another subscriber opened it first.
fn WorkerRuntime::needs_sibling_subscription(
  self : WorkerRuntime,
  track : @wire.FullTrackName,
) -> Bool {
  guard self.relay.find_track(track) is Some(tid) &&
    self.relay.track_stats(tid) is Some(stats) else {
    return true
  }
  stats.upstream_subscribed || !self.relay.is_publisher_bound(track)
}

///|
async fn WorkerRuntime::establish_sibling_subscription(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  track : @wire.FullTrackName,
  req : UInt64,
) -> Result[Unit, UInt64] {
  match self.wait_for_sibling_owner(ctx, track, req) {
    Ok(_) => Ok(())
    Err(code) => {
      // A rendezvous worker may itself need an L3 pull. A placeholder
      // created on the way is never proof of an established publisher.
      guard code == @wire.req_err_does_not_exist &&
        self.handle_sub_miss(ctx, track, from_sibling=true) else {
        return Err(code)
      }
      for _ in 0..<250 {
        if self.relay.is_publisher_bound(track) {
          return Ok(())
        }
        if self.stop_flag {
          break
        }
        @async.sleep(10)
      }
      Err(@wire.req_err_timeout)
    }
  }
}

///|
/// Preserve ordinary refusal codes across the trusted L2 boundary. Never
/// forward an origin-specific error that requires additional details.
fn sibling_refusal(code : UInt64) -> UInt64 {
  if code == @wire.req_err_does_not_exist ||
    code == @wire.req_err_timeout ||
    code == @wire.req_err_unauthorized ||
    code == @wire.req_err_unavailable ||
    code == @wire.req_err_excessive_load {
    code
  } else {
    @wire.req_err_internal_error
  }
}
