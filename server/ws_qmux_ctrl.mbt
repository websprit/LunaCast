///|
/// WebSocket `QMUX-v1` Control-Plane Dispatch, Structured `ActiveWsPeer`, and Cross-Transport
/// SFU / Upstream / Empty-Room GC Helpers (`server/ws_qmux_ctrl.mbt`).

///|
fn ws_remove_req_stream(
  wp : ActiveWsPeer,
  stream_id : UInt64,
) -> SubStreamKind? {
  remove_grant_from_list(wp.stream_grants, stream_id)
  for i = 0; i < wp.req_streams.length(); i = i + 1 {
    if wp.req_streams[i].0 == stream_id {
      return Some(wp.req_streams.remove(i).1)
    }
  }
  None
}

///|
priv struct ActiveWsPeer {
  peer_id : @relay.PeerId
  mut last_claims : AuthClaims?
  stream_grants : Array[StreamAuthGrant]
  mut max_bitrate_bps : Int64
  mut est_bitrate_bps : Int64
  mut tx_in_flight_bytes : Int64
  req_streams : Array[(UInt64, SubStreamKind)]
  pending_rendezvous : Array[PendingRendezvous]
  published_tracks : Array[@wire.FullTrackName]
  published_prefixes : Array[@wire.TrackNamespace]
  bwe : @sfu.PeerBandwidthAllocator
  switcher : @sfu.SimulcastSwitcher
  wake_rx_fn : () -> Unit
  kick_fn : (UInt64) -> Unit
  cascade_err_fn : (UInt64, UInt64, Bytes) -> Unit
  dc_fn : (@relay.DownstreamControl) -> Unit
  ns_fn : (@relay.NamespaceNotify) -> Unit
  ext_ns_fn : (@wire.TrackNamespace, Bool) -> Unit
  send_track_update_fn : (@wire.FullTrackName, Array[@wire.MessageParam]) -> Bool
  pull_waiter_ok_fn : (
    UInt64,
    UInt64,
    Array[@wire.MessageParam],
    Array[@wire.KeyValuePair],
  ) -> Unit
  pull_waiter_err_fn : (UInt64, UInt64, Bytes, Array[@wire.KeyValuePair]) -> Unit
}

///|
fn WorkerRuntime::deliver_ns_any(
  self : WorkerRuntime,
  note : @relay.NamespaceNotify,
  now_us : Int64,
) -> Unit {
  let find_conn = fn(pid : @relay.PeerId) { self.find_conn_by_peer(pid) }
  deliver_ns_notify_to_peer(note, now_us, find_conn, on_ws_ns=ws_note => {
    let target_peer = match ws_note {
      @relay.Announced(peer~, ..) | @relay.Done(peer~, ..) => peer
    }
    if self.ws_peers.get(target_peer) is Some(wp) {
      (wp.ns_fn)(ws_note)
    }
  })
}

///|
fn WorkerRuntime::deliver_pull_ok_any(
  self : WorkerRuntime,
  peer : @relay.PeerId,
  sid : UInt64,
  alias_id : UInt64,
  ok_params : Array[@wire.MessageParam],
  tprops : Array[@wire.KeyValuePair],
) -> Unit {
  if self.ws_peers.get(peer) is Some(wp) {
    (wp.pull_waiter_ok_fn)(sid, alias_id, ok_params, tprops)
  }
}

///|
fn WorkerRuntime::deliver_pull_err_any(
  self : WorkerRuntime,
  peer : @relay.PeerId,
  sid : UInt64,
  code : UInt64,
  reason : Bytes,
  details : Array[@wire.KeyValuePair],
) -> Unit {
  if self.ws_peers.get(peer) is Some(wp) {
    (wp.pull_waiter_err_fn)(sid, code, reason, details)
  }
}

