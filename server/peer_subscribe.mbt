///|
/// Subscription execution & `REQUEST_UPDATE` authorization/dispatch (`server/peer_subscribe.mbt`).

///|
/// The two transports share admission, waiter registration and acknowledgments.
/// The owning connection handles protocol errors and optional FETCH streams.
priv struct SubscriptionPeer {
  peer_id : @relay.PeerId
  moqt : @session.MoqtSession
  req_streams : Array[(UInt64, SubStreamKind)]
  stream_grants : Array[StreamAuthGrant]
  pending_rendezvous : Array[PendingRendezvous]
  ws_peers : Map[@relay.PeerId, ActiveWsPeer]
}

///|
fn ActivePeerConn::execute_subscribe_once(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
  relay : @relay.RelayEngine,
  stream_id : UInt64,
  request_id : UInt64,
  track : @wire.FullTrackName,
  params : Array[@wire.MessageParam],
  allow_rendezvous_hold : Bool,
  now_us : Int64,
  on_local_sub_miss : (@wire.FullTrackName) -> Bool,
  find_conn_by_peer : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)?,
  find_inflight_pull_by_track : (@relay.TrackId) -> (ActivePeerConn, UInt64)?,
  started_ms~ : UInt64 = 0UL,
  on_sub_ok_ms~ : (UInt64) -> Unit = _ => (),
) -> Bool {
  let subscriber : SubscriptionPeer = {
    peer_id: self.peer_id,
    moqt: self.moqt,
    req_streams: self.req_streams,
    stream_grants: self.stream_grants,
    pending_rendezvous: self.pending_rendezvous,
    ws_peers: self.ws_peers,
  }
  subscriber.subscribe(
    relay,
    stream_id,
    request_id,
    track,
    params,
    allow_rendezvous_hold,
    now_us,
    (now_us / 1000L).reinterpret_as_uint64(),
    on_local_sub_miss,
    find_conn_by_peer,
    find_inflight_pull_by_track,
    started_ms~,
    on_sub_ok_ms~,
    on_protocol_error=code => {
      sess.close(code, b"", now_us, application=true)
      self.closed = true
      true
    },
    on_confirmed=now_ms => {
      if extract_fill_parameters(params) is Some(fill_p) {
        self.emit_fill_fetch_stream(
          sess, relay, request_id, request_id, track, params, fill_p, now_ms,
        )
      }
    },
  )
}

