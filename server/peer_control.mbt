///|
/// MOQT `draft-23` Control-Plane Dispatch, Upstream Pull Coordination & Rendezvous Handling:
/// - Routes `NamespaceNotify` & `DownstreamControl` (`PublishDone` / `InitiatePublish`) across peers
/// - Enforces §7.5 waiter deferral on upstream pulls (zero premature `SUBSCRIBE_OK`)
/// - Dispatches `MoqtSession` request/response/closure events and `RENDEZVOUS_TIMEOUT` expiry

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
    dispatch_upstream_action(
      uact,
      now_us,
      now_ms,
      find_conn_by_peer,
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
            pull.waiters.push(
              (self.peer_id, stream_id, request_id, tx_alias, inc_props),
            )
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
        ignore(
          self.moqt.respond_subscribe_ok(
            stream_id,
            tx_alias,
            params=ok_params,
            track_properties=tprops,
          ),
        )
        if extract_fill_parameters(params) is Some(fill_p) {
          self.emit_fill_fetch_stream(
            sess, relay, request_id, track, params, fill_p, now_ms,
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
  let handle_upstream = fn(uact : @relay.UpstreamAction) -> Unit {
    dispatch_upstream_action(uact, now_us, now_ms, find_conn_by_peer)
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
            track_properties~,
          ) =>
            if !self.check_request_auth(stream_id, PublishTrack, track.track_ns) {
              ()
            } else if @wire.find_unsupported_mandatory_track_property(
                track_properties[:],
              )
              is Some(bad_prop) {
              ignore(
                self.moqt.respond_error(
                  stream_id,
                  @wire.req_err_unsupported_extension,
                  reason=b"unsupported mandatory track property",
                  details=[@wire.encode_unsupported_property_detail(bad_prop)],
                ),
              )
            } else if self.req_streams.length() >= max_req_streams_per_conn ||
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
                  track_properties~,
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
            if !self.check_request_auth(stream_id, PublishNamespace, prefix) {
              ()
            } else if self.req_streams.length() >= max_req_streams_per_conn ||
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
            if !self.check_request_auth(
                stream_id,
                SubscribeTrack,
                track.track_ns,
              ) {
              continue
            }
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
            if !self.check_request_auth(stream_id, FetchTrack, track.track_ns) {
              continue
            }
            let (filter, desc, inc_props, bad_filter) = parse_fetch_params(
              params,
            )
            if bad_filter {
              ignore(
                self.moqt.respond_error(
                  stream_id,
                  @wire.req_err_invalid_filter,
                  reason=b"range filters not enabled",
                ),
              )
            } else {
              let fbuf = Buffer(capacity=1024)
              match
                relay.handle_fetch(
                  self.peer_id,
                  request_id,
                  track,
                  filter,
                  descending=desc,
                  now_ms~,
                  fbuf,
                ) {
                @relay.ServedFromCache(track_id=ftid, ..) => {
                  let ok_params : Array[@wire.MessageParam] = []
                  if relay.query_track_status(track) is Some(Some((lg, lo))) {
                    ok_params.push({
                      ptype: @wire.param_largest_object,
                      value: @wire.Loc({ group: lg, object: lo, }),
                    })
                  }
                  let tprops = if inc_props {
                    relay.track_properties(ftid)
                  } else {
                    []
                  }
                  ignore(
                    self.moqt.respond_ok(
                      stream_id,
                      params=ok_params,
                      track_properties=tprops,
                      fin=true,
                    ),
                  )
                  let (fsid, _) = self.open_app_uni_stream(sess)
                  sess.write(fsid, fbuf.to_bytes(), fin=true)
                }
                @relay.CacheMiss(upstream_peer~, ..) => {
                  let mut proxied = false
                  if find_conn_by_peer(upstream_peer)
                    is Some((up_conn, up_sess)) {
                    proxied = open_upstream_fetch_proxy(
                      self.peer_id,
                      stream_id,
                      request_id,
                      track,
                      params,
                      desc,
                      inc_props,
                      up_conn,
                      up_sess,
                      now_us,
                      now_ms,
                    )
                  }
                  if !proxied {
                    ignore(
                      self.moqt.respond_error(
                        stream_id,
                        @wire.req_err_invalid_range,
                        reason=b"empty cache",
                      ),
                    )
                  }
                }
                @relay.Error(code~, reason~) => {
                  let rb = @cluster.string_to_utf8_bytes(reason)
                  ignore(self.moqt.respond_error(stream_id, code, reason=rb))
                }
              }
            }
          }
          @wire.ControlMsg::TrackStatus(track~, params=ts_params, ..) => {
            if !self.check_request_auth(stream_id, TrackStatus, track.track_ns) {
              continue
            }
            let inc_props = params_include_properties(ts_params)
            let tprops = if inc_props {
              relay.track_properties_by_name(track)
            } else {
              []
            }
            match relay.query_track_status(track) {
              Some(Some((lg, lo))) => {
                let st_params : Array[@wire.MessageParam] = [
                  {
                    ptype: @wire.param_largest_object,
                    value: @wire.Loc({ group: lg, object: lo, }),
                  },
                ]
                ignore(
                  self.moqt.respond_ok(
                    stream_id,
                    params=st_params,
                    track_properties=tprops,
                    fin=true,
                  ),
                )
              }
              Some(None) =>
                ignore(
                  self.moqt.respond_ok(
                    stream_id,
                    track_properties=tprops,
                    fin=true,
                  ),
                )
              None =>
                ignore(
                  self.moqt.respond_error(
                    stream_id,
                    @wire.req_err_does_not_exist,
                    reason=b"track not found",
                  ),
                )
            }
          }
          @wire.ControlMsg::SubscribeNamespace(request_id~, prefix~, ..) =>
            if !self.check_request_auth(stream_id, SubscribeNamespace, prefix) {
              ()
            } else if self.req_streams.length() >= max_req_streams_per_conn {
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
            if !self.check_request_auth(stream_id, SubscribeNamespace, prefix) {
              ()
            } else if self.req_streams.length() >= max_req_streams_per_conn {
              ignore(
                self.moqt.respond_error(
                  stream_id,
                  @wire.req_err_excessive_load,
                  reason=b"request stream limit reached",
                ),
              )
            } else {
              let initial_dcs : Array[@relay.DownstreamControl] = []
              match
                relay.subscribe_tracks(
                  self.peer_id,
                  request_id,
                  prefix,
                  params~,
                  now_ms~,
                  on_downstream=dc => initial_dcs.push(dc),
                ) {
                @relay.Ok(..) => {
                  self.req_streams.push(
                    (stream_id, SubTracks(request_id, prefix)),
                  )
                  ignore(self.moqt.respond_ok(stream_id))
                  for dc in initial_dcs {
                    deliver_downstream_ctrl(dc)
                  }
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
      @session.RequestUpdateReceived(stream_id~, request_id=upd_req_id, params~) =>
        match self.find_req_stream(stream_id) {
          Some(SubSubscribe(orig_req_id)) =>
            if relay.update_subscription(
                self.peer_id,
                orig_req_id,
                params,
                on_upstream=handle_upstream,
              ) {
              ignore(self.moqt.respond_ok(stream_id))
              if extract_fill_parameters(params) is Some(fill_p) &&
                relay.subscription_track(self.peer_id, orig_req_id)
                is Some(sub_track) {
                self.emit_fill_fetch_stream(
                  sess, relay, upd_req_id, sub_track, params, fill_p, now_ms,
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
        match msg {
          @wire.ControlMsg::PublishDone(status_code~, reason~, ..) =>
            match self.remove_req_stream(stream_id) {
              Some(PubTrack(track, track_alias)) => {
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
              Some(UpstreamSub(_, track, track_alias)) => {
                relay.unregister_publisher(
                  self.peer_id,
                  track_alias,
                  status_code~,
                  reason~,
                  on_downstream=deliver_downstream_ctrl,
                )
                on_local_track_unpublished(track)
              }
              _ => ()
            }
          @wire.ControlMsg::PublishStateNotify(params~) =>
            match self.find_req_stream(stream_id) {
              Some(PubTrack(track, _)) | Some(UpstreamSub(_, track, _)) =>
                relay.on_upstream_publish_state_notify(
                  track, params, deliver_downstream_ctrl,
                )
              _ => ()
            }
          @wire.ControlMsg::Goaway(..) =>
            match self.remove_req_stream(stream_id) {
              Some(UpstreamSub(_, track, track_alias)) => {
                ignore(self.moqt.cancel_request(stream_id))
                relay.unregister_publisher(
                  self.peer_id,
                  track_alias,
                  status_code=@wire.pub_done_going_away,
                  reason=b"upstream request goaway",
                  on_downstream=deliver_downstream_ctrl,
                )
                on_local_track_unpublished(track)
              }
              _ => ()
            }
          _ => ()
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
                if @wire.find_unsupported_mandatory_track_property(
                    track_properties[:],
                  )
                  is Some(bad_prop) {
                  ignore(self.moqt.cancel_request(stream_id))
                  fail_upstream_pull(
                    pull,
                    @wire.req_err_unsupported_extension,
                    b"unsupported mandatory track property",
                    relay,
                    now_us,
                    find_conn_by_peer,
                    details=[@wire.encode_unsupported_property_detail(bad_prop)],
                  )
                  break
                }
                ignore(
                  relay.register_publisher(
                    self.peer_id,
                    pull.track,
                    track_alias,
                    track_properties~,
                    now_ms~,
                  ),
                )
                self.req_streams.push(
                  (
                    stream_id,
                    UpstreamSub(pull.track_id, pull.track, track_alias),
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
                  let (w_peer, w_sid, _w_req, w_alias, w_inc_props) = w
                  if find_conn_by_peer(w_peer) is Some((w_conn, w_sess)) {
                    let wtprops = if w_inc_props {
                      track_properties
                    } else {
                      []
                    }
                    ignore(
                      w_conn.moqt.respond_subscribe_ok(
                        w_sid,
                        w_alias,
                        params=ok_params,
                        track_properties=wtprops,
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
          @wire.ControlMsg::RequestOk(params=ok_params, track_properties~) => {
            let mut k = 0
            while k < self.upstream_fetches.length() {
              if self.upstream_fetches[k].srv_bsid == stream_id {
                let fp = self.upstream_fetches[k]
                if @wire.find_unsupported_mandatory_track_property(
                    track_properties[:],
                  )
                  is Some(bad_prop) {
                  ignore(self.upstream_fetches.remove(k))
                  ignore(self.moqt.cancel_request(stream_id))
                  fail_upstream_fetch(
                    fp,
                    @wire.req_err_unsupported_extension,
                    b"unsupported mandatory track property",
                    now_us,
                    find_conn_by_peer,
                    details=[@wire.encode_unsupported_property_detail(bad_prop)],
                  )
                  break
                }
                if find_conn_by_peer(fp.down_peer) is Some((d_conn, d_sess)) {
                  let dtprops = if fp.inc_props { track_properties } else { [] }
                  ignore(
                    d_conn.moqt.respond_ok(
                      fp.down_stream_id,
                      params=ok_params,
                      track_properties=dtprops,
                      fin=true,
                    ),
                  )
                  let (usid, _) = d_conn.open_app_uni_stream(d_sess)
                  let hbuf = Buffer(capacity=16 + fp.pending_wire.length())
                  @wire.encode_fetch_header(hbuf, fp.down_req_id)
                  if fp.pending_wire.length() > 0 {
                    let buffered = fp.pending_wire.to_bytes()
                    hbuf.write_bytesview(buffered[:])
                    fp.pending_wire.reset()
                  }
                  d_sess.write(usid, hbuf.to_bytes(), fin=fp.fetch_eof)
                  fp.responded = true
                  fp.down_uni_sid = Some(usid)
                  d_conn.flush_moqt(d_sess, now_us)
                  if fp.fetch_eof {
                    ignore(self.upstream_fetches.remove(k))
                  }
                } else {
                  ignore(self.upstream_fetches.remove(k))
                  ignore(self.moqt.cancel_request(stream_id))
                }
                break
              }
              k += 1
            }
          }
          @wire.ControlMsg::RequestError(error_code~, reason~, details~, ..) => {
            let mut k = 0
            while k < self.upstream_pulls.length() {
              if self.upstream_pulls[k].srv_bsid == stream_id {
                let pull = self.upstream_pulls.remove(k)
                fail_upstream_pull(
                  pull,
                  error_code,
                  reason,
                  relay,
                  now_us,
                  find_conn_by_peer,
                  details~,
                )
                break
              }
              k += 1
            }
            let mut fk = 0
            while fk < self.upstream_fetches.length() {
              if self.upstream_fetches[fk].srv_bsid == stream_id {
                let fp = self.upstream_fetches.remove(fk)
                fail_upstream_fetch(
                  fp,
                  error_code,
                  reason,
                  now_us,
                  find_conn_by_peer,
                  details~,
                )
                break
              }
              fk += 1
            }
          }
          _ => ()
        }
      @session.FetchFinished(request_id~, ..) => {
        let mut fk = 0
        while fk < self.upstream_fetches.length() {
          if self.upstream_fetches[fk].up_req_id == request_id {
            let fp = self.upstream_fetches[fk]
            if fp.down_uni_sid is Some(usid) {
              ignore(self.upstream_fetches.remove(fk))
              if find_conn_by_peer(fp.down_peer) is Some((_, d_sess)) {
                d_sess.write(usid, b"", fin=true)
              }
            } else {
              // Unidirectional FETCH stream finished before REQUEST_OK was dispatched; retain
              // proxy so `ResponseReceived(RequestOk)` flushes `pending_wire` with `fin=true`.
              fp.fetch_eof = true
            }
            break
          }
          fk += 1
        }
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
        // Check if an in-flight upstream FETCH proxy control stream closed before receiving data.
        let mut fi = 0
        while fi < self.upstream_fetches.length() {
          if self.upstream_fetches[fi].srv_bsid == stream_id &&
            !self.upstream_fetches[fi].responded {
            let fp = self.upstream_fetches.remove(fi)
            fail_upstream_fetch(
              fp, @wire.req_err_internal_error, b"upstream fetch stream closed",
              now_us, find_conn_by_peer,
            )
            break
          }
          fi += 1
        }
        // Dispatch exact cleanup by `SubStreamKind`!
        match self.remove_req_stream(stream_id) {
          Some(SubSubscribe(orig_req_id)) =>
            ignore(
              relay.unsubscribe(
                self.peer_id,
                orig_req_id,
                on_upstream=handle_upstream,
              ),
            )
          Some(SubTracks(orig_req_id, _)) =>
            ignore(
              relay.unsubscribe_tracks(
                self.peer_id,
                orig_req_id,
                on_upstream=handle_upstream,
              ),
            )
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
          Some(UpstreamSub(_, track, track_alias)) => {
            relay.unregister_publisher(
              self.peer_id,
              track_alias,
              on_downstream=deliver_downstream_ctrl,
            )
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