///|
fn WorkerRuntime::active_sibling_sink_count(
  self : WorkerRuntime,
  track : @wire.FullTrackName,
) -> Int32 {
  let tkey = @relay.encode_track_key(track)
  match self.sibling_sinks.get(tkey) {
    Some(arr) => {
      let mut n = 0
      for s in arr {
        if s.active {
          n += 1
        }
      }
      n
    }
    None => 0
  }
}

///|
/// Total active downstream demand across BOTH local `RelayEngine` subscribers AND intra-node L2
/// `SiblingSubSink` consumers so `DynacastController` never pauses a track watched on sibling cores!
fn WorkerRuntime::total_downstream_demand(
  self : WorkerRuntime,
  track : @wire.FullTrackName,
) -> Int32 {
  self.relay.active_unpaused_subscribers(track) +
  self.active_sibling_sink_count(track)
}

///|
/// Reclaim virtual `lunacast/v1/room/<id>/catalog` tracks, aliases, speaker observers, and L2/L3
/// route entries 3 seconds after a room becomes empty and has zero remaining consumers.
fn WorkerRuntime::reap_empty_room_catalogs(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  now_us : Int64,
) -> Unit {
  if self.room_catalog_aliases.is_empty() && self.room_speakers.is_empty() {
    return
  }
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  let stale_speakers : Array[String] = []
  for rid, _ in self.room_speakers {
    if !self.rooms.has_room(rid) && !self.room_catalog_aliases.contains(rid) {
      let has_local_cat = match
        (Some(@msf.room_catalog_track(@cluster.string_to_utf8_bytes(rid))) catch {
          _ => None
        }) {
        Some(cat_tr) => self.relay.find_track(cat_tr) is Some(_)
        None => false
      }
      if !has_local_cat {
        stale_speakers.push(rid)
      }
    }
  }
  for rid in stale_speakers {
    self.room_speakers.remove(rid)
    self.parsed_room_catalogs.remove(rid)
    self.audio_speaker_tid_cache.clear()
  }

  let to_reap : Array[(String, UInt64)] = []
  for rid, alias_id in self.room_catalog_aliases {
    if self.rooms.has_room(rid) {
      self.room_catalog_empty_since.remove(rid)
      continue
    }
    let since_ms = match self.room_catalog_empty_since.get(rid) {
      Some(t) => t
      None => {
        self.room_catalog_empty_since[rid] = now_ms
        now_ms
      }
    }
    if now_ms >= since_ms && now_ms - since_ms >= 3_000UL {
      let rid_bytes = @cluster.string_to_utf8_bytes(rid)
      if (Some(@msf.room_catalog_track(rid_bytes)) catch { _ => None })
        is Some(cat_tr) {
        if !self.has_cascade_consumers(cat_tr) {
          to_reap.push((rid, alias_id))
        }
      } else {
        to_reap.push((rid, alias_id))
      }
    }
  }
  for item in to_reap {
    let (rid, alias_id) = item
    self.room_catalog_aliases.remove(rid)
    self.room_catalog_empty_since.remove(rid)
    self.room_speakers.remove(rid)
    self.parsed_room_catalogs.remove(rid)
    self.relay.unregister_publisher(self.sfu_pub_peer, alias_id, on_downstream=dc => {
      self.deliver_dc_any(dc, now_us)
    })
    let rid_bytes = @cluster.string_to_utf8_bytes(rid)
    if (Some(@msf.room_catalog_track(rid_bytes)) catch { _ => None })
      is Some(cat_tr) {
      self.close_sibling_sinks_for_track(cat_tr)
      self.remove_local_ns_if_unused(cat_tr.track_ns, ctx.pending_ns_withdraws)
    }
  }
}

