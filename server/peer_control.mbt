///|
/// MOQT `draft-23` Control-Plane Dispatch, Upstream Pull Coordination & Rendezvous Handling:
/// - Routes `NamespaceNotify` & `DownstreamControl` (`PublishDone` / `InitiatePublish`) across peers
/// - Enforces §7.5 waiter deferral on upstream pulls (zero premature `SUBSCRIBE_OK`)
/// - Dispatches `MoqtSession` request/response/closure events and `RENDEZVOUS_TIMEOUT` expiry

///|
/// Fail a single in-flight `UpstreamPull` and notify all waiting downstream subscribers.
fn fail_upstream_pull(
  pull : UpstreamPull,
  error_code : UInt64,
  reason : Bytes,
  relay : @relay.RelayEngine,
  now_us : Int64,
  find_conn_by_peer : (@relay.PeerId) -> (
    ActivePeerConn,
    @conn.Session[@socket.Addr],
  )?,
) -> Unit {
  for w in pull.waiters {
    let (w_peer, w_sid, w_req, _w_alias) = w
    ignore(relay.unsubscribe(w_peer, w_req))
    if find_conn_by_peer(w_peer) is Some((w_conn, w_sess)) {
      ignore(w_conn.remove_req_stream(w_sid))
      ignore(w_conn.moqt.respond_error(w_sid, error_code, reason~))
      w_conn.flush_moqt(w_sess, now_us)
    }
  }
}

///|
/// Fail all in-flight `UpstreamPull`s hosted on this peer (invoked when the upstream publisher disconnects).
fn ActivePeerConn::fail_all_upstream_pulls(
  self : ActivePeerConn,
  relay : @relay.RelayEngine,
  now_us : Int64,
  find_conn_by_peer : (@relay.PeerId) -> (
    ActivePeerConn,
    @conn.Session[@socket.Addr],
  )?,
) -> Unit {
  while !self.upstream_pulls.is_empty() {
    let pull = self.upstream_pulls.remove(0)
    fail_upstream_pull(
      pull, @wire.req_err_internal_error, b"upstream publisher disconnected", relay,
      now_us, find_conn_by_peer,
    )
  }
}

///|
/// Expire any in-flight `UpstreamPull` whose publisher failed to reply within `upstream_pull_timeout_ms`.
fn ActivePeerConn::tick_upstream_pulls(
  self : ActivePeerConn,
  sess : @conn.Session[@socket.Addr],
  relay : @relay.RelayEngine,
  now_us : Int64,
  find_conn_by_peer : (@relay.PeerId) -> (
    ActivePeerConn,
    @conn.Session[@socket.Addr],
  )?,
) -> Unit {
  if self.upstream_pulls.is_empty() {
    return
  }
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  let mut i = 0
  let mut closed_any = false
  while i < self.upstream_pulls.length() {
    if now_ms >= self.upstream_pulls[i].deadline_ms {
      let pull = self.upstream_pulls.remove(i)
      ignore(self.moqt.cancel_request(pull.srv_bsid))
      closed_any = true
      fail_upstream_pull(
        pull, @wire.req_err_timeout, b"upstream subscribe timed out", relay, now_us,
        find_conn_by_peer,
      )
    } else {
      i += 1
    }
  }
  if closed_any {
    self.flush_moqt(sess, now_us)
  }
}

