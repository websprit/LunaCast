///|
/// Server-Side SFU Runtime Integration (`server`):
/// - Bridges `moonquic` `Session.sender` congestion telemetry directly into `@sfu.TransportCongestion`
/// - Publishes synthesized `@sfu.CatalogPublishUpdate` snapshots onto virtual MOQT system tracks
///   `lunacast/v1/room/<id>/catalog` inside `RelayEngine` (live fanout + Late-Join + HTTP `/fetch`)
/// - Exposes authenticated Room Admin HTTP APIs (`/rooms`, `/rooms/<id>/participants`,
///   `/rooms/<id>/participants/<uid>/kick`, `/rooms/<id>/participants/<uid>/mute`,
///   `/rooms/<id>/webhook`) with strict DNS Rebinding + privacy redline (one-way Mute only!)
/// - Runs a bounded asynchronous HMAC-SHA256-signed HTTP Webhook dispatcher coroutine

///|
/// Sample real-time QUIC congestion telemetry from `sess.sender` into `@sfu.TransportCongestion`.
pub fn sample_quic_congestion(
  sess : @conn.Session[@socket.Addr],
  jwt_rate_cap_bps~ : Int64 = 0L,
) -> @sfu.TransportCongestion {
  sample_congestion(
    @driver.QuicPeer::from_moon(sess).sample(),
    jwt_rate_cap_bps~,
  )
}

///|
fn sample_congestion(
  sample : @driver.QuicSample,
  jwt_rate_cap_bps~ : Int64,
) -> @sfu.TransportCongestion {
  let rtt_ms = sample.rtt_us / 1000L
  {
    pacing_rate_bps: sample.pacing_rate_bps,
    cwnd_bytes: sample.cwnd_bytes,
    in_flight_bytes: sample.in_flight_bytes,
    rtt_ms: if rtt_ms > 0L {
      rtt_ms
    } else {
      1L
    },
    pto_count: sample.pto_count,
    jwt_rate_cap_bps,
  }
}

///|
/// Publish a room's synthesized MSF Catalog snapshot into `self.relay` under the virtual track
/// `lunacast/v1/room/<room_id>/catalog`, making it immediately subscribable over QUIC, WebTransport,
/// WebSocket QMUX, and inspectable via `GET /fetch/lunacast/v1/room/<room_id>/catalog`.
pub fn WorkerRuntime::publish_room_catalog_update(
  self : WorkerRuntime,
  upd : @sfu.CatalogPublishUpdate,
  now_ms : UInt64,
) -> Unit {
  let alias_id = match self.room_catalog_aliases.get(upd.room_id) {
    Some(a) => a
    None => {
      let a = self.alloc_virtual_alias()
      self.room_catalog_aliases[upd.room_id] = a
      ignore(
        self.relay.register_publisher(
          self.sfu_pub_peer,
          upd.catalog_track,
          a,
          kind=Data,
          track_properties=[
            @wire.IntPair(@wire.prop_max_cache_duration, 60_000UL),
          ],
          cache_mode=KeyframeOnly,
          now_ms~,
        ),
      )
      a
    }
  }
  let snap = upd.snapshot_json
  if !catalog_within_size_limit(self.cfg, snap[:]) {
    self.audit(
      "catalog_quota_exceeded",
      "system",
      upd.room_id,
      "",
      413,
      detail="catalog size \{snap.length()} exceeds max_catalog_bytes=\{self.cfg.max_catalog_bytes}",
    )
    return
  }
  let chunk : @wire.ObjectChunk = {
    delivery: @wire.Subgroup,
    track_alias: alias_id,
    request_id: 0UL,
    group_id: upd.group_id,
    subgroup_id: 0UL,
    object_id: 0UL,
    priority: b'\x10',
    default_priority: false,
    end_of_group: true,
    status: @wire.obj_status_normal,
    properties: b""[:],
    payload_len: snap.length(),
    offset: 0,
    data: snap[:],
  }
  ignore(
    self.relay.on_object_chunk(self.sfu_pub_peer, chunk, now_ms, on_ingested=(
      tr,
      fobj,
    ) => self.push_to_sibling_sinks(tr, fobj)),
  )
  self.relay.on_subgroup_finished(
    self.sfu_pub_peer,
    alias_id,
    upd.group_id,
    true,
    subgroup_id=0UL,
    now_ms~,
  )
  self.broadcast_subgroup_ctl_to_sinks(
    upd.catalog_track,
    @cascade.loop_op_subgroup_fin,
    upd.group_id,
    0UL,
    true,
  )
}