///|
fn execute_ws_subscribe_once(
  rt : WorkerRuntime,
  ctx : WorkerRunCtx,
  wp : ActiveWsPeer,
  moqt : @session.MoqtSession,
  pending_rv : Array[PendingRendezvous],
  stream_id : UInt64,
  request_id : UInt64,
  track : @wire.FullTrackName,
  params : Array[@wire.MessageParam],
  allow_hold : Bool,
  cur_us : Int64,
  cur_ms : UInt64,
  started_ms~ : UInt64 = 0UL,
) -> Bool {
  let mut triggered_cascade = false
  if rt.relay.find_track(track) is None {
    triggered_cascade = rt.handle_sub_miss(ctx, track)
  }
  let find_conn = fn(pid : @relay.PeerId) { rt.find_conn_by_peer(pid) }
  let mut last_opened_pull : (ActivePeerConn, UInt64)? = None
  let mut upstream_open_failed = false
  let handle_upstream = fn(uact : @relay.UpstreamAction) -> Unit {
    dispatch_upstream_action(
      uact,
      cur_us,
      cur_ms,
      find_conn,
      rt.relay,
      ws_peers=rt.ws_peers,
      on_opened_pull=(c, sid) => last_opened_pull = Some((c, sid)),
      on_open_failed=() => upstream_open_failed = true,
    )
  }
  let inc_props = params_include_properties(params)
  match
    rt.relay.subscribe(
      wp.peer_id,
      request_id,
      track,
      params~,
      now_ms=cur_ms,
      on_upstream=handle_upstream,
    ) {
    @relay.Ok(track_id=tid, tx_alias~, largest~, ..) => {
      if upstream_open_failed {
        ignore(rt.relay.unsubscribe(wp.peer_id, request_id))
        ignore(
          moqt.respond_error(
            stream_id,
            @wire.req_err_internal_error,
            reason=b"failed opening upstream subscribe stream",
          ),
        )
        return true
      }
      if wp.req_streams.length() >= max_req_streams_per_conn {
        ignore(rt.relay.unsubscribe(wp.peer_id, request_id))
        ignore(
          moqt.respond_error(
            stream_id,
            @wire.req_err_excessive_load,
            reason=b"request stream limit reached",
          ),
        )
        return true
      }
      wp.req_streams.push((stream_id, SubSubscribe(request_id)))
      let inflight_opt = match last_opened_pull {
        Some(p) => Some(p)
        None =>
          if !rt.relay.is_publisher_bound(track) {
            rt.find_inflight_pull_by_track(tid)
          } else {
            None
          }
      }
      if inflight_opt is Some((up_conn, srv_bsid)) {
        for pull in up_conn.upstream_pulls {
          if pull.srv_bsid == srv_bsid {
            pull.waiters.push(
              (wp.peer_id, stream_id, request_id, tx_alias, inc_props),
            )
            break
          }
        }
      } else {
        let ok_p : Array[@wire.MessageParam] = []
        if largest is Some((lg, lo)) {
          ok_p.push({
            ptype: @wire.param_largest_object,
            value: @wire.Loc({ group: lg, object: lo, }),
          })
        }
        let tprops = if inc_props { rt.relay.track_properties(tid) } else { [] }
        ignore(
          moqt.respond_subscribe_ok(
            stream_id,
            tx_alias,
            params=ok_p,
            track_properties=tprops,
          ),
        )
        let setup_dur = if started_ms > 0UL && cur_ms >= started_ms {
          cur_ms - started_ms
        } else {
          0UL
        }
        rt.observe_sub_setup_ms(setup_dur)
      }
      true
    }
    @relay.Rejected(code~, reason~) => {
      if code == @wire.req_err_does_not_exist && allow_hold {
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
        if hold_ms > 0UL && pending_rv.length() < max_rendezvous_per_conn {
          pending_rv.push({
            stream_id,
            request_id,
            track,
            params,
            created_ms: cur_ms,
            deadline_ms: cur_ms + hold_ms,
            is_cascade_wait: triggered_cascade && rv_ms == 0UL,
          })
          return false
        }
      }
      ignore(
        moqt.respond_error(
          stream_id,
          code,
          reason=@cluster.string_to_utf8_bytes(reason),
        ),
      )
      true
    }
    @relay.ProtocolError(code~, ..) => {
      (wp.kick_fn)(code)
      false
    }
  }
}

