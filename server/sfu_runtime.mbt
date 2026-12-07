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
          cache_mode=KeyframeOnly,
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
/// Parse `(is_tls, host_only, port, host_header, path)` from an `http://` or `https://` Webhook URL.
fn parse_webhook_url(url : String) -> (Bool, String, Int32, String, String)? {
  let (is_tls, rest, def_port) = if url.has_prefix("https://") {
    (true, url[8:].to_owned(), 443)
  } else if url.has_prefix("http://") {
    (false, url[7:].to_owned(), 80)
  } else {
    return None
  }
  if rest.is_empty() {
    return None
  }
  let mut slash = rest.length()
  for i = 0; i < rest.length(); i = i + 1 {
    let c = rest.code_unit_at(i).to_int()
    if c <= 0x20 || c >= 0x7F {
      return None
    }
    if c == 47 && slash == rest.length() {
      slash = i
    }
  }
  let auth = rest[:slash].to_owned()
  let path = if slash < rest.length() { rest[slash:].to_owned() } else { "/" }
  if auth.is_empty() || auth.contains("@") {
    return None
  }
  if auth.has_prefix("[") {
    let mut rb = -1
    for i = 0; i < auth.length(); i = i + 1 {
      if auth.code_unit_at(i).to_int() == 93 {
        rb = i
        break
      }
    }
    if rb <= 1 {
      return None
    }
    let v6_host = auth[1:rb].to_owned()
    if rb + 1 == auth.length() {
      return Some((is_tls, v6_host, def_port, auth, path))
    }
    if auth.code_unit_at(rb + 1).to_int() != 58 {
      return None
    }
    guard parse_u32_simple(auth[rb + 2:]) is Some(p) && p >= 1 && p <= 65535 else {
      return None
    }
    Some((is_tls, v6_host, p, auth, path))
  } else {
    let mut colon = -1
    for i = 0; i < auth.length(); i = i + 1 {
      if auth.code_unit_at(i).to_int() == 58 {
        colon = i
        break
      }
    }
    if colon < 0 {
      return Some((is_tls, auth, def_port, auth, path))
    }
    if colon == 0 || colon + 1 >= auth.length() {
      return None
    }
    let host_only = auth[:colon].to_owned()
    guard parse_u32_simple(auth[colon + 1:]) is Some(p) && p >= 1 && p <= 65535 else {
      return None
    }
    Some((is_tls, host_only, p, auth, path))
  }
}

///|
/// Block Loopback, Link-Local/IMDS (`169.254.0.0/16`), RFC 1918, CGNAT, Multicast, and ULA targets.
pub fn is_forbidden_webhook_host_or_ip(raw_host : String) -> Bool {
  let mut h = raw_host.to_lower()
  if h.has_prefix("[") && h.has_suffix("]") && h.length() >= 2 {
    h = h[1:h.length() - 1].to_owned()
  }
  if h.is_empty() ||
    h == "localhost" ||
    h.has_suffix(".localhost") ||
    h.has_suffix(".local") ||
    h.has_suffix(".internal") {
    return true
  }
  if h.contains(":") {
    if h == "::1" ||
      h == "::" ||
      h == "::0" ||
      h == "0:0:0:0:0:0:0:1" ||
      h == "0:0:0:0:0:0:0:0" ||
      h.has_prefix("fe80:") ||
      h.has_prefix("fc") ||
      h.has_prefix("fd") {
      return true
    }
    if h.has_prefix("::ffff:") {
      return is_forbidden_webhook_host_or_ip(h[7:].to_owned())
    }
    return false
  }
  // Check dotted IPv4 `a.b.c.d`
  let octets : Array[Int32] = []
  let mut start = 0
  for i = 0; i <= h.length(); i = i + 1 {
    if i == h.length() || h.code_unit_at(i).to_int() == 46 {
      match parse_u32_simple(h[start:i]) {
        Some(v) if v >= 0 && v <= 255 => octets.push(v)
        _ => return false
      }
      start = i + 1
    }
  }
  if octets.length() != 4 {
    return false
  }
  let a = octets[0]
  let b = octets[1]
  a == 0 ||
  a == 10 ||
  a == 127 ||
  (a == 100 && b >= 64 && b <= 127) ||
  (a == 169 && b == 254) ||
  (a == 172 && b >= 16 && b <= 31) ||
  (a == 192 && b == 168) ||
  a >= 224
}