///|
fn WorkerRuntime::enqueue_pending_room_webhooks(self : WorkerRuntime) -> Unit {
  for ev in self.rooms.take_webhooks() {
    let url = if !ev.webhook_url.is_empty() {
      ev.webhook_url
    } else {
      self.rooms.room_webhook_url(ev.room_id)
    }
    if !url.is_empty() {
      ignore(self.webhook_queue.try_put((url, ev)) catch { _ => false })
    }
  }
}

///|
/// Immediately revoke `uid` below `revoke_below_gen` on this worker AND disconnect any active
/// QUIC/WebTransport or WebSocket session belonging to that revoked subject!
fn WorkerRuntime::enforce_local_subject_revocation(
  self : WorkerRuntime,
  uid : String,
  revoke_below_gen : Int64,
  now_us : Int64,
) -> Int32 {
  self.auth.revoke_subject_below(uid, revoke_below_gen)
  let mut kicked_conns = 0
  for cid, pc in self.conns {
    if !pc.closed &&
      list_matches_revoked_subject(pc.stream_grants, uid, revoke_below_gen) {
      if self.sess_refs.get(cid) is Some(sess) {
        sess.close(
          @wire.err_unauthorized,
          b"participant kicked from room",
          now_us,
          application=true,
        )
      }
      pc.closed = true
      kicked_conns += 1
    }
  }
  let dead_ws : Array[@relay.PeerId] = []
  for pid, wp in self.ws_peers {
    if list_matches_revoked_subject(wp.stream_grants, uid, revoke_below_gen) {
      (wp.kick_fn)(@wire.err_unauthorized)
      dead_ws.push(pid)
      kicked_conns += 1
    }
  }
  for pid in dead_ws {
    self.ws_peers.remove(pid)
  }
  if self.cfg.worker_slot != b'\x00' {
    let now_ms = (now_us / 1000L).reinterpret_as_uint64()
    match parse_room_revocation_key(uid) {
      Some((rid, part_uid)) =>
        ignore(self.rooms.remove_participant(rid, part_uid, now_ms))
      None =>
        for rid in self.rooms.room_ids() {
          ignore(self.rooms.remove_participant(rid, uid, now_ms))
        }
    }
  }
  kicked_conns
}

///|
fn WorkerRuntime::has_local_session_for_subject(
  self : WorkerRuntime,
  revocation_key : String,
) -> Bool {
  let (target_room, uid) = match parse_room_revocation_key(revocation_key) {
    Some((r, u)) => (r, u)
    None => ("", revocation_key)
  }
  let matches = fn(grant : StreamAuthGrant) {
    grant.claims.subject == uid &&
    room_matches_scope(grant.room_scope, target_room)
  }
  for _, pc in self.conns {
    if !pc.closed && pc.stream_grants.any(matches) {
      return true
    }
  }
  for _, wp in self.ws_peers {
    if wp.stream_grants.any(matches) {
      return true
    }
  }
  false
}

///|
/// Apply a concrete track mute or a `@role:<role>` participant wildcard mute locally on this worker.
fn WorkerRuntime::apply_local_track_or_role_mute(
  self : WorkerRuntime,
  tr : @wire.FullTrackName,
  muted : Bool,
) -> Unit {
  if tr.name.length() > 6 && tr.name[:6] == b"@role:"[:] {
    let role_opt = Some(@cluster.decode_utf8_strict(tr.name[6:])) catch {
      _ => None
    }
    if role_opt is Some(role) && !role.is_empty() {
      if parse_room_participant_ns(tr.track_ns) is Some((rid, uid)) {
        self.set_participant_role_muted(rid, uid, role, muted)
      }
      for cand in self.relay.list_published_tracks_in_namespace(tr.track_ns) {
        if infer_track_source_role(cand.name) is Some(cand_role) &&
          cand_role == role {
          self.relay.set_track_muted(cand, muted)
        }
      }
    }
    return
  }
  self.relay.set_track_muted(tr, muted)
  if parse_room_participant_ns(tr.track_ns) is Some((rid, uid)) {
    if infer_track_source_role(tr.name) is Some(role) {
      self.set_participant_role_muted(rid, uid, role, muted)
    }
  }
}