///|
async fn dispatch_ws_moqt_events(
  rt : WorkerRuntime,
  ctx : WorkerRunCtx,
  wp : ActiveWsPeer,
  moqt : @session.MoqtSession,
  pending_rv : Array[PendingRendezvous],
  cur_us : Int64,
  cur_ms : UInt64,
  check_ws_auth : (UInt64, AuthAction, @wire.TrackNamespace, Bytes) -> Bool,
  alloc_srv_uni : () -> UInt64,
  send_stream_sliced : async (UInt64, Bytes, Bool) -> Unit,
) -> Bool {
  let find_conn = fn(pid : @relay.PeerId) { rt.find_conn_by_peer(pid) }
  let deliver_dc = fn(dc : @relay.DownstreamControl) {
    rt.deliver_dc_any(dc, cur_us)
  }
  let deliver_ns = fn(note : @relay.NamespaceNotify) {
    rt.deliver_ns_any(note, cur_us)
  }
  let handle_upstream = fn(uact : @relay.UpstreamAction) -> Unit {
    dispatch_upstream_action(
      uact,
      cur_us,
      cur_ms,
      find_conn,
      rt.relay,
      ws_peers=rt.ws_peers,
    )
  }

  for ev in moqt.take_events() {
    match ev {
      @session.RequestReceived(stream_id~, msg~) =>
        match msg {
          @wire.ControlMsg::Publish(track~, track_alias~, track_properties~, ..) =>
            if check_ws_auth(
                stream_id,
                PublishTrack,
                track.track_ns,
                track.name,
              ) {
              if @wire.find_unsupported_mandatory_track_property(
                  track_properties[:],
                )
                is Some(bad_prop) {
                ignore(
                  moqt.respond_error(
                    stream_id,
                    @wire.req_err_unsupported_extension,
                    reason=b"unsupported mandatory track property",
                    details=[@wire.encode_unsupported_property_detail(bad_prop)],
                  ),
                )
              } else if wp.req_streams.length() >= max_req_streams_per_conn {
                ignore(
                  moqt.respond_error(
                    stream_id,
                    @wire.req_err_excessive_load,
                    reason=b"request stream limit reached",
                  ),
                )
              } else if rt.check_sfu_publish_quota(track) is Some(q_err) {
                ignore(
                  moqt.respond_error(
                    stream_id,
                    @wire.req_err_excessive_load,
                    reason=@cluster.string_to_utf8_bytes(q_err),
                  ),
                )
              } else {
                let (ws_kind, ws_cache) = @relay.classify_track_kind_and_cache(
                  track,
                )
                if rt.relay.register_publisher(
                    wp.peer_id,
                    track,
                    track_alias,
                    kind=ws_kind,
                    cache_mode?=ws_cache,
                    track_properties~,
                    now_ms=cur_ms,
                    allow_replace=false,
                    on_downstream=deliver_dc,
                  )
                  is Some(_) {
                  wp.published_tracks.push(track)
                  wp.req_streams.push((stream_id, PubTrack(track, track_alias)))
                  ignore(moqt.respond_ok(stream_id))
                  rt.note_track_published_for_metrics(track, cur_us)
                  rt.on_sfu_track_published(
                    wp.peer_id,
                    track,
                    cur_us,
                    ctx=Some(ctx),
                  )
                  rt.notify_local_publish(ctx, track.track_ns)
                } else {
                  ignore(
                    moqt.respond_error(stream_id, @wire.req_err_excessive_load),
                  )
                }
              }
            }
          @wire.ControlMsg::PublishNamespace(prefix~, ..) =>
            if check_ws_auth(stream_id, PublishNamespace, prefix, b"") {
              if wp.req_streams.length() >= max_req_streams_per_conn ||
                wp.published_prefixes.length() >= max_published_per_conn {
                ignore(
                  moqt.respond_error(stream_id, @wire.req_err_excessive_load),
                )
              } else if rt.relay.publish_namespace(
                  wp.peer_id,
                  prefix,
                  deliver_ns,
                ) {
                wp.published_prefixes.push(prefix)
                wp.req_streams.push((stream_id, PubNamespace(prefix)))
                ignore(moqt.respond_ok(stream_id))
                rt.notify_local_publish(ctx, prefix)
              } else {
                ignore(
                  moqt.respond_error(stream_id, @wire.req_err_does_not_exist),
                )
              }
            }
          @wire.ControlMsg::Subscribe(request_id~, track~, params~) =>
            if check_ws_auth(
                stream_id,
                SubscribeTrack,
                track.track_ns,
                track.name,
              ) {
              ignore(
                execute_ws_subscribe_once(
                  rt,
                  ctx,
                  wp,
                  moqt,
                  pending_rv,
                  stream_id,
                  request_id,
                  track,
                  params,
                  true,
                  cur_us,
                  cur_ms,
                  started_ms=cur_ms,
                ),
              )
            }
          @wire.ControlMsg::Fetch(request_id~, track~, params~) =>
            if check_ws_auth(stream_id, FetchTrack, track.track_ns, track.name) {
              let (flt, desc, inc_props, bad_flt) = parse_fetch_params(params)
              if bad_flt {
                ignore(
                  moqt.respond_error(stream_id, @wire.req_err_invalid_filter),
                )
              } else {
                let fbuf = Buffer(capacity=512)
                match
                  rt.relay.handle_fetch(
                    wp.peer_id,
                    request_id,
                    track,
                    flt,
                    descending=desc,
                    now_ms=cur_ms,
                    params~,
                    fbuf,
                  ) {
                  @relay.ServedFromCache(track_id=ftid, ..) => {
                    let tprops = if inc_props {
                      rt.relay.track_properties(ftid)
                    } else {
                      []
                    }
                    ignore(
                      moqt.respond_ok(
                        stream_id,
                        track_properties=tprops,
                        fin=true,
                      ),
                    )
                    let fsid = alloc_srv_uni()
                    send_stream_sliced(fsid, fbuf.to_bytes(), true)
                  }
                  @relay.CacheMiss(..) =>
                    ignore(
                      moqt.respond_error(stream_id, @wire.req_err_invalid_range),
                    )
                  @relay.Error(code~, reason~) =>
                    ignore(
                      moqt.respond_error(
                        stream_id,
                        code,
                        reason=@cluster.string_to_utf8_bytes(reason),
                      ),
                    )
                }
              }
            }
          @wire.ControlMsg::TrackStatus(track~, params=ts_p, ..) =>
            if check_ws_auth(stream_id, TrackStatus, track.track_ns, track.name) {
              let tprops = if params_include_properties(ts_p) {
                rt.relay.track_properties_by_name(track)
              } else {
                []
              }
              match rt.relay.query_track_status(track) {
                Some(Some((lg, lo))) =>
                  ignore(
                    moqt.respond_ok(
                      stream_id,
                      params=[
                        {
                          ptype: @wire.param_largest_object,
                          value: @wire.Loc({ group: lg, object: lo, }),
                        },
                      ],
                      track_properties=tprops,
                      fin=true,
                    ),
                  )
                Some(None) =>
                  ignore(
                    moqt.respond_ok(
                      stream_id,
                      track_properties=tprops,
                      fin=true,
                    ),
                  )
                None =>
                  ignore(
                    moqt.respond_error(stream_id, @wire.req_err_does_not_exist),
                  )
              }
            }
          @wire.ControlMsg::SubscribeNamespace(request_id~, prefix~, ..) =>
            if check_ws_auth(stream_id, SubscribeNamespace, prefix, b"") {
              if wp.req_streams.length() >= max_req_streams_per_conn {
                ignore(
                  moqt.respond_error(stream_id, @wire.req_err_excessive_load),
                )
                continue
              }
              let init_notes : Array[@relay.NamespaceNotify] = []
              if rt.relay.subscribe_namespace(wp.peer_id, request_id, prefix, n => {
                  init_notes.push(n)
                }) {
                wp.req_streams.push(
                  (stream_id, SubNamespace(request_id, prefix)),
                )
                ignore(moqt.respond_ok(stream_id))
                for n in init_notes {
                  if n is @relay.Announced(suffix~, ..) {
                    ignore(
                      moqt.send_namespace_msg(
                        stream_id,
                        @wire.ControlMsg::Namespace(suffix~, params=[]),
                      ),
                    )
                  }
                }
                for
                  ext_sfx in rt.query_external_ns_suffixes(ctx, prefix, cur_ms) {
                  let mut seen = false
                  for n in init_notes {
                    if n is @relay.Announced(suffix~, ..) && suffix == ext_sfx {
                      seen = true
                      break
                    }
                  }
                  if !seen {
                    ignore(
                      moqt.send_namespace_msg(
                        stream_id,
                        @wire.ControlMsg::Namespace(suffix=ext_sfx, params=[]),
                      ),
                    )
                  }
                }
              } else {
                ignore(
                  moqt.respond_error(stream_id, @wire.req_err_excessive_load),
                )
              }
            }
          _ =>
            ignore(moqt.respond_error(stream_id, @wire.req_err_not_supported))
        }
      @session.RequestUpdateReceived(stream_id~, params~, ..) => {
        let mut found_sub : UInt64? = None
        for item in wp.req_streams {
          if item.0 == stream_id && item.1 is SubSubscribe(orig_rid) {
            found_sub = Some(orig_rid)
            break
          }
        }
        match found_sub {
          Some(orig_rid) => {
            let mut auth_ok = true
            if rt.relay.subscription_track(wp.peer_id, orig_rid) is Some(sub_tr) {
              auth_ok = check_ws_auth(
                stream_id,
                SubscribeTrack,
                sub_tr.track_ns,
                sub_tr.name,
              )
            }
            if !auth_ok {
              ignore(ws_remove_req_stream(wp, stream_id))
              remove_grant_from_list(wp.stream_grants, stream_id)
              ignore(
                rt.relay.unsubscribe(
                  wp.peer_id,
                  orig_rid,
                  on_upstream=handle_upstream,
                ),
              )
              ignore(
                moqt.send_publish_done(
                  stream_id,
                  @wire.pub_done_update_failed,
                  0UL,
                  reason=b"authorization expired or revoked",
                ),
              )
            } else if rt.relay.update_subscription(
                wp.peer_id,
                orig_rid,
                params,
                on_upstream=handle_upstream,
              ) {
              ignore(moqt.respond_ok(stream_id))
            } else {
              ignore(ws_remove_req_stream(wp, stream_id))
              remove_grant_from_list(wp.stream_grants, stream_id)
              ignore(
                moqt.respond_error(stream_id, @wire.req_err_invalid_filter),
              )
              ignore(
                rt.relay.unsubscribe(
                  wp.peer_id,
                  orig_rid,
                  on_upstream=handle_upstream,
                ),
              )
              ignore(
                moqt.send_publish_done(
                  stream_id,
                  @wire.pub_done_update_failed,
                  0UL,
                  reason=b"subscription update failed",
                ),
              )
            }
          }
          None =>
            ignore(moqt.respond_error(stream_id, @wire.req_err_not_supported))
        }
      }
      @session.StreamMessage(
        stream_id~,
        msg=@wire.ControlMsg::PublishDone(status_code~, reason~, ..),
      ) => {
        let mut i = 0
        while i < wp.req_streams.length() {
          if wp.req_streams[i].0 == stream_id &&
            wp.req_streams[i].1 is PubTrack(tr, alias_id) {
            ignore(wp.req_streams.remove(i))
            remove_ws_track_once(wp.published_tracks, tr)
            rt.relay.unregister_publisher(
              wp.peer_id,
              alias_id,
              status_code~,
              reason~,
              on_downstream=deliver_dc,
            )
            if !rt.relay.is_publisher_bound(tr) {
              rt.on_sfu_track_unpublished(tr, cur_ms)
              rt.close_sibling_sinks_for_track(tr)
              rt.remove_local_ns_if_unused(
                tr.track_ns,
                ctx.pending_ns_withdraws,
              )
            }
            break
          }
          i += 1
        }
      }
      @session.StreamMessage(
        stream_id~,
        msg=@wire.ControlMsg::PublishStateNotify(params~),
      ) =>
        for item in wp.req_streams {
          if item.0 == stream_id && item.1 is PubTrack(tr, _) {
            rt.relay.on_upstream_publish_state_notify(tr, params, deliver_dc)
            break
          }
        }
      @session.RequestClosed(stream_id~, ..) => {
        let mut rvi = 0
        while rvi < pending_rv.length() {
          if pending_rv[rvi].stream_id == stream_id {
            ignore(pending_rv.remove(rvi))
            break
          }
          rvi += 1
        }
        let mut i = 0
        while i < wp.req_streams.length() {
          if wp.req_streams[i].0 == stream_id {
            match wp.req_streams.remove(i).1 {
              SubSubscribe(rid) =>
                ignore(
                  rt.relay.unsubscribe(
                    wp.peer_id,
                    rid,
                    on_upstream=handle_upstream,
                  ),
                )
              SubNamespace(rid, pfx) =>
                ignore(rt.relay.unsubscribe_namespace(wp.peer_id, rid, pfx))
              PubTrack(tr, alias_id) => {
                remove_ws_track_once(wp.published_tracks, tr)
                rt.relay.unregister_publisher(
                  wp.peer_id,
                  alias_id,
                  on_downstream=deliver_dc,
                )
                if !rt.relay.is_publisher_bound(tr) {
                  rt.on_sfu_track_unpublished(tr, cur_ms)
                  rt.close_sibling_sinks_for_track(tr)
                  rt.remove_local_ns_if_unused(
                    tr.track_ns,
                    ctx.pending_ns_withdraws,
                  )
                }
              }
              PubNamespace(pfx) => {
                remove_ws_ns_once(wp.published_prefixes, pfx)
                ignore(
                  rt.relay.unpublish_namespace(wp.peer_id, pfx, deliver_ns),
                )
                rt.remove_local_ns_if_unused(pfx, ctx.pending_ns_withdraws)
              }
              _ => ()
            }
            break
          }
          i += 1
        }
      }
      @session.SubgroupFinished(
        track_alias~,
        group_id~,
        subgroup_id~,
        end_of_group~,
        ..
      ) => {
        rt.relay.on_subgroup_finished(
          wp.peer_id,
          track_alias,
          group_id,
          end_of_group,
          subgroup_id~,
          now_ms=cur_ms,
        )
        if moqt.rx_track_for_alias(track_alias) is Some(tr_name) {
          rt.broadcast_subgroup_ctl_to_sinks(
            tr_name, @cascade.loop_op_subgroup_fin, group_id, subgroup_id, end_of_group,
          )
        }
      }
      @session.SubgroupReset(track_alias~, group_id~, subgroup_id~, code~, ..) => {
        rt.relay.on_upstream_stream_reset(
          wp.peer_id,
          track_alias,
          group_id,
          subgroup_id,
          code~,
        )
        if moqt.rx_track_for_alias(track_alias) is Some(tr_name) {
          rt.broadcast_subgroup_ctl_to_sinks(
            tr_name,
            @cascade.loop_op_subgroup_reset,
            group_id,
            subgroup_id,
            false,
            reset_code=code,
          )
        }
      }
      _ => ()
    }
  }
  !(moqt.state() is @session.Closed(_))
}

