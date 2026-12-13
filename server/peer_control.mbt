///|
/// MOQT `draft-23` Control-Plane Dispatch, Upstream Pull Coordination & Rendezvous Handling:
/// - Routes `NamespaceNotify` & `DownstreamControl` (`PublishDone` / `InitiatePublish`) across peers
/// - Dispatches `MoqtSession` request/response/closure events (`execute_subscribe_once` &
///   `handle_request_update` live in `peer_subscribe.mbt`)

///|
/// Dispatch `MoqtSession` control & lifecycle events into `relay` and invoke local/cascade hooks.
fn ActivePeerConn::dispatch_moqt_events(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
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
  find_conn_by_peer : (@relay.PeerId) -> (ActivePeerConn, @driver.QuicPeer)?,
  find_inflight_pull_by_track : (@relay.TrackId) -> (ActivePeerConn, UInt64)?,
  query_external_ns_suffixes~ : (@wire.TrackNamespace, UInt64) -> Array[
    @wire.TrackNamespace,
  ] = (_, _) => [],
  on_subgroup_reset~ : (@wire.FullTrackName, UInt64, UInt64, UInt64) -> Unit = (
    _,
    _,
    _,
    _,
  ) => (),
  on_ws_dc~ : (@relay.DownstreamControl) -> Unit = _ => (),
  on_ws_ns~ : (@relay.NamespaceNotify) -> Unit = _ => (),
  on_ws_pull_ok~ : (
    @relay.PeerId,
    UInt64,
    UInt64,
    Array[@wire.MessageParam],
    Array[@wire.KeyValuePair],
  ) -> Unit = (_, _, _, _, _) => (),
  on_ws_pull_err~ : (
    @relay.PeerId,
    UInt64,
    UInt64,
    Bytes,
    Array[@wire.KeyValuePair],
  ) -> Unit = (_, _, _, _, _) => (),
  check_publish_quota~ : (@wire.FullTrackName) -> String? = _ => None,
  on_sub_ok_ms~ : (UInt64) -> Unit = _ => (),
) -> Unit {
  let deliver_ns_notify = fn(note : @relay.NamespaceNotify) -> Unit {
    deliver_ns_notify_to_peer(note, now_us, find_conn_by_peer, on_ws_ns~)
  }
  let deliver_downstream_ctrl = fn(dc : @relay.DownstreamControl) -> Unit {
    deliver_downstream_ctrl_to_peer(dc, now_us, find_conn_by_peer, on_ws_dc~)
  }
  let handle_upstream = fn(uact : @relay.UpstreamAction) -> Unit {
    dispatch_upstream_action(
      uact,
      now_us,
      now_ms,
      find_conn_by_peer,
      relay,
      ws_peers=self.ws_peers,
    )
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
            if !self.check_request_auth(
                stream_id,
                PublishTrack,
                track.track_ns,
                track_name=track.name,
              ) {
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
            } else if !self.is_mesh && check_publish_quota(track) is Some(q_err) {
              ignore(
                self.moqt.respond_error(
                  stream_id,
                  @wire.req_err_excessive_load,
                  reason=@cluster.string_to_utf8_bytes(q_err),
                ),
              )
            } else {
              let (tr_kind, tr_cache) = @relay.classify_track_kind_and_cache(
                track,
              )
              match
                relay.register_publisher(
                  self.peer_id,
                  track,
                  track_alias,
                  kind=tr_kind,
                  cache_mode?=tr_cache,
                  track_properties~,
                  now_ms~,
                  allow_replace=self.is_mesh,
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
                track_name=track.name,
              ) {
              continue
            }
            ignore(
              self.execute_subscribe_once(
                sess,
                relay,
                stream_id,
                request_id,
                track,
                params,
                true,
                now_us,
                on_local_sub_miss,
                find_conn_by_peer,
                find_inflight_pull_by_track,
                started_ms=now_ms,
                on_sub_ok_ms~,
              ),
            )
            if self.closed {
              return
            }
          }
          @wire.ControlMsg::Fetch(request_id~, track~, params~) => {
            if self.stopped_bidi.contains(stream_id) {
              self.moqt.on_stop_sending(stream_id)
              continue
            }
            if !self.check_request_auth(
                stream_id,
                FetchTrack,
                track.track_ns,
                track_name=track.name,
              ) {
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
              let repair = self.video_repair(relay, track, params, filter)
              if repair is Some(_) && !self.admit_repair(sess, now_ms) {
                ignore(
                  self.moqt.respond_error(
                    stream_id, @wire.req_err_excessive_load,
                  ),
                )
                continue
              }
              let fbuf = Buffer(capacity=1024)
              match
                relay.handle_fetch(
                  self.peer_id,
                  request_id,
                  track,
                  filter,
                  descending=desc,
                  now_ms~,
                  params~,
                  fbuf,
                ) {
                @relay.ServedFromCache(track_id=ftid, objects_written~) => {
                  let ok_params : Array[@wire.MessageParam] = []
                  if relay.query_track_status(track) is Some(Some((lg, lo))) {
                    ok_params.push({
                      ptype: @wire.param_largest_object,
                      value: @wire.Loc({ group: lg, object: lo, }),
                    })
                  }
                  if repair is Some(target) && objects_written == 1 {
                    target.trace("cache", request_id, fbuf.length())
                    self.reply_repair(
                      sess,
                      target,
                      stream_id,
                      request_id,
                      ok_params,
                      fbuf.to_bytes(),
                      now_ms,
                    )
                    continue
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
                      repair,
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
            if !self.check_request_auth(
                stream_id,
                TrackStatus,
                track.track_ns,
                track_name=track.name,
              ) {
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
        self.handle_request_update(
          sess, relay, stream_id, upd_req_id, params, now_ms, handle_upstream,
        )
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
                if !relay.is_publisher_bound(track) {
                  on_local_track_unpublished(track)
                }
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
                    on_ws_pull_err~,
                  )
                  break
                }
                let upstream_auth_ok = if is_system_reserved_namespace(
                    pull.track.track_ns,
                  ) {
                  false
                } else if self.is_mesh || !self.auth.is_enabled() {
                  true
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
                    Allowed(c) => {
                      record_grant_in_list(self.stream_grants, stream_id, c)
                      true
                    }
                    OpenMode => true
                    _ => false
                  }
                }
                if !upstream_auth_ok {
                  ignore(self.moqt.cancel_request(stream_id))
                  fail_upstream_pull(
                    pull,
                    @wire.req_err_unauthorized,
                    b"upstream publisher not authorized for track",
                    relay,
                    now_us,
                    find_conn_by_peer,
                    on_ws_pull_err~,
                  )
                  break
                }
                let (up_kind, up_cache) = @relay.classify_track_kind_and_cache(
                  pull.track,
                )
                ignore(
                  relay.register_publisher(
                    self.peer_id,
                    pull.track,
                    track_alias,
                    kind=up_kind,
                    cache_mode?=up_cache,
                    track_properties~,
                    now_ms~,
                    allow_replace=self.is_mesh,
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
                  let wtprops = if w_inc_props { track_properties } else { [] }
                  if find_conn_by_peer(w_peer) is Some((w_conn, w_sess)) {
                    ignore(
                      w_conn.moqt.respond_subscribe_ok(
                        w_sid,
                        w_alias,
                        params=ok_params,
                        track_properties=wtprops,
                      ),
                    )
                    w_conn.flush_moqt(w_sess, now_us)
                  } else {
                    on_ws_pull_ok(w_peer, w_sid, w_alias, ok_params, wtprops)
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
                  ignore(self.moqt.stop_fetch_data(fp.up_req_id))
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
                if fp.repair is Some(batch) {
                  // A reset can still follow REQUEST_OK. Keep the deadline
                  // active until the control stream has closed cleanly.
                  batch.params = ok_params.filter(p => {
                    p.ptype == @wire.param_largest_object
                  })
                } else if find_conn_by_peer(fp.down_peer)
                  is Some((d_conn, d_sess)) {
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
                  on_ws_pull_err~,
                )
                break
              }
              k += 1
            }
            let mut fk = 0
            while fk < self.upstream_fetches.length() {
              if self.upstream_fetches[fk].srv_bsid == stream_id {
                let fp = self.upstream_fetches.remove(fk)
                if fp.repair is Some(_) {
                  ignore(self.moqt.cancel_request(stream_id))
                }
                ignore(self.moqt.stop_fetch_data(fp.up_req_id))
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
      @session.FetchReset(request_id~, ..)
      | @session.FetchFinished(request_id~, ..) =>
        for fk, fp in self.upstream_fetches {
          guard fp.up_req_id == request_id else { continue }
          if mev is @session.FetchReset(..) {
            ignore(self.upstream_fetches.remove(fk))
            ignore(self.moqt.cancel_request(fp.srv_bsid))
            fail_upstream_fetch(
              fp, @wire.req_err_internal_error, b"upstream fetch reset", now_us,
              find_conn_by_peer,
            )
          } else if fp.repair is Some(batch) && fp.responded {
            ignore(self.upstream_fetches.remove(fk))
            fp.finish_repair(batch, relay, now_us, find_conn_by_peer)
          } else if fp.down_uni_sid is Some(usid) {
            ignore(self.upstream_fetches.remove(fk))
            if find_conn_by_peer(fp.down_peer) is Some((_, d_sess)) {
              d_sess.write(usid, b"", fin=true)
            }
          } else {
            // A repair also waits for the control FIN.
            fp.fetch_eof = true
          }
          break
        }
      @session.RequestClosed(stream_id~, complete~) => {
        self.stopped_bidi.retain(sid => sid != stream_id)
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
              pull,
              @wire.req_err_internal_error,
              b"upstream subscribe stream closed",
              relay,
              now_us,
              find_conn_by_peer,
              on_ws_pull_err~,
            )
            break
          }
          ui += 1
        }
        for fi, fp in self.upstream_fetches {
          guard fp.srv_bsid == stream_id && !fp.responded else { continue }
          if complete && fp.repair is Some(batch) {
            // The session requires REQUEST_OK before a successful FETCH FIN.
            fp.responded = true
            if fp.fetch_eof {
              ignore(self.upstream_fetches.remove(fi))
              fp.finish_repair(batch, relay, now_us, find_conn_by_peer)
            }
          } else {
            ignore(self.upstream_fetches.remove(fi))
            ignore(self.moqt.stop_fetch_data(fp.up_req_id))
            fail_upstream_fetch(
              fp, @wire.req_err_internal_error, b"upstream fetch stream closed",
              now_us, find_conn_by_peer,
            )
          }
          break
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
      @session.SubgroupReset(track_alias~, group_id~, subgroup_id~, code~, ..) => {
        relay.on_upstream_stream_reset(
          self.peer_id,
          track_alias,
          group_id,
          subgroup_id,
          code~,
        )
        if self.moqt.rx_track_for_alias(track_alias) is Some(tr_name) {
          on_subgroup_reset(tr_name, group_id, subgroup_id, code)
        }
      }
      _ => ()
    }
  }
}

///|
/// Defer `sess.release(sid)` briefly (and until send buffer drains) so late in-flight
/// peer `MAX_STREAM_DATA` / `STOP_SENDING` frames on just-closed bidi/uni streams do not
/// trigger `STREAM_STATE_ERROR ("a frame for a stream that does not exist")` in `moonquic`,
/// while keeping held slots strictly below `QuicServerConfig::default().streams_uni` (`32`)
/// so per-frame unidirectional media publishers never stall on `MAX_STREAMS_UNI` credit!
fn ActivePeerConn::queue_release(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
  sid : UInt64,
  now_us : Int64,
) -> Unit {
  let is_client_uni = (sid & 0x3UL) == 0x2UL
  let hold_us = if is_client_uni { 150_000L } else { 1_000_000L }
  self.pending_releases.push((sid, now_us + hold_us))
  if self.pending_releases.length() > 12 {
    let mut k = 0
    while k < self.pending_releases.length() &&
          self.pending_releases.length() > 12 {
      let (old_sid, _) = self.pending_releases[k]
      if sess.buffered(old_sid) == 0 {
        ignore(self.pending_releases.remove(k))
        sess.release(old_sid)
      } else {
        k += 1
      }
    }
  }
}

///|
fn ActivePeerConn::flush_deferred_releases(
  self : ActivePeerConn,
  sess : @driver.QuicPeer,
  now_us : Int64,
) -> Unit {
  if self.pending_releases.is_empty() {
    return
  }
  let mut i = 0
  while i < self.pending_releases.length() {
    let (sid, due_us) = self.pending_releases[i]
    if now_us >= due_us && sess.buffered(sid) == 0 {
      sess.release(sid)
      ignore(self.pending_releases.remove(i))
    } else {
      i += 1
    }
  }
}