///|
/// Shared subscription execution kernel used by both `RequestReceived(Subscribe)` and
/// `tick_rendezvous`, enforcing `draft-23` §7.5 (never send premature `SUBSCRIBE_OK` while
/// an upstream pull is in-flight or failed to open).
fn SubscriptionPeer::subscribe(
  self : SubscriptionPeer,
  relay : @relay.RelayEngine,
  stream_id : UInt64,
  request_id : UInt64,
  track : @wire.FullTrackName,
  params : Array[@wire.MessageParam],
  allow_rendezvous_hold : Bool,
  now_us : Int64,
  now_ms : UInt64,
  on_local_sub_miss : (@wire.FullTrackName) -> Bool,
  find_conn_by_peer : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)?,
  find_inflight_pull_by_track : (@relay.TrackId) -> (ActivePeerConn, UInt64)?,
  started_ms~ : UInt64,
  on_protocol_error~ : (UInt64) -> Bool,
  on_confirmed~ : (UInt64) -> Unit = _ => (),
  on_sub_ok_ms~ : (UInt64) -> Unit = _ => (),
) -> Bool {
  let triggered_cascade = allow_rendezvous_hold &&
    !relay.is_publisher_bound(track) &&
    on_local_sub_miss(track)

  let mut last_opened_pull : UpstreamPull? = None
  let mut upstream_open_failed = false
  let handle_upstream = fn(uact : @relay.UpstreamAction) -> Unit {
    dispatch_upstream_action(
      uact,
      now_us,
      now_ms,
      find_conn_by_peer,
      relay,
      ws_peers=self.ws_peers,
      on_opened_pull=pull => last_opened_pull = Some(pull),
      on_open_failed=() => upstream_open_failed = true,
    )
  }
  let inc_props = params_include_properties(params)

  match
    relay.subscribe(
      self.peer_id,
      request_id,
      track,
      params~,
      require_bound=triggered_cascade,
      now_ms~,
      on_upstream=handle_upstream,
    ) {
    @relay.Ok(track_id=tid, tx_alias~, largest~, ..) => {
      let abort = fn() {
        ignore(
          relay.unsubscribe(
            self.peer_id,
            request_id,
            on_upstream=handle_upstream,
          ),
        )
      }
      if upstream_open_failed ||
        self.req_streams.length() >= max_req_streams_per_conn {
        abort()
        ignore(
          self.moqt.respond_error(
            stream_id,
            @wire.req_err_excessive_load,
            reason=if upstream_open_failed {
              b"failed opening upstream subscribe stream"
            } else {
              b"request stream limit reached"
            },
          ),
        )
        return true
      }
      self.req_streams.push((stream_id, SubSubscribe(request_id)))

      // Check BOTH newly opened pull AND any existing in-flight pull for `tid` (prevents 2nd..Nth
      // concurrent subscribers from receiving a premature `SUBSCRIBE_OK` before upstream replies!).
      let inflight_opt = match last_opened_pull {
        Some(p) => Some(p)
        None =>
          if !relay.is_publisher_bound(track) {
            pending_pull(tid, find_inflight_pull_by_track, self.ws_peers)
          } else {
            None
          }
      }
      if inflight_opt is Some(pending) {
        if !add_pull_waiter(pending, {
            peer: self.peer_id,
            stream: stream_id,
            request: request_id,
            tx_alias,
            include_props: inc_props,
            started_ms,
            sibling: None,
            retry: self.retry_subscription(
              stream_id,
              request_id,
              track,
              params,
              if allow_rendezvous_hold {
                now_ms
              } else {
                started_ms
              },
            ),
          }) {
          ignore(
            retire_request(self.req_streams, self.stream_grants, stream_id),
          )
          abort()
          ignore(self.moqt.respond_error(stream_id, @wire.req_err_unavailable))
        }
      } else {
        let ok_params : Array[@wire.MessageParam] = []
        if largest is Some((lg, lo)) {
          ok_params.push({
            ptype: @wire.param_largest_object,
            value: @wire.Loc({ group: lg, object: lo, }),
          })
        }
        let tprops = if inc_props { relay.track_properties(tid) } else { [] }
        let confirmed = self.moqt.respond_subscribe_ok(
          stream_id,
          tx_alias,
          params=ok_params,
          track_properties=tprops,
        )
        let setup_dur = if started_ms > 0UL && now_ms >= started_ms {
          now_ms - started_ms
        } else {
          0UL
        }
        if confirmed {
          on_sub_ok_ms(setup_dur)
          on_confirmed(now_ms)
        } else {
          ignore(
            retire_request(self.req_streams, self.stream_grants, stream_id),
          )
          abort()
        }
      }
      true
    }
    @relay.Rejected(code~, reason~) => {
      if code == @wire.req_err_does_not_exist &&
        allow_rendezvous_hold &&
        hold_subscription(
          self.moqt,
          self.pending_rendezvous,
          stream_id,
          request_id,
          track,
          params,
          now_ms,
          triggered_cascade,
        ) {
        return false
      }
      let rb = @cluster.string_to_utf8_bytes(reason)
      ignore(self.moqt.respond_error(stream_id, code, reason=rb))
      true
    }
    @relay.ProtocolError(code~, ..) => on_protocol_error(code)
  }
}

///|
/// Raw QUIC, WebTransport and QMUX use the same queue limit and deadline.
/// With no rendezvous parameter only an already initiated cascade may wait.
fn hold_subscription(
  moqt : @session.MoqtSession,
  queue : Array[PendingRendezvous],
  stream_id : UInt64,
  request_id : UInt64,
  track : @wire.FullTrackName,
  params : Array[@wire.MessageParam],
  created_ms : UInt64,
  is_cascade_wait : Bool,
) -> Bool {
  guard new_subscription_wait(
      stream_id, request_id, track, params, created_ms, is_cascade_wait,
    )
    is Some(item) else {
    return false
  }
  if queue.length() >= max_rendezvous_per_conn {
    ignore(
      moqt.respond_error(
        stream_id,
        @wire.req_err_excessive_load,
        reason=b"rendezvous queue full",
      ),
    )
  } else {
    queue.push(item)
  }
  true
}