///|
fn WorkerRuntime::wake_all_rendezvous(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  now_us : Int64,
) -> Unit {
  let find_conn = fn(pid : @relay.PeerId) { self.find_conn_by_peer(pid) }
  let find_pull = fn(tid : @relay.TrackId) {
    self.find_inflight_pull_by_track(tid)
  }
  for cid, pc in self.conns {
    if self.sess_refs.get(cid) is Some(s) {
      pc.tick_rendezvous(
        s,
        self.relay,
        now_us,
        on_local_sub_miss=tr => self.handle_sub_miss(ctx, tr),
        find_conn_by_peer=find_conn,
        find_inflight_pull_by_track=find_pull,
      )
    }
  }
  for cid, pc in self.mesh_conns {
    if self.mesh_sess_refs.get(cid) is Some(s) {
      pc.tick_rendezvous(
        s,
        self.relay,
        now_us,
        on_local_sub_miss=tr => self.handle_sub_miss(ctx, tr),
        find_conn_by_peer=find_conn,
        find_inflight_pull_by_track=find_pull,
      )
    }
  }
  for _, wp in self.ws_peers {
    (wp.wake_rx_fn)()
  }
}

///|
fn WorkerRuntime::notify_local_publish(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  ns : @wire.TrackNamespace,
) -> Unit {
  self.wake_all_rendezvous(ctx, ctx.clock.now_us())
  let key = lease_key(ns)
  if self.local_published_ns.contains(key) ||
    self.local_published_ns.length() >= @cluster.default_max_routes {
    return
  }
  self.route_leases.dirty = true
  self.local_published_ns[key] = ns
  ignore(ctx.pending_ns_announces.try_put(ns) catch { _ => false })
}