///|
fn extract_ip_from_socket_addr_str(addr_str : String) -> String {
  if addr_str.has_prefix("[") {
    for i = 1; i < addr_str.length(); i = i + 1 {
      if addr_str.code_unit_at(i).to_int() == 93 {
        return addr_str[1:i].to_owned()
      }
    }
    return addr_str
  }
  let mut last_colon = -1
  for i = 0; i < addr_str.length(); i = i + 1 {
    if addr_str.code_unit_at(i).to_int() == 58 {
      last_colon = i
    }
  }
  if last_colon > 0 {
    addr_str[:last_colon].to_owned()
  } else {
    addr_str
  }
}

///|
async fn resolve_verified_webhook_target(
  url : String,
  allow_private : Bool,
) -> Result[(Bool, @socket.Addr, String, String), String] {
  guard parse_webhook_url(url)
    is Some((is_tls, host_only, port, host_hdr, path)) else {
    return Err("malformed webhook URL (expected http:// or https://)")
  }
  if !allow_private && is_forbidden_webhook_host_or_ip(host_only) {
    return Err("webhook host/IP is forbidden by SSRF protection policy")
  }
  let resolved_opt = Some(@socket.Addr::resolve(host_only, port~)) catch {
    _ => None
  }
  guard resolved_opt is Some(resolved_addr) else {
    return Err("failed resolving webhook target host")
  }
  let resolved_ip = extract_ip_from_socket_addr_str(resolved_addr.to_string())
  if !allow_private && is_forbidden_webhook_host_or_ip(resolved_ip) {
    return Err("webhook resolved IP is forbidden by SSRF protection policy")
  }
  Ok((is_tls, resolved_addr, host_hdr, path))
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
      pc.last_claims is Some(c) &&
      c.subject == uid &&
      c.generation < revoke_below_gen {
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
    if wp.last_claims is Some(c) &&
      c.subject == uid &&
      c.generation < revoke_below_gen {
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
    for rid in self.rooms.room_ids() {
      ignore(self.rooms.remove_participant(rid, uid, now_ms))
    }
  }
  kicked_conns
}

///|
fn WorkerRuntime::has_local_session_for_subject(
  self : WorkerRuntime,
  uid : String,
) -> Bool {
  for _, pc in self.conns {
    if !pc.closed && pc.last_claims is Some(c) && c.subject == uid {
      return true
    }
  }
  for _, wp in self.ws_peers {
    if wp.last_claims is Some(c) && c.subject == uid {
      return true
    }
  }
  false
}

///|
/// Enforce subject revocation + live session disconnection across BOTH this worker and all L2 siblings.
async fn WorkerRuntime::kick_and_disconnect_cluster_subject(
  self : WorkerRuntime,
  uid : String,
  revoke_below_gen : Int64,
  now_us : Int64,
) -> Int32 {
  let local_kicked = self.enforce_local_subject_revocation(
    uid, revoke_below_gen, now_us,
  )
  let uid_bytes = @cluster.string_to_utf8_bytes(uid)
  let buf = Buffer(capacity=8 + uid_bytes.length())
  let gu = revoke_below_gen.reinterpret_as_uint64()
  for i = 7; i >= 0; i = i - 1 {
    buf.write_byte(((gu >> (i * 8)) & 0xFFUL).to_byte())
  }
  buf.write_bytesview(uid_bytes[:])
  self.broadcast_to_siblings(@cascade.loop_op_auth_revoke, buf.to_bytes()[:])
  local_kicked
}

///|
/// Enforce data-plane track mute across BOTH this worker's `RelayEngine` and all L2 sibling workers.
async fn WorkerRuntime::apply_track_mute_cluster(
  self : WorkerRuntime,
  tracks : Array[@wire.FullTrackName],
  muted : Bool,
) -> Unit {
  for tr in tracks {
    self.relay.set_track_muted(tr, muted)
    if (Some(@cascade.encode_track_name_body(tr)) catch { _ => None })
      is Some(tb) {
      let buf = Buffer(capacity=1 + tb.length())
      buf.write_byte(if muted { b'\x01' } else { b'\x00' })
      buf.write_bytesview(tb[:])
      self.broadcast_to_siblings(@cascade.loop_op_track_mute, buf.to_bytes()[:])
    }
  }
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
        match
          resolve_verified_webhook_target(url, self.cfg.allow_private_webhooks) {
          Err(_) => ()
          Ok((is_tls, resolved_addr, host_hdr, path)) => {
            let connect_origin = if is_tls {
              "https://\{host_hdr}"
            } else {
              "http://\{resolved_addr}"
            }
            let hdrs : Map[@http.CaseInsensitiveString, String] = Map([
              (@http.CaseInsensitiveString("host"), host_hdr),
              (@http.CaseInsensitiveString("content-type"), "application/json"),
              (@http.CaseInsensitiveString("accept-encoding"), "identity"),
              (
                @http.CaseInsensitiveString("x-lunacast-signature"),
                "sha256=\{sig_hex}",
              ),
            ])
            let cli = @http.Client(connect_origin)
            defer cli.close()
            ignore(cli.post(path, body_bytes, extra_headers=hdrs))
          }
        }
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
    let kick_tracks = rt.rooms.resolve_participant_tracks(room_id, uid, "")
    match rt.rooms.kick_participant(room_id, uid, now_ms) {
      Ok(k) => {
        rt.on_sfu_participant_removed(room_id, uid, kick_tracks, now_ms)
        let kicked_sessions = rt.kick_and_disconnect_cluster_subject(
          uid,
          k.revoke_below_gen,
          clock.now_us(),
        )
        if k.catalog_update is Some(upd) {
          rt.publish_room_catalog_update(upd, now_ms)
        }
        rt.enqueue_pending_room_webhooks()
        let resp : Json = {
          "kicked": Json::boolean(true),
          "uid": Json::string(uid),
          "revoke_below_gen": Json::number(k.revoke_below_gen.to_double()),
          "sessions_disconnected": Json::number(kicked_sessions.to_double()),
        }
        conn.send_response(200, "OK", extra_headers=hdrs)
        conn.write(resp)
      }
      Err(msg) =>
        if rt.cfg.workers > 1 ||
          rt.has_local_session_for_subject(uid) ||
          body_obj.contains("revoke_below_gen") {
          let revoke_gen = json_i64_field(body_obj, "revoke_below_gen").unwrap_or_else(() => {
              rt.auth.next_revocation_gen(uid)
            },
          )
          let kicked_sessions = rt.kick_and_disconnect_cluster_subject(
            uid,
            revoke_gen,
            clock.now_us(),
          )
          let resp : Json = {
            "kicked": Json::boolean(true),
            "uid": Json::string(uid),
            "revoke_below_gen": Json::number(revoke_gen.to_double()),
            "sessions_disconnected": Json::number(kicked_sessions.to_double()),
          }
          conn.send_response(200, "OK", extra_headers=hdrs)
          conn.write(resp)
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
        rt.apply_track_mute_cluster(resolved_tracks, muted)
        rt.enqueue_pending_room_webhooks()
        let resp : Json = {
          "muted": Json::boolean(true),
          "uid": Json::string(uid),
          "track": Json::string(track_name),
        }
        conn.send_response(200, "OK", extra_headers=hdrs)
        conn.write(resp)
      }
      Err(msg) =>
        if !muted {
          conn.send_response(403, "Forbidden", extra_headers=hdrs)
          conn.write(json_err(msg))
        } else if !track_name.is_empty() {
          let fb_tr : @wire.FullTrackName = {
            track_ns: {
              parts: [
                b"room",
                @cluster.string_to_utf8_bytes(room_id),
                @cluster.string_to_utf8_bytes(uid),
              ],
            },
            name: @cluster.string_to_utf8_bytes(track_name),
          }
          if rt.cfg.workers > 1 || rt.relay.find_track(fb_tr) is Some(_) {
            rt.apply_track_mute_cluster([fb_tr], true)
            let resp : Json = {
              "muted": Json::boolean(true),
              "uid": Json::string(uid),
              "track": Json::string(track_name),
            }
            conn.send_response(200, "OK", extra_headers=hdrs)
            conn.write(resp)
          } else {
            conn.send_response(404, "Not Found", extra_headers=hdrs)
            conn.write(json_err(msg))
          }
        } else {
          conn.send_response(404, "Not Found", extra_headers=hdrs)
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
