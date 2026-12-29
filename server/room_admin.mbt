// HTTP routes under /rooms. Keep validation ahead of roster changes,
// catalog publication and webhook delivery.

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
    if body_obj.get("tracks") is Some(descriptions) {
      guard descriptions is Array(tr_arr) && !uid.is_empty() else {
        conn.send_response(400, "Bad Request", extra_headers=hdrs)
        conn.write(
          json_err("expected a participant uid and an array of tracks"),
        )
        conn.end_response()
        return
      }
      let parsed_tracks : Array[@msf.MsfTrack] = []
      for item in tr_arr {
        guard item is Object(tm) else {
          conn.send_response(400, "Bad Request", extra_headers=hdrs)
          conn.write(json_err("each track must be a JSON object"))
          conn.end_response()
          return
        }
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
      match
        rt.rooms.join_with_tracks(
          room_id,
          uid,
          parsed_tracks,
          caps~,
          token_generation=gen,
          now_ms~,
        ) {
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
    } else if rt.rooms.join_participant(
        room_id,
        uid,
        caps~,
        token_generation=gen,
        now_ms~,
      )
      is Err(msg) {
      conn.send_response(400, "Bad Request", extra_headers=hdrs)
      conn.write(json_err(msg))
      conn.end_response()
      return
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
