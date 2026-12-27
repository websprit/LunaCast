///|
/// Use the same grant, alias and waiter checks for a QMUX publisher and a
/// QUIC or WebTransport publisher. A losing response has no matching pull.
fn PullEndpoint::accept_pull(
  self : PullEndpoint,
  stream_id : UInt64,
  track_alias : UInt64,
  up_params : Array[@wire.MessageParam],
  track_properties : Array[@wire.KeyValuePair],
  relay : @relay.RelayEngine,
  now_us : Int64,
  find_conn_by_peer : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)?,
  ws_peers : Map[@relay.PeerId, ActiveWsPeer],
  on_ws_pull_ok : (
    @relay.PeerId,
    UInt64,
    UInt64,
    Array[@wire.MessageParam],
    Array[@wire.KeyValuePair],
  ) -> Bool,
  on_ws_pull_err : (
    @relay.PeerId,
    UInt64,
    UInt64,
    Bytes,
    Array[@wire.KeyValuePair],
  ) -> Unit,
  on_sub_ok_ms : (UInt64) -> Unit,
  on_upstream_ok_ms : (UInt64) -> Unit,
) -> Unit {
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  let mut k = 0
  while k < self.upstream_pulls.length() {
    if self.upstream_pulls[k].srv_bsid == stream_id {
      let pull = self.upstream_pulls.remove(k)
      if pull.additional {
        // A different publisher owns the downstream alias. Never replace it.
        ignore(self.moqt.cancel_request(stream_id))
        break
      }
      pull.cancel_remaining(now_us, find_conn_by_peer, ws_peers)
      // A reply can arrive after the deadline but before the next tick.
      if now_ms >= pull.deadline_ms {
        ignore(self.moqt.cancel_request(stream_id))
        fail_upstream_pull(
          pull,
          ws_peers~,
          @wire.req_err_timeout,
          b"upstream subscribe timed out",
          relay,
          now_us,
          find_conn_by_peer,
          on_ws_pull_err~,
        )
        break
      }
      pull.expire_waiters(relay, now_us, find_conn_by_peer, ws_peers)
      if pull.orphaned(relay) {
        ignore(self.moqt.cancel_request(stream_id))
        break
      }
      if @wire.find_unsupported_mandatory_track_property(track_properties[:])
        is Some(bad_prop) {
        ignore(self.moqt.cancel_request(stream_id))
        fail_upstream_pull(
          pull,
          ws_peers~,
          @wire.req_err_unsupported_extension,
          b"unsupported mandatory track property",
          relay,
          now_us,
          find_conn_by_peer,
          details=[@wire.encode_unsupported_property_detail(bad_prop)],
          on_ws_pull_err~,
        )
        break
      }
      let denied = (
        @wire.req_err_unauthorized, b"upstream publisher not authorized for track",
      )
      let upstream_error = if is_system_reserved_namespace(pull.track.track_ns) {
        Some(denied)
      } else if self.is_mesh || !self.auth.is_enabled() {
        None
      } else {
        let up_dec = self.auth.authorize(
          PublishTrack,
          pull.track.track_ns,
          self.moqt.stream_auth_tokens(stream_id),
          self.moqt.session_auth_tokens(),
          now_sec=@async.now() / 1000L,
          track_name=pull.track.name,
        )
        match up_dec {
          Allowed(c) =>
            if record_grant_in_list(self.stream_grants, stream_id, c) {
              None
            } else {
              Some(
                (@wire.req_err_excessive_load, b"request stream limit reached"),
              )
            }
          OpenMode => None
          _ => Some(denied)
        }
      }
      if upstream_error is Some((code, reason)) {
        ignore(self.moqt.cancel_request(stream_id))
        fail_upstream_pull(
          pull,
          ws_peers~,
          code,
          reason,
          relay,
          now_us,
          find_conn_by_peer,
          on_ws_pull_err~,
        )
        break
      }
      let (up_kind, up_cache) = @relay.classify_track_kind_and_cache(pull.track)
      guard self.req_streams.length() < max_req_streams_per_conn &&
        relay.register_publisher(
          self.peer_id,
          pull.track,
          track_alias,
          kind=up_kind,
          cache_mode?=up_cache,
          track_properties~,
          now_ms~,
          allow_replace=self.is_mesh,
        )
        is Some(_) else {
        ignore(self.moqt.cancel_request(stream_id))
        remove_grant_from_list(self.stream_grants, stream_id)
        fail_upstream_pull(
          pull,
          ws_peers~,
          @wire.req_err_excessive_load,
          b"upstream track unavailable",
          relay,
          now_us,
          find_conn_by_peer,
          on_ws_pull_err~,
        )
        break
      }
      self.req_streams.push(
        (stream_id, UpstreamSub(pull.track_id, pull.track, track_alias)),
      )
      let ok_params : Array[@wire.MessageParam] = []
      for p in up_params {
        if p.ptype == @wire.param_largest_object {
          if p.value is @wire.Loc(loc) {
            relay.record_upstream_largest(pull.track_id, loc.group, loc.object)
          }
          ok_params.push(p)
        } else if p.ptype == @wire.param_expires {
          ok_params.push(p)
        }
      }
      if now_ms >= pull.started_ms {
        on_upstream_ok_ms(now_ms - pull.started_ms)
      }
      for w in pull.waiters {
        guard relay.subscription_track(w.peer, w.request) == Some(pull.track) else {
          continue
        }
        if w.complete_sibling(Ok(())) {
          continue
        }
        let props = if w.include_props { track_properties } else { [] }
        let confirmed = if find_conn_by_peer(w.peer) is Some((conn, sess)) {
          let ok = conn.moqt.respond_subscribe_ok(
            w.stream,
            w.tx_alias,
            params=ok_params,
            track_properties=props,
          )
          conn.flush_moqt(sess, now_us)
          ok
        } else {
          on_ws_pull_ok(w.peer, w.stream, w.tx_alias, ok_params, props)
        }
        if confirmed && now_ms >= w.started_ms {
          on_sub_ok_ms(now_ms - w.started_ms)
        }
      }
      break
    }
    k += 1
  }
}