///|
/// Enforce subject revocation + live session disconnection across this worker, L2 siblings,
/// and the cluster-wide `ClusterDirectory` (L3 mesh & restart persistence).
/// Returns `(local_kicked_sessions, directory_publish_error)`.
async fn WorkerRuntime::kick_and_disconnect_cluster_subject(
  self : WorkerRuntime,
  dir : &@cluster.ClusterDirectory,
  revocation_key : String,
  revoke_below_gen : Int64,
  now_us : Int64,
) -> (Int32, String?) {
  let local_kicked = self.enforce_local_subject_revocation(
    revocation_key, revoke_below_gen, now_us,
  )
  let key_bytes = @cluster.string_to_utf8_bytes(revocation_key)
  let buf = Buffer(capacity=8 + key_bytes.length())
  let gu = revoke_below_gen.reinterpret_as_uint64()
  for i = 7; i >= 0; i = i - 1 {
    buf.write_byte(((gu >> (i * 8)) & 0xFFUL).to_byte())
  }
  buf.write_bytesview(key_bytes[:])
  self.broadcast_to_siblings(@cascade.loop_op_auth_revoke, buf.to_bytes()[:])
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  let mut dir_err : String? = None
  if !self.cfg.revocation_file.is_empty() {
    persist_revocation(
      self.cfg.revocation_file,
      revocation_key,
      revoke_below_gen,
    ) catch {
      _ => dir_err = Some("failed to persist local revocation, retry required")
    }
  }
  ignore(
    dir.publish_revocation(
      {
        subject: revocation_key,
        revoke_below_gen,
        revision: 0UL,
        lease_until_ms: 0UL,
      },
      ttl_ms=@cluster.default_policy_ttl_ms,
      now_ms~,
    ) catch {
      e => {
        dir_err = Some("\{e}")
        false
      }
    },
  )
  (local_kicked, dir_err)
}

///|
/// Enforce data-plane track mute across this worker, L2 siblings, and the cluster-wide `ClusterDirectory`.
/// Returns `Some(err_msg)` if persisting any track mute to the cluster directory failed.
async fn WorkerRuntime::apply_track_mute_cluster(
  self : WorkerRuntime,
  dir : &@cluster.ClusterDirectory,
  tracks : Array[@wire.FullTrackName],
  muted : Bool,
  now_ms : UInt64,
) -> String? {
  let mut dir_err : String? = None
  for tr in tracks {
    self.apply_local_track_or_role_mute(tr, muted)
    if (Some(@cascade.encode_track_name_body(tr)) catch { _ => None })
      is Some(tb) {
      let buf = Buffer(capacity=1 + tb.length())
      buf.write_byte(if muted { b'\x01' } else { b'\x00' })
      buf.write_bytesview(tb[:])
      self.broadcast_to_siblings(@cascade.loop_op_track_mute, buf.to_bytes()[:])
    }
    let pub_res : Result[Bool, Error] = Ok(
      dir.publish_track_mute(
        { track: tr, muted, revision: 0UL, lease_until_ms: 0UL, },
        ttl_ms=@cluster.default_policy_ttl_ms,
        now_ms~,
      ),
    ) catch {
      e => Err(e)
    }
    match pub_res {
      Ok(_) => ()
      Err(e) => if dir_err is None { dir_err = Some(e.to_string()) }
    }
  }
  dir_err
}

///|
/// Coroutine G: Bounded Asynchronous Webhook Dispatcher (HMAC-SHA256 domain-separated key,
/// SSRF DNS-rebinding-safe, zero response-body buffering against Gzip Bombs).
async fn WorkerRuntime::run_webhook_dispatcher(self : WorkerRuntime) -> Unit {
  let sign_key = webhook_signing_key(self.cfg)
  while !self.stop_flag && !@async.is_being_cancelled() {
    let item_opt = queue_get_timeout(self.webhook_queue, 50)
    guard item_opt is Some((url, ev)) else { continue }
    let body_str = ev.to_json().stringify()
    let body_bytes = @cluster.string_to_utf8_bytes(body_str)
    let mac_bytes = @hmac.mac(sign_key[:], body_bytes[:], () => {
      @sha2.Hasher::new(kind=@sha2.Sha256)
    })
    let sig_hex = encode_hex_bytes(mac_bytes[:])
    ignore(
      @async.with_timeout_opt(2_000, () => {
        deliver_verified_webhook_post(
          url,
          self.cfg.allow_private_webhooks,
          body_bytes,
          sig_hex,
        )
      }) catch {
        _ => None
      },
    )
  }
}