///|
/// Shared subscription execution kernel used by both `RequestReceived(Subscribe)` and
/// `tick_rendezvous`, enforcing `draft-23` §7.5 (never send premature `SUBSCRIBE_OK` while
/// an upstream pull is in-flight or failed to open).
fn ActivePeerConn::execute_subscribe_once(
  self : ActivePeerConn,
  sess : @conn.Session[@socket.Addr],
  relay : @relay.RelayEngine,
  stream_id : UInt64,
  request_id : UInt64,
  track : @wire.FullTrackName,
  params : Array[@wire.MessageParam],
  allow_rendezvous_hold : Bool,
  now_us : Int64,
  on_local_sub_miss : (@wire.FullTrackName) -> Bool,
  find_conn_by_peer : (@relay.PeerId) -> (
    ActivePeerConn,
    @conn.Session[@socket.Addr],
  )?,
  find_inflight_pull_by_track : (@relay.TrackId) -> (ActivePeerConn, UInt64)?,
) -> Bool {
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  let mut triggered_cascade = false
  if relay.find_track(track) is None {
    triggered_cascade = on_local_sub_miss(track)
  }

  let mut last_opened_pull : (ActivePeerConn, UInt64)? = None
  let mut upstream_open_failed = false
  let handle_upstream = fn(uact : @relay.UpstreamAction) -> Unit {
    match uact {
      @relay.SubscribeUpstream(peer=up_peer, track_id=tid, track=utr, filter~) =>
        match find_conn_by_peer(up_peer) {
          Some((up_conn, up_sess)) => {
            if up_conn.find_inflight_pull(tid) is Some(existing_bsid) {
              last_opened_pull = Some((up_conn, existing_bsid))
              return
            }
            if up_conn.upstream_pulls.length() >= max_upstream_pulls_per_conn {
              upstream_open_failed = true
              return
            }
            match up_conn.open_app_bidi_stream(up_sess) {
              Some(srv_bsid) => {
                let req_id = up_conn.moqt.next_request_id()
                let up_params : Array[@wire.MessageParam] = [
                  {
                    ptype: @wire.param_location_filter,
                    value: @wire.LocFilter(filter),
                  },
                ]
                if up_conn.moqt.send_request(
                    srv_bsid,
                    @wire.ControlMsg::Subscribe(
                      request_id=req_id,
                      track=utr,
                      params=up_params,
                    ),
                  ) {
                  up_conn.upstream_pulls.push({
                    srv_bsid,
                    track_id: tid,
                    track: utr,
                    deadline_ms: now_ms + upstream_pull_timeout_ms,
                    waiters: [],
                  })
                  last_opened_pull = Some((up_conn, srv_bsid))
                  up_conn.flush_moqt(up_sess, now_us)
                } else {
                  upstream_open_failed = true
                }
              }
              None => upstream_open_failed = true
            }
          }
          None => upstream_open_failed = true
        }
      @relay.UnsubscribeUpstream(peer=up_peer, track_id=tid, ..) =>
        if find_conn_by_peer(up_peer) is Some((up_conn, up_sess)) {
          let mut i = 0
          while i < up_conn.upstream_pulls.length() {
            if up_conn.upstream_pulls[i].track_id == tid {
              let pull = up_conn.upstream_pulls.remove(i)
              ignore(up_conn.moqt.cancel_request(pull.srv_bsid))
              up_conn.flush_moqt(up_sess, now_us)
              break
            }
            i += 1
          }
        }
    }
  }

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
            pull.waiters.push((self.peer_id, stream_id, request_id, tx_alias))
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
        ignore(
          self.moqt.respond_subscribe_ok(stream_id, tx_alias, params=ok_params),
        )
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
          // Wait briefly for asynchronous L2/L3 cascade pull to register upstream publisher
          // instead of fabricating a premature `SUBSCRIBE_OK` before upstream confirmation.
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
/// Dispatch `MoqtSession` control & lifecycle events into `relay` and invoke local/cascade hooks.
fn ActivePeerConn::dispatch_moqt_events(
  self : ActivePeerConn,
  sess : @conn.Session[@socket.Addr],
  local_node : UInt16,
  relay : @relay.RelayEngine,
  now_us : Int64,
  now_ms : UInt64,
  on_local_track_published : (@wire.FullTrackName) -> Unit,
  on_local_track_unpublished : (@wire.FullTrackName) -> Unit,
  on_local_ns_published : (@wire.TrackNamespace) -> Unit,
  on_local_ns_unpublished : (@wire.TrackNamespace) -> Unit,
  on_local_sub_miss : (@wire.FullTrackName) -> Bool,
  on_subgroup_finished : (@wire.FullTrackName, UInt64, UInt64, Bool) -> Unit,
  find_conn_by_peer : (@relay.PeerId) -> (
    ActivePeerConn,
    @conn.Session[@socket.Addr],
  )?,
  find_inflight_pull_by_track : (@relay.TrackId) -> (ActivePeerConn, UInt64)?,
  query_external_ns_suffixes~ : (@wire.TrackNamespace, UInt64) -> Array[
    @wire.TrackNamespace,
  ] = (_, _) => [],
) -> Unit {
  let deliver_ns_notify = fn(note : @relay.NamespaceNotify) -> Unit {
    deliver_ns_notify_to_peer(note, now_us, find_conn_by_peer)
  }
  let deliver_downstream_ctrl = fn(dc : @relay.DownstreamControl) -> Unit {
    deliver_downstream_ctrl_to_peer(dc, now_us, find_conn_by_peer)
  }
  let handle_unsub_upstream = fn(uact : @relay.UpstreamAction) -> Unit {
    if uact is @relay.UnsubscribeUpstream(peer=up_peer, track_id=tid, ..) &&
      find_conn_by_peer(up_peer) is Some((up_conn, up_sess)) {
      let mut i = 0
      while i < up_conn.upstream_pulls.length() {
        if up_conn.upstream_pulls[i].track_id == tid {
          let pull = up_conn.upstream_pulls.remove(i)
          ignore(up_conn.moqt.cancel_request(pull.srv_bsid))
          up_conn.flush_moqt(up_sess, now_us)
          break
        }
        i += 1
      }
    }
  }

  // 4. Process `MoqtSession` control & lifecycle events!
  for mev in self.moqt.take_events() {
    match mev {
      @session.SetupComplete(peer_opts) =>
        if self.is_mesh {
          match @cascade.parse_mesh_setup_options(peer_opts[:]) {
            Some((pnid, phop)) =>
              if !@cluster.can_accept_cascade_route(local_node, pnid, phop) {
                sess.close(
                  @wire.err_protocol_violation,
                  b"",
                  now_us,
                  application=true,
                )
                self.closed = true
                return
              }
            None => {
              sess.close(
                @wire.err_protocol_violation,
                b"",
                now_us,
                application=true,
              )
              self.closed = true
              return
            }
          }
        }
      @session.SubgroupHeaderReceived(..) => ()
      @session.RequestReceived(stream_id~, msg~) =>
        match msg {
          @wire.ControlMsg::Publish(
            request_id=_,
            track~,
            track_alias~,
            params=_,
            ..
          ) =>
            if self.req_streams.length() >= max_req_streams_per_conn ||
              self.published_tracks.length() >= max_published_per_conn {
              ignore(
                self.moqt.respond_error(
                  stream_id,
                  @wire.req_err_excessive_load,
                  reason=b"track limit reached",
                ),
              )
            } else {
              match
                relay.register_publisher(
                  self.peer_id,
                  track,
                  track_alias,
                  now_ms~,
                  on_downstream=deliver_downstream_ctrl,
                ) {
                Some(_) => {
                  self.published_tracks.push(track)
                  self.req_streams.push(
                    (stream_id, PubTrack(track, track_alias)),
                  )
                  ignore(self.moqt.respond_ok(stream_id))
                  on_local_track_published(track)
                }
                None =>
                  ignore(
                    self.moqt.respond_error(
                      stream_id,
                      @wire.req_err_excessive_load,
                      reason=b"track limit reached",
                    ),
                  )
              }
            }
          @wire.ControlMsg::PublishNamespace(request_id=_, prefix~, ..) =>
            if self.req_streams.length() >= max_req_streams_per_conn ||
              self.published_prefixes.length() >= max_published_per_conn {
              ignore(
                self.moqt.respond_error(
                  stream_id,
                  @wire.req_err_excessive_load,
                  reason=b"namespace limit reached",
                ),
              )
            } else if relay.publish_namespace(
                self.peer_id,
                prefix,
                deliver_ns_notify,
              ) {
              self.published_prefixes.push(prefix)
              self.req_streams.push((stream_id, PubNamespace(prefix)))
              ignore(self.moqt.respond_ok(stream_id))
              on_local_ns_published(prefix)
            } else {
              ignore(
                self.moqt.respond_error(
                  stream_id,
                  @wire.req_err_does_not_exist,
                  reason=b"invalid or full namespace",
                ),
              )
            }
          @wire.ControlMsg::Subscribe(request_id~, track~, params~) => {
            ignore(
              self.execute_subscribe_once(
                sess, relay, stream_id, request_id, track, params, true, now_us,
                on_local_sub_miss, find_conn_by_peer, find_inflight_pull_by_track,
              ),
            )
            if self.closed {
              return
            }
          }
          @wire.ControlMsg::Fetch(request_id~, track~, params~) => {
            let mut filter : @wire.LocationFilter = {
              filter_type: @wire.loc_filter_none,
              start_group: 0UL,
              start_object: 0UL,
              end_group_delta: 0UL,
              end_object: 0UL,
            }
            let mut desc = false
            for p in params {
              if p.ptype == @wire.param_location_filter &&
                p.value is @wire.LocFilter(lf) {
                filter = lf
              } else if p.ptype == @wire.param_group_order &&
                p.value is @wire.U8(b'\x02') {
                desc = true
              }
            }
            let fbuf = Buffer(capacity=1024)
            match
              relay.handle_fetch(
                self.peer_id,
                request_id,
                track,
                filter,
                descending=desc,
                fbuf,
              ) {
              @relay.ServedFromCache(..) => {
                ignore(self.moqt.respond_ok(stream_id, fin=true))
                let (fsid, _) = self.open_app_uni_stream(sess)
                sess.write(fsid, fbuf.to_bytes(), fin=true)
              }
              @relay.CacheMiss(..) =>
                ignore(
                  self.moqt.respond_error(
                    stream_id,
                    @wire.req_err_invalid_range,
                    reason=b"empty cache",
                  ),
                )
              @relay.Error(code~, reason~) => {
                let rb = @cluster.string_to_utf8_bytes(reason)
                ignore(self.moqt.respond_error(stream_id, code, reason=rb))
              }
            }
          }
          @wire.ControlMsg::TrackStatus(track~, ..) =>
            match relay.query_track_status(track) {
              Some(Some((lg, lo))) => {
                let st_params : Array[@wire.MessageParam] = [
                  {
                    ptype: @wire.param_largest_object,
                    value: @wire.Loc({ group: lg, object: lo, }),
                  },
                ]
                ignore(
                  self.moqt.respond_ok(stream_id, params=st_params, fin=true),
                )
              }
              Some(None) => ignore(self.moqt.respond_ok(stream_id, fin=true))
              None =>
                ignore(
                  self.moqt.respond_error(
                    stream_id,
                    @wire.req_err_does_not_exist,
                    reason=b"track not found",
                  ),
                )
            }
          @wire.ControlMsg::SubscribeNamespace(request_id~, prefix~, ..) =>
            if self.req_streams.length() >= max_req_streams_per_conn {
              ignore(
                self.moqt.respond_error(
                  stream_id,
                  @wire.req_err_excessive_load,
                  reason=b"request stream limit reached",
                ),
              )
            } else {
              let initial_notes : Array[@relay.NamespaceNotify] = []
              if relay.subscribe_namespace(self.peer_id, request_id, prefix, n => {
                  initial_notes.push(n)
                }) {
                self.req_streams.push(
                  (stream_id, SubNamespace(request_id, prefix)),
                )
                ignore(self.moqt.respond_ok(stream_id))
                for n in initial_notes {
                  if n is @relay.Announced(suffix~, ..) {
                    ignore(
                      self.moqt.send_namespace_msg(
                        stream_id,
                        @wire.ControlMsg::Namespace(suffix~, params=[]),
                      ),
                    )
                  }
                }
                for ext_sfx in query_external_ns_suffixes(prefix, now_ms) {
                  let mut already_emitted = false
                  for n in initial_notes {
                    if n is @relay.Announced(suffix~, ..) && suffix == ext_sfx {
                      already_emitted = true
                      break
                    }
                  }
                  if !already_emitted {
                    ignore(
                      self.moqt.send_namespace_msg(
                        stream_id,
                        @wire.ControlMsg::Namespace(suffix=ext_sfx, params=[]),
                      ),
                    )
                  }
                }
              } else {
                ignore(
                  self.moqt.respond_error(
                    stream_id,
                    @wire.req_err_does_not_exist,
                    reason=b"namespace rejected",
                  ),
                )
              }
            }
          @wire.ControlMsg::SubscribeTracks(request_id~, prefix~, params~) =>
            if self.req_streams.length() >= max_req_streams_per_conn {
              ignore(
                self.moqt.respond_error(
                  stream_id,
                  @wire.req_err_excessive_load,
                  reason=b"request stream limit reached",
                ),
              )
            } else {
              match
                relay.subscribe_tracks(
                  self.peer_id,
                  request_id,
                  prefix,
                  params~,
                  now_ms~,
                  on_downstream=deliver_downstream_ctrl,
                ) {
                @relay.Ok(..) => {
                  self.req_streams.push((stream_id, SubTracks(request_id)))
                  ignore(self.moqt.respond_ok(stream_id))
                }
                @relay.Rejected(code~, ..) =>
                  ignore(self.moqt.respond_error(stream_id, code))
                @relay.ProtocolError(code~, ..) => {
                  sess.close(code, b"", now_us, application=true)
                  self.closed = true
                  return
                }
              }
            }
          _ => ()
        }
      @session.RequestUpdateReceived(stream_id~, params~, ..) =>
        match self.find_req_stream(stream_id) {
          Some(SubSubscribe(orig_req_id)) =>
            if relay.update_subscription(
                self.peer_id,
                orig_req_id,
                params,
                on_upstream=handle_unsub_upstream,
              ) {
              ignore(self.moqt.respond_ok(stream_id))
            } else {
              ignore(
                self.moqt.respond_error(
                  stream_id,
                  @wire.req_err_invalid_filter,
                  reason=b"invalid subscription update",
                ),
              )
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
      @session.StreamMessage(stream_id~, msg~) =>
        if msg is @wire.ControlMsg::PublishDone(status_code~, reason~, ..) {
          if self.remove_req_stream(stream_id)
            is Some(PubTrack(track, track_alias)) {
            relay.unregister_publisher(
              self.peer_id,
              track_alias,
              status_code~,
              reason~,
              on_downstream=deliver_downstream_ctrl,
            )
            self.remove_published_track(track)
            on_local_track_unpublished(track)
          }
        }
      @session.ResponseReceived(stream_id~, msg~) =>
        match msg {
          @wire.ControlMsg::SubscribeOk(
            track_alias~,
            params=up_params,
            track_properties~,
          ) => {
            let mut k = 0
            while k < self.upstream_pulls.length() {
              if self.upstream_pulls[k].srv_bsid == stream_id {
                let pull = self.upstream_pulls.remove(k)
                ignore(
                  relay.register_publisher(
                    self.peer_id,
                    pull.track,
                    track_alias,
                    now_ms~,
                  ),
                )
                let ok_params : Array[@wire.MessageParam] = []
                for p in up_params {
                  if p.ptype == @wire.param_largest_object {
                    if p.value is @wire.Loc(loc) {
                      relay.record_upstream_largest(
                        pull.track_id,
                        loc.group,
                        loc.object,
                      )
                    }
                    ok_params.push(p)
                  } else if p.ptype == @wire.param_expires {
                    ok_params.push(p)
                  }
                }
                for w in pull.waiters {
                  let (w_peer, w_sid, _w_req, w_alias) = w
                  if find_conn_by_peer(w_peer) is Some((w_conn, w_sess)) {
                    ignore(
                      w_conn.moqt.respond_subscribe_ok(
                        w_sid,
                        w_alias,
                        params=ok_params,
                        track_properties~,
                      ),
                    )
                    w_conn.flush_moqt(w_sess, now_us)
                  }
                }
                break
              }
              k += 1
            }
          }
          @wire.ControlMsg::RequestError(error_code~, reason~, ..) => {
            let mut k = 0
            while k < self.upstream_pulls.length() {
              if self.upstream_pulls[k].srv_bsid == stream_id {
                let pull = self.upstream_pulls.remove(k)
                fail_upstream_pull(
                  pull, error_code, reason, relay, now_us, find_conn_by_peer,
                )
                break
              }
              k += 1
            }
          }
          _ => ()
        }
      @session.RequestClosed(stream_id~, ..) => {
        let mut rvi = 0
        while rvi < self.pending_rendezvous.length() {
          if self.pending_rendezvous[rvi].stream_id == stream_id {
            ignore(self.pending_rendezvous.remove(rvi))
            break
          }
          rvi += 1
        }
        // Check if an in-flight upstream pull stream closed unexpectedly.
        let mut ui = 0
        while ui < self.upstream_pulls.length() {
          if self.upstream_pulls[ui].srv_bsid == stream_id {
            let pull = self.upstream_pulls.remove(ui)
            fail_upstream_pull(
              pull, @wire.req_err_internal_error, b"upstream subscribe stream closed",
              relay, now_us, find_conn_by_peer,
            )
            break
          }
          ui += 1
        }
        // Dispatch exact cleanup by `SubStreamKind`!
        match self.remove_req_stream(stream_id) {
          Some(SubSubscribe(orig_req_id)) =>
            ignore(
              relay.unsubscribe(
                self.peer_id,
                orig_req_id,
                on_upstream=handle_unsub_upstream,
              ),
            )
          Some(SubTracks(orig_req_id)) =>
            ignore(relay.unsubscribe_tracks(self.peer_id, orig_req_id))
          Some(SubNamespace(orig_req_id, prefix)) =>
            ignore(
              relay.unsubscribe_namespace(self.peer_id, orig_req_id, prefix),
            )
          Some(PubTrack(track, track_alias)) => {
            relay.unregister_publisher(
              self.peer_id,
              track_alias,
              on_downstream=deliver_downstream_ctrl,
            )
            self.remove_published_track(track)
            on_local_track_unpublished(track)
          }
          Some(PubNamespace(prefix)) => {
            ignore(
              relay.unpublish_namespace(self.peer_id, prefix, deliver_ns_notify),
            )
            self.remove_published_prefix(prefix)
            on_local_ns_unpublished(prefix)
          }
          None => ()
        }
      }
      @session.SubgroupFinished(
        track_alias~,
        group_id~,
        subgroup_id~,
        end_of_group~,
        ..
      ) => {
        relay.on_subgroup_finished(
          self.peer_id,
          track_alias,
          group_id,
          end_of_group,
          subgroup_id~,
          now_ms~,
        )
        if self.moqt.rx_track_for_alias(track_alias) is Some(tr_name) {
          on_subgroup_finished(tr_name, group_id, subgroup_id, end_of_group)
        }
      }
      _ => ()
    }
  }
}

///|
/// Check held `RENDEZVOUS_TIMEOUT` / cascade-wait subscriptions (§9.19.6): immediately bind any
/// subscription whose publisher has arrived, or reply `REQUEST_ERROR(TIMEOUT = 0x2)` once
/// `deadline_ms` elapses!
fn ActivePeerConn::tick_rendezvous(
  self : ActivePeerConn,
  sess : @conn.Session[@socket.Addr],
  relay : @relay.RelayEngine,
  now_us : Int64,
  on_local_sub_miss~ : (@wire.FullTrackName) -> Bool = _ => false,
  find_conn_by_peer~ : (@relay.PeerId) -> (
    ActivePeerConn,
    @conn.Session[@socket.Addr],
  )? = _ => None,
  find_inflight_pull_by_track~ : (@relay.TrackId) -> (ActivePeerConn, UInt64)? = _ => {
    None
  },
) -> Unit {
  if self.closed {
    return
  }
  self.tick_upstream_pulls(sess, relay, now_us, find_conn_by_peer)
  if self.pending_rendezvous.is_empty() {
    return
  }
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  let mut changed = false
  let mut idx = 0
  while idx < self.pending_rendezvous.length() {
    let rv = self.pending_rendezvous[idx]
    if relay.find_track(rv.track) is Some(_) {
      ignore(self.pending_rendezvous.remove(idx))
      ignore(
        self.execute_subscribe_once(
          sess,
          relay,
          rv.stream_id,
          rv.request_id,
          rv.track,
          rv.params,
          false,
          now_us,
          on_local_sub_miss,
          find_conn_by_peer,
          find_inflight_pull_by_track,
        ),
      )
      changed = true
      if self.closed {
        return
      }
    } else if now_ms >= rv.deadline_ms {
      ignore(self.pending_rendezvous.remove(idx))
      let err_code = if rv.is_cascade_wait {
        @wire.req_err_does_not_exist
      } else {
        @wire.req_err_timeout
      }
      let reason = if rv.is_cascade_wait {
        b"upstream cascade track unavailable"
      } else {
        b"rendezvous timeout"
      }
      ignore(self.moqt.respond_error(rv.stream_id, err_code, reason~))
      changed = true
    } else {
      // If a PublishNamespace publisher appeared locally, retry once.
      ignore(on_local_sub_miss(rv.track))
      if relay.find_track(rv.track) is Some(_) {
        continue
      }
      idx += 1
    }
  }
  if changed {
    self.flush_moqt(sess, now_us)
  }
}

///|
/// Immediately reject any cascade-wait `PendingRendezvous` for `track` when an L3 upstream node
/// explicitly replies `REQUEST_ERROR`.
fn ActivePeerConn::fail_cascade_wait(
  self : ActivePeerConn,
  sess : @conn.Session[@socket.Addr],
  track : @wire.FullTrackName,
  error_code : UInt64,
  reason : Bytes,
  now_us : Int64,
) -> Unit {
  if self.closed || self.pending_rendezvous.is_empty() {
    return
  }
  let mut changed = false
  let mut i = 0
  while i < self.pending_rendezvous.length() {
    let rv = self.pending_rendezvous[i]
    if rv.track == track && rv.is_cascade_wait {
      ignore(self.pending_rendezvous.remove(i))
      ignore(self.moqt.respond_error(rv.stream_id, error_code, reason~))
      changed = true
    } else {
      i += 1
    }
  }
  if changed {
    self.flush_moqt(sess, now_us)
  }
}