///|
fn WorkerRuntime::cleanup_dead_peer(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  pc : ActivePeerConn,
  now_us : Int64,
) -> Unit {
  if pc.media_trace is Some(trace) {
    for slot in pc.out_uni {
      trace.finish(slot.quic_sid, true)
    }
  }
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  let find_conn = fn(pid : @relay.PeerId) { self.find_conn_by_peer(pid) }
  for sact in pc.switcher.clear(self.dynacast, now_ms) {
    if sact is @sfu.Dynacast(dact) {
      self.dispatch_dynacast_action(dact, now_us)
    }
  }
  self.clear_peer_switcher_watches(pc.peer_id)
  pc.bwe.clear()
  pc.fail_all_upstream_pulls(self.relay, now_us, find_conn, on_ws_pull_err=(
    peer,
    sid,
    code,
    reason,
    details,
  ) => self.deliver_pull_err_any(peer, sid, code, reason, details))
  ignore(
    self.relay.remove_peer(
      pc.peer_id,
      on_notify=note => self.deliver_ns_any(note, now_us),
      on_downstream=dc => self.deliver_dc_any(dc, now_us),
    ),
  )
  for pfx in pc.published_prefixes {
    self.remove_local_ns_if_unused(pfx, ctx.pending_ns_withdraws)
  }
  for tr in pc.published_tracks {
    self.on_sfu_track_unpublished(tr, now_ms)
    self.close_sibling_sinks_for_track(tr)
    self.remove_local_ns_if_unused(tr.track_ns, ctx.pending_ns_withdraws)
  }
}

///|
fn WorkerRuntime::close_l2_ctrl_conns(self : WorkerRuntime) -> Unit {
  let keys : Array[String] = []
  for k, tcp in self.l2_ctrl_conns {
    tcp.close()
    keys.push(k)
  }
  for k in keys {
    self.l2_ctrl_conns.remove(k)
  }
}
