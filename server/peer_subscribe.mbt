///|
/// Subscription execution & `REQUEST_UPDATE` authorization/dispatch (`server/peer_subscribe.mbt`).

///|
/// Shared subscription execution kernel used by both `RequestReceived(Subscribe)` and
/// `tick_rendezvous`, enforcing `draft-23` §7.5 (never send premature `SUBSCRIBE_OK` while
/// an upstream pull is in-flight or failed to open).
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
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  let mut triggered_cascade = false
  if relay.find_track(track) is None {
    triggered_cascade = on_local_sub_miss(track)
  }

  let mut last_opened_pull : (ActivePeerConn, UInt64)? = None
  let mut upstream_open_failed = false
  let handle_upstream = fn(uact : @relay.UpstreamAction) -> Unit {
    dispatch_upstream_action(
      uact,
      now_us,
      now_ms,
      find_conn_by_peer,
      relay,
      ws_peers=self.ws_peers,
      on_opened_pull=(c, sid) => last_opened_pull = Some((c, sid)),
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
      now_ms~,
      on_upstream=handle_upstream,
    ) {
    @relay.Ok(track_id=tid, tx_alias~, largest~, ..) => {
      if upstream_open_failed {
        ignore(relay.unsubscribe(self.peer_id, request_id))
        ignore(
          self.moqt.respond_error(
            stream_id,
            @wire.req_err_internal_error,
            reason=b"failed opening upstream subscribe stream",
          ),
        )
        return true
      }
      if self.req_streams.length() >= max_req_streams_per_conn {
        ignore(relay.unsubscribe(self.peer_id, request_id))
        ignore(
          self.moqt.respond_error(
            stream_id,
            @wire.req_err_excessive_load,
            reason=b"request stream limit reached",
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
            find_inflight_pull_by_track(tid)
          } else {
            None
          }
      }
      if inflight_opt is Some((up_conn, srv_bsid)) {
        for pull in up_conn.upstream_pulls {
          if pull.srv_bsid == srv_bsid {
            pull.waiters.push({
              peer: self.peer_id,
              stream: stream_id,
              request: request_id,
              tx_alias,
              include_props: inc_props,
              started_ms,
            })
            break
          }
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
        }
        if extract_fill_parameters(params) is Some(fill_p) {
          self.emit_fill_fetch_stream(
            sess, relay, request_id, request_id, track, params, fill_p, now_ms,
          )
        }
      }
      true
    }
    @relay.Rejected(code~, reason~) => {
      if code == @wire.req_err_does_not_exist && allow_rendezvous_hold {
        let mut rv_ms = 0UL
        for p in params {
          if p.ptype == @wire.param_rendezvous_timeout &&
            p.value is @wire.VarInt(v) {
            rv_ms = v
          }
        }
        let hold_ms = if rv_ms > 0UL {
          if rv_ms > 30_000UL {
            30_000UL
          } else {
            rv_ms
          }
        } else if triggered_cascade {
          5_000UL
        } else {
          0UL
        }
        if hold_ms > 0UL {
          if self.pending_rendezvous.length() >= max_rendezvous_per_conn {
            ignore(
              self.moqt.respond_error(
                stream_id,
                @wire.req_err_excessive_load,
                reason=b"rendezvous queue full",
              ),
            )
          } else {
            self.pending_rendezvous.push({
              stream_id,
              request_id,
              track,
              params,
              created_ms: now_ms,
              deadline_ms: now_ms + hold_ms,
              is_cascade_wait: triggered_cascade && rv_ms == 0UL,
            })
          }
          return false
        }
      }
      let rb = @cluster.string_to_utf8_bytes(reason)
      ignore(self.moqt.respond_error(stream_id, code, reason=rb))
      true
    }
    @relay.ProtocolError(code~, ..) => {
      sess.close(code, b"", now_us, application=true)
      self.closed = true
      true
    }
  }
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