///|
/// The reason for holding a request and its wire timeout are independent.
/// An implicit lookup of an unknown track still reports DOES_NOT_EXIST.
fn PendingRendezvous::timeout_code(self : PendingRendezvous) -> UInt64 {
  if self.explicit_wait {
    @wire.req_err_timeout
  } else {
    @wire.req_err_does_not_exist
  }
}

///|
/// A held subscriber must not observe a provisional local subscription
/// while another worker may still win the same request.
fn PendingRendezvous::ready(
  self : PendingRendezvous,
  relay : @relay.RelayEngine,
  peer : @relay.PeerId,
  now_ms : UInt64,
  miss : (@wire.FullTrackName) -> Bool,
) -> Bool {
  if now_ms >= self.deadline_ms {
    return false
  }
  if relay.is_publisher_bound(self.track) {
    return true
  }
  if self.is_cascade_wait || now_ms < self.retry_ms {
    return false
  }
  if miss(self.track) {
    self.is_cascade_wait = true
    return relay.is_publisher_bound(self.track)
  }
  relay.find_track(self.track) is Some(_) ||
  relay.has_namespace_publisher(self.track.track_ns, peer)
}

///|
/// Re-verify JWT authorization & revocation state and apply `REQUEST_UPDATE` on `stream_id`.
fn ActivePeerConn::handle_request_update(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
  relay : @relay.RelayEngine,
  stream_id : UInt64,
  upd_req_id : UInt64,
  params : Array[@wire.MessageParam],
  now_ms : UInt64,
  handle_upstream : (@relay.UpstreamAction) -> Unit,
) -> Unit {
  match self.find_req_stream(stream_id) {
    Some(SubSubscribe(orig_req_id)) => {
      if relay.subscription_track(self.peer_id, orig_req_id) is Some(sub_track) {
        if group_trace_enabled &&
          params.any(p => p.ptype == @wire.param_new_group_request) {
          trace_video_group(sub_track, "receive", upd_req_id)
        }
        if !self.check_request_auth(
            stream_id,
            SubscribeTrack,
            sub_track.track_ns,
            track_name=sub_track.name,
          ) {
          ignore(
            relay.unsubscribe(
              self.peer_id,
              orig_req_id,
              on_upstream=handle_upstream,
            ),
          )
          ignore(self.remove_req_stream(stream_id))
          ignore(
            self.moqt.send_publish_done(
              stream_id,
              @wire.pub_done_update_failed,
              0UL,
              reason=b"authorization expired or revoked",
            ),
          )
          return
        }
      }
      if relay.update_subscription(
          self.peer_id,
          orig_req_id,
          params,
          on_upstream=handle_upstream,
        ) {
        ignore(self.moqt.respond_ok(stream_id))
        if extract_fill_parameters(params) is Some(fill_p) &&
          relay.subscription_track(self.peer_id, orig_req_id) is Some(sub_track) {
          self.emit_fill_fetch_stream(
            sess, relay, orig_req_id, upd_req_id, sub_track, params, fill_p, now_ms,
          )
        }
      } else {
        // draft-23 §9.5: failed subscription REQUEST_UPDATE MUST terminate with PUBLISH_DONE(UPDATE_FAILED).
        ignore(
          self.moqt.respond_error(
            stream_id,
            @wire.req_err_invalid_filter,
            reason=b"invalid subscription update",
          ),
        )
        ignore(
          relay.unsubscribe(
            self.peer_id,
            orig_req_id,
            on_upstream=handle_upstream,
          ),
        )
        ignore(self.remove_req_stream(stream_id))
        ignore(
          self.moqt.send_publish_done(
            stream_id,
            @wire.pub_done_update_failed,
            0UL,
            reason=b"subscription update failed",
          ),
        )
      }
    }
    Some(_) =>
      ignore(
        self.moqt.respond_error(
          stream_id,
          @wire.req_err_not_supported,
          reason=b"update not supported for this request type",
        ),
      )
    None =>
      ignore(
        self.moqt.respond_error(
          stream_id,
          @wire.req_err_does_not_exist,
          reason=b"unknown request stream",
        ),
      )
  }
}
