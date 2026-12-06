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
  // `moonquic` `Sender::pacing_rate()` returns bytes per microsecond (`1 B/us = 8_000_000 bps`).
  let pacing_bps = (sess.sender.pacing_rate() * 8_000_000.0).to_int64()
  let rtt_ms = sess.sender.recovery.rtt().smoothed() / 1_000L
  {
    pacing_rate_bps: pacing_bps,
    cwnd_bytes: sess.sender.window(),
    in_flight_bytes: sess.sender.recovery.in_flight(),
    rtt_ms: if rtt_ms > 0L {
      rtt_ms
    } else {
      1L
    },
    pto_count: sess.sender.recovery.pto_count(),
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
          cache_mode=Windowed,
          now_ms~,
        ),
      )
      a
    }
  }
  let snap = upd.snapshot_json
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
  ignore(self.relay.on_object_chunk(self.sfu_pub_peer, chunk, now_ms))
  self.relay.on_subgroup_finished(
    self.sfu_pub_peer,
    alias_id,
    upd.group_id,
    true,
    subgroup_id=0UL,
    now_ms~,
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
/// Coroutine G: Bounded Asynchronous Webhook Dispatcher (HMAC-SHA256 signed, never blocks media).
async fn WorkerRuntime::run_webhook_dispatcher(self : WorkerRuntime) -> Unit {
  while !self.stop_flag {
    let item_opt = @async.with_timeout_opt(50, () => self.webhook_queue.get()) catch {
      e => if @async.is_being_cancelled() { raise e } else { None }
    }
    guard item_opt is Some((url, ev)) else { continue }
    let body_str = ev.to_json().stringify()
    let body_bytes = @cluster.string_to_utf8_bytes(body_str)
    let mac_bytes = @hmac.mac(self.cfg.cluster_secret[:], body_bytes[:], () => {
      @sha2.Hasher::new(kind=@sha2.Sha256)
    })
    let sig_hex = encode_hex_bytes(mac_bytes[:])
    let hdrs : Map[@http.CaseInsensitiveString, String] = Map([
      (@http.CaseInsensitiveString("content-type"), "application/json"),
      (@http.CaseInsensitiveString("x-lunacast-signature"), "sha256=\{sig_hex}"),
    ])
    ignore(
      @async.with_timeout_opt(2_000, () => {
        @http.post(url, body_bytes, headers=hdrs)
      }) catch {
        e => if @async.is_being_cancelled() { raise e } else { None }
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
  if !verify_admin_token(req.headers, rt.cfg.admin_token) {
    drain_bounded_body(body_reader)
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

  // All mutating room governance operations require POST with bounded JSON body.
  if req.meth != Post {
    drain_bounded_body(body_reader)
    conn.send_response(405, "Method Not Allowed", extra_headers=hdrs)
    conn.write(json_err("POST required"))
    conn.end_response()
    return
  }
  let raw_opt = read_bounded_body(body_reader, 16_384) catch {
    e => if @async.is_being_cancelled() { raise e } else { None }
  }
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
    if !url.is_empty() &&
      !(url.has_prefix("http://") || url.has_prefix("https://")) {
      conn.send_response(400, "Bad Request", extra_headers=hdrs)
      conn.write(json_err("webhook url must use http:// or https://"))
      conn.end_response()
      return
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
        Ok(Some(upd)) => rt.publish_room_catalog_update(upd, now_ms)
        Ok(None) => ()
        Err(msg) => {
          conn.send_response(403, "Forbidden", extra_headers=hdrs)
          conn.write(json_err(msg))
          conn.end_response()
          return
        }
      }
    }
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
    match rt.rooms.kick_participant(room_id, uid, now_ms) {
      Ok(k) => {
        rt.auth.revoke_subject_below(uid, k.revoke_below_gen)
        if k.catalog_update is Some(upd) {
          rt.publish_room_catalog_update(upd, now_ms)
        }
        rt.enqueue_pending_room_webhooks()
        let resp : Json = {
          "kicked": Json::boolean(true),
          "uid": Json::string(uid),
          "revoke_below_gen": Json::number(k.revoke_below_gen.to_double()),
        }
        conn.send_response(200, "OK", extra_headers=hdrs)
        conn.write(resp)
      }
      Err(msg) => {
        conn.send_response(404, "Not Found", extra_headers=hdrs)
        conn.write(json_err(msg))
      }
    }
    conn.end_response()
    return
  }

  // `POST /rooms/<id>/participants/<uid>/mute` (ONE-WAY mute only; remote unmute rejected 403!)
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
        rt.enqueue_pending_room_webhooks()
        let resp : Json = {
          "muted": Json::boolean(true),
          "uid": Json::string(uid),
          "track": Json::string(track_name),
        }
        conn.send_response(200, "OK", extra_headers=hdrs)
        conn.write(resp)
      }
      Err(msg) => {
        let code = if !muted { 403 } else { 404 }
        let phrase = if !muted { "Forbidden" } else { "Not Found" }
        conn.send_response(code, phrase, extra_headers=hdrs)
        conn.write(json_err(msg))
      }
    }
    conn.end_response()
    return
  }

  conn.send_response(404, "Not Found", extra_headers=hdrs)
  conn.write(json_err("unknown room admin endpoint"))
  conn.end_response()
}