///|
fn parse_room_path_segments(clean_path : String) -> Array[String] {
  let out : Array[String] = []
  let len = clean_path.length()
  let mut start = 0
  for i = 0; i <= len; i = i + 1 {
    if i == len || clean_path.code_unit_at(i).to_int() == 47 {
      if i > start {
        out.push(clean_path[start:i].to_owned())
      }
      start = i + 1
    }
  }
  out
}

///|
/// Handle authenticated Room Governance Admin HTTP APIs under `/rooms`.
async fn handle_room_admin_request(
  rt : WorkerRuntime,
  ctx : WorkerRunCtx,
  clock : @driver.MonotonicClock,
  req : @http.Request,
  body_reader : &@io.Reader,
  conn : @http.ServerConnection,
  clean_path : String,
) -> Unit {
  let hdrs : Map[@http.CaseInsensitiveString, String] = Map([
    (@http.CaseInsensitiveString("content-type"), "application/json"),
  ])
  if !check_admin_host_origin(req, rt.cfg) {
    drain_bounded_body(body_reader)
    conn.send_response(403, "Forbidden", extra_headers=hdrs)
    conn.write(json_err("forbidden host or origin"))
    conn.end_response()
    return
  }
  let actor_fp = redacted_actor_fingerprint(req.headers)
  if !verify_admin_token(req.headers, rt.cfg.admin_token) {
    drain_bounded_body(body_reader)
    rt.audit("auth_failed", actor_fp, "", "", 401, detail=clean_path)
    conn.send_response(401, "Unauthorized", extra_headers=hdrs)
    conn.write(json_err("missing or invalid admin bearer token"))
    conn.end_response()
    return
  }
  let segs = parse_room_path_segments(clean_path)
  let now_ms = (clock.now_us() / 1000L).reinterpret_as_uint64()

  // `GET /rooms`
  if segs.length() == 1 && segs[0] == "rooms" {
    drain_bounded_body(body_reader)
    if req.meth != Get {
      conn.send_response(405, "Method Not Allowed", extra_headers=hdrs)
      conn.write(json_err("GET required"))
      conn.end_response()
      return
    }
    conn.send_response(200, "OK", extra_headers=hdrs)
    conn.write(rt.rooms.list_rooms_json())
    conn.end_response()
    return
  }

  // `GET /rooms/<id>`
  if segs.length() == 2 && segs[0] == "rooms" {
    drain_bounded_body(body_reader)
    if req.meth != Get {
      conn.send_response(405, "Method Not Allowed", extra_headers=hdrs)
      conn.write(json_err("GET required"))
      conn.end_response()
      return
    }
    match rt.rooms.room_summary_json(segs[1]) {
      Some(j) => {
        conn.send_response(200, "OK", extra_headers=hdrs)
        conn.write(j)
      }
      None => {
        conn.send_response(404, "Not Found", extra_headers=hdrs)
        conn.write(json_err("room not found"))
      }
    }
    conn.end_response()
    return
  }

  // All mutating room governance operations require POST with bounded JSON body + rate limiting.
  if req.meth != Post {
    drain_bounded_body(body_reader)
    conn.send_response(405, "Method Not Allowed", extra_headers=hdrs)
    conn.write(json_err("POST required"))
    conn.end_response()
    return
  }
  let (rate_ok, retry_after_sec) = rt.admin_limiter.allow(actor_fp, now_ms)
  if !rate_ok {
    drain_bounded_body(body_reader)
    let rl_hdrs : Map[@http.CaseInsensitiveString, String] = Map([
      (@http.CaseInsensitiveString("content-type"), "application/json"),
      (@http.CaseInsensitiveString("retry-after"), retry_after_sec.to_string()),
    ])
    rt.audit("admin_rate_limited", actor_fp, "", "", 429, detail=clean_path)
    conn.send_response(429, "Too Many Requests", extra_headers=rl_hdrs)
    conn.write(json_err("admin write rate limit exceeded"))
    conn.end_response()
    return
  }
  let raw_opt = read_bounded_body(body_reader, 16_384) catch { _ => None }
  guard raw_opt is Some(raw_bytes) else {
    conn.send_response(413, "Payload Too Large", extra_headers=hdrs)
    conn.write(json_err("body exceeds 16 KiB"))
    conn.end_response()
    return
  }
  let body_obj : Map[String, Json] = if raw_bytes.is_empty() {
    Map([])
  } else {
    let txt = @cluster.decode_utf8_strict(raw_bytes[:]) catch {
      _ => {
        conn.send_response(400, "Bad Request", extra_headers=hdrs)
        conn.write(json_err("invalid UTF-8 JSON"))
        conn.end_response()
        return
      }
    }
    match (Some(@json.parse(txt[:])) catch { _ => None }) {
      Some(Object(o)) => o
      _ => {
        conn.send_response(400, "Bad Request", extra_headers=hdrs)
        conn.write(json_err("JSON object required"))
        conn.end_response()
        return
      }
    }
  }

  // `POST /rooms/<id>/webhook`
  if segs.length() == 3 && segs[0] == "rooms" && segs[2] == "webhook" {
    let url = json_str_field(body_obj, "url")
    if !url.is_empty() {
      if !rt.cfg.webhook_key_permitted(url) {
        conn.send_response(403, "Forbidden", extra_headers=hdrs)
        conn.write(json_err("configure a dedicated webhook signing key first"))
        conn.end_response()
        return
      }
      match
        resolve_verified_webhook_target(url, rt.cfg.allow_private_webhooks) {
        Ok(_) => ()
        Err(err_msg) => {
          conn.send_response(400, "Bad Request", extra_headers=hdrs)
          conn.write(json_err(err_msg))
          conn.end_response()
          return
        }
      }
    }
    match rt.rooms.set_room_webhook(segs[1], url, now_ms) {
      Ok(_) => {
        rt.enqueue_pending_room_webhooks()
        conn.send_response(200, "OK", extra_headers=hdrs)
        conn.write(Json::object(Map([("ok", Json::boolean(true))])))
      }
      Err(msg) => {
        conn.send_response(400, "Bad Request", extra_headers=hdrs)
        conn.write(json_err(msg))
      }
    }
    conn.end_response()
    return
  }

  // `POST /rooms/<id>/participants` (join / update participant + optional tracks)
  if segs.length() == 3 && segs[0] == "rooms" && segs[2] == "participants" {
    let room_id = segs[1]
    let uid = json_str_field(body_obj, "uid")
    if check_room_participant_quota(rt.rooms, rt.cfg, room_id, uid)
      is Some(q_err) {
      rt.audit("quota_exceeded", actor_fp, room_id, uid, 429, detail=q_err)
      conn.send_response(429, "Too Many Requests", extra_headers=hdrs)
      conn.write(json_err(q_err))
      conn.end_response()
      return
    }
    let caps : @sfu.ParticipantCapabilities = {
      can_publish_sources: json_str_list_field(body_obj, "can_publish_sources"),
      hidden: json_bool_field(body_obj, "hidden"),
      recorder: json_bool_field(body_obj, "recorder"),
      is_admin: json_bool_field(body_obj, "is_admin"),
    }
    let gen = json_i64_field(body_obj, "generation").unwrap_or(1L)
    match
      rt.rooms.join_participant(
        room_id,
        uid,
        caps~,
        token_generation=gen,
        now_ms~,
      ) {
      Err(msg) => {
        conn.send_response(400, "Bad Request", extra_headers=hdrs)
        conn.write(json_err(msg))
        conn.end_response()
        return
      }
      Ok(_) => ()
    }
    if body_obj.get("tracks") is Some(Array(tr_arr)) {
      let parsed_tracks : Array[@msf.MsfTrack] = []
      for item in tr_arr {
        if item is Object(tm) {
          let mt = @msf.MsfTrack::from_fields(tm) catch {
            @msf.MsfError(e) => {
              conn.send_response(400, "Bad Request", extra_headers=hdrs)
              conn.write(json_err("invalid MSF track: \{e}"))
              conn.end_response()
              return
            }
          }
          parsed_tracks.push(mt)
        }
      }
      match
        rt.rooms.upsert_participant_tracks(room_id, uid, parsed_tracks, now_ms) {
        Ok(Some(upd)) => {
          rt.publish_room_catalog_update(upd, now_ms)
          rt.notify_local_publish(ctx, upd.catalog_track.track_ns)
          rt.wake_all_rendezvous(ctx, ctx.clock.now_us())
        }
        Ok(None) => ()
        Err(msg) => {
          conn.send_response(403, "Forbidden", extra_headers=hdrs)
          conn.write(json_err(msg))
          conn.end_response()
          return
        }
      }
    }
    rt.maybe_auto_dispatch_room_agent(
      room_id,
      uid,
      caps.hidden,
      caps.recorder,
      now_ms,
    )
    rt.enqueue_pending_room_webhooks()
    conn.send_response(200, "OK", extra_headers=hdrs)
    conn.write(
      rt.rooms.room_summary_json(room_id).unwrap_or(Json::object(Map([]))),
    )
    conn.end_response()
    return
  }

  // `POST /rooms/<id>/participants/<uid>/kick`
  if segs.length() == 5 &&
    segs[0] == "rooms" &&
    segs[2] == "participants" &&
    segs[4] == "kick" {
    let room_id = segs[1]
    let uid = segs[3]
    let rev_key = encode_room_revocation_key(room_id, uid)
    let requested = json_i64_field(body_obj, "revoke_below_gen")
    if body_obj.contains("revoke_below_gen") &&
      !(requested is Some(1L..<=9007199254740991L)) {
      conn.send_response(400, "Bad Request", extra_headers=hdrs)
      conn.write(json_err("invalid revocation generation"))
      conn.end_response()
      return
    }
    let kick_tracks = rt.rooms.resolve_participant_tracks(room_id, uid, "")
    match rt.rooms.kick_participant(room_id, uid, now_ms) {
      Ok(k) => {
        rt.on_sfu_participant_removed(room_id, uid, kick_tracks, now_ms)
        let eff_gen = rt.kick_floor(
          ctx.dir,
          rev_key,
          k.revoke_below_gen,
          now_ms,
          requested~,
        )
        let (kicked_sessions, dir_err) = rt.kick_and_disconnect_cluster_subject(
          ctx.dir,
          rev_key,
          eff_gen,
          clock.now_us(),
        )
        if k.catalog_update is Some(upd) {
          rt.publish_room_catalog_update(upd, now_ms)
        }
        rt.enqueue_pending_room_webhooks()
        match dir_err {
          None => {
            let sync_st : GovernanceSyncState = {
              local_applied: true,
              workers_notified: true,
              directory_persisted: true,
            }
            rt.audit(
              "room_kick",
              actor_fp,
              room_id,
              uid,
              200,
              sync_state=sync_st,
            )
            let resp : Json = {
              "ok": Json::boolean(true),
              "kicked": Json::boolean(true),
              "kicked_locally": Json::boolean(true),
              "room_id": Json::string(room_id),
              "uid": Json::string(uid),
              "revoke_below_gen": Json::number(eff_gen.to_double()),
              "sessions_disconnected": Json::number(kicked_sessions.to_double()),
              "cluster_synced": Json::boolean(true),
              "sync_state": sync_st.to_json(),
            }
            conn.send_response(200, "OK", extra_headers=hdrs)
            conn.write(resp)
          }
          Some(err_msg) => {
            let sync_st : GovernanceSyncState = {
              local_applied: true,
              workers_notified: true,
              directory_persisted: false,
            }
            rt.audit(
              "room_kick",
              actor_fp,
              room_id,
              uid,
              503,
              sync_state=sync_st,
              detail=err_msg,
            )
            let resp : Json = {
              "ok": Json::boolean(false),
              "kicked": Json::boolean(true),
              "kicked_locally": Json::boolean(true),
              "cluster_synced": Json::boolean(false),
              "sync_state": sync_st.to_json(),
              "room_id": Json::string(room_id),
              "uid": Json::string(uid),
              "revoke_below_gen": Json::number(eff_gen.to_double()),
              "sessions_disconnected": Json::number(kicked_sessions.to_double()),
              "error": Json::string(
                "failed to publish cluster revocation: \{err_msg}",
              ),
            }
            conn.send_response(503, "Service Unavailable", extra_headers=hdrs)
            conn.write(resp)
          }
        }
      }
      Err(msg) =>
        if rt.cfg.workers > 1 ||
          rt.cfg.cluster_kind != StandaloneDir ||
          rt.has_local_session_for_subject(rev_key) ||
          body_obj.contains("revoke_below_gen") {
          let revoke_gen = rt.kick_floor(
            ctx.dir,
            rev_key,
            2L,
            now_ms,
            requested~,
          )
          let (kicked_sessions, dir_err) = rt.kick_and_disconnect_cluster_subject(
            ctx.dir,
            rev_key,
            revoke_gen,
            clock.now_us(),
          )
          match dir_err {
            None => {
              let sync_st : GovernanceSyncState = {
                local_applied: true,
                workers_notified: true,
                directory_persisted: true,
              }
              rt.audit(
                "room_kick",
                actor_fp,
                room_id,
                uid,
                200,
                sync_state=sync_st,
              )
              let resp : Json = {
                "ok": Json::boolean(true),
                "kicked": Json::boolean(true),
                "kicked_locally": Json::boolean(true),
                "room_id": Json::string(room_id),
                "uid": Json::string(uid),
                "revoke_below_gen": Json::number(revoke_gen.to_double()),
                "sessions_disconnected": Json::number(
                  kicked_sessions.to_double(),
                ),
                "cluster_synced": Json::boolean(true),
                "sync_state": sync_st.to_json(),
              }
              conn.send_response(200, "OK", extra_headers=hdrs)
              conn.write(resp)
            }
            Some(err_msg) => {
              let sync_st : GovernanceSyncState = {
                local_applied: true,
                workers_notified: true,
                directory_persisted: false,
              }
              rt.audit(
                "room_kick",
                actor_fp,
                room_id,
                uid,
                503,
                sync_state=sync_st,
                detail=err_msg,
              )
              let resp : Json = {
                "ok": Json::boolean(false),
                "kicked": Json::boolean(true),
                "kicked_locally": Json::boolean(true),
                "cluster_synced": Json::boolean(false),
                "sync_state": sync_st.to_json(),
                "room_id": Json::string(room_id),
                "uid": Json::string(uid),
                "revoke_below_gen": Json::number(revoke_gen.to_double()),
                "sessions_disconnected": Json::number(
                  kicked_sessions.to_double(),
                ),
                "error": Json::string(
                  "failed to publish cluster revocation: \{err_msg}",
                ),
              }
              conn.send_response(503, "Service Unavailable", extra_headers=hdrs)
              conn.write(resp)
            }
          }
        } else {
          conn.send_response(404, "Not Found", extra_headers=hdrs)
          conn.write(json_err(msg))
        }
    }
    conn.end_response()
    return
  }

  // `POST /rooms/<id>/participants/<uid>/mute` (ONE-WAY mute enforced on RelayEngine data plane!)
  if segs.length() == 5 &&
    segs[0] == "rooms" &&
    segs[2] == "participants" &&
    segs[4] == "mute" {
    let room_id = segs[1]
    let uid = segs[3]
    let track_name = json_str_field(body_obj, "track")
    let muted = match body_obj.get("muted") {
      Some(False) => false
      _ => true
    }
    let resolved_tracks = rt.rooms.resolve_participant_tracks(
      room_id, uid, track_name,
    )
    match
      rt.rooms.set_track_muted(
        room_id,
        uid,
        track_name,
        muted,
        now_ms,
        allow_remote_unmute=false,
      ) {
      Ok(_) => {
        let role = if track_name.is_empty() {
          "microphone"
        } else {
          @sfu.classify_track_source_role(track_name)
        }
        if muted {
          rt.set_participant_role_muted(room_id, uid, role, true)
        }
        let cluster_tracks : Array[@wire.FullTrackName] = resolved_tracks.copy()
        if track_name.is_empty() {
          cluster_tracks.push({
            track_ns: {
              parts: [
                b"room",
                @cluster.string_to_utf8_bytes(room_id),
                @cluster.string_to_utf8_bytes(uid),
              ],
            },
            name: @cluster.string_to_utf8_bytes("@role:\{role}"),
          })
        }
        let mute_dir_err = rt.apply_track_mute_cluster(
          ctx.dir,
          cluster_tracks,
          muted,
          now_ms,
        )
        rt.enqueue_pending_room_webhooks()
        let sync_st : GovernanceSyncState = {
          local_applied: true,
          workers_notified: true,
          directory_persisted: mute_dir_err is None,
        }
        let http_st = if mute_dir_err is None { 200 } else { 503 }
        rt.audit(
          "room_mute",
          actor_fp,
          room_id,
          uid,
          http_st,
          sync_state=sync_st,
          detail=mute_dir_err.unwrap_or(track_name),
        )
        let resp_map : Map[String, Json] = Map([
          ("ok", Json::boolean(mute_dir_err is None)),
          ("muted", Json::boolean(true)),
          ("uid", Json::string(uid)),
          ("track", Json::string(track_name)),
          ("cluster_synced", Json::boolean(mute_dir_err is None)),
          ("sync_state", sync_st.to_json()),
        ])
        if mute_dir_err is Some(err_msg) {
          resp_map["error"] = Json::string(
            "failed to publish cluster mute: \{err_msg}",
          )
          conn.send_response(503, "Service Unavailable", extra_headers=hdrs)
        } else {
          conn.send_response(200, "OK", extra_headers=hdrs)
        }
        conn.write(Json::object(resp_map))
      }
      Err(msg) =>
        if !muted {
          conn.send_response(403, "Forbidden", extra_headers=hdrs)
          conn.write(json_err(msg))
        } else {
          let role = if track_name.is_empty() {
            "microphone"
          } else {
            @sfu.classify_track_source_role(track_name)
          }
          let target_name = if track_name.is_empty() {
            @cluster.string_to_utf8_bytes("@role:\{role}")
          } else {
            @cluster.string_to_utf8_bytes(track_name)
          }
          let fb_tr : @wire.FullTrackName = {
            track_ns: {
              parts: [
                b"room",
                @cluster.string_to_utf8_bytes(room_id),
                @cluster.string_to_utf8_bytes(uid),
              ],
            },
            name: target_name,
          }
          if rt.cfg.workers > 1 ||
            rt.cfg.cluster_kind != StandaloneDir ||
            (!track_name.is_empty() && rt.relay.find_track(fb_tr) is Some(_)) {
            rt.set_participant_role_muted(room_id, uid, role, true)
            let mute_dir_err = rt.apply_track_mute_cluster(
              ctx.dir,
              [fb_tr],
              true,
              now_ms,
            )
            let sync_st : GovernanceSyncState = {
              local_applied: true,
              workers_notified: true,
              directory_persisted: mute_dir_err is None,
            }
            let http_st = if mute_dir_err is None { 200 } else { 503 }
            rt.audit(
              "room_mute",
              actor_fp,
              room_id,
              uid,
              http_st,
              sync_state=sync_st,
              detail=mute_dir_err.unwrap_or(track_name),
            )
            let resp_map : Map[String, Json] = Map([
              ("ok", Json::boolean(mute_dir_err is None)),
              ("muted", Json::boolean(true)),
              ("uid", Json::string(uid)),
              ("track", Json::string(track_name)),
              ("cluster_synced", Json::boolean(mute_dir_err is None)),
              ("sync_state", sync_st.to_json()),
            ])
            if mute_dir_err is Some(err_msg) {
              resp_map["error"] = Json::string(
                "failed to publish cluster mute: \{err_msg}",
              )
              conn.send_response(503, "Service Unavailable", extra_headers=hdrs)
            } else {
              conn.send_response(200, "OK", extra_headers=hdrs)
            }
            conn.write(Json::object(resp_map))
          } else {
            conn.send_response(404, "Not Found", extra_headers=hdrs)
            conn.write(json_err(msg))
          }
        }
    }
    conn.end_response()
    return
  }

  // `POST /rooms/<id>/agents/dispatch`
  if segs.length() == 4 &&
    segs[0] == "rooms" &&
    segs[2] == "agents" &&
    segs[3] == "dispatch" {
    handle_room_agent_dispatch_http(
      rt,
      conn,
      hdrs,
      actor_fp,
      segs[1],
      body_obj,
      now_ms,
    )
    return
  }

  conn.send_response(404, "Not Found", extra_headers=hdrs)
  conn.write(json_err("unknown room admin endpoint"))
  conn.end_response()
}
