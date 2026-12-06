///|
/// Authenticated Admin & Observability HTTP Server (`/healthz`, `/metrics`, `POST /drain`):
/// - Enforces strict HTTP method checks (`GET` for read-only telemetry, `POST` only for `/drain`)
/// - Authenticates `POST /drain` with constant-time Bearer / `X-LunaCast-Token` verification
/// - Enforces a strict 4 KiB request body cap (`413 Payload Too Large`)
/// - Validates `new_session_uri` scheme (`moqt://` or `https://`), length (`<= 1024 B`), and ASCII control chars

///|
let max_admin_drain_body_bytes : Int32 = 4096

///|
let max_admin_uri_bytes : Int32 = 1024

///|
fn ct_string_eq(a : String, b : String) -> Bool {
  let ab = @cluster.string_to_utf8_bytes(a)
  let bb = @cluster.string_to_utf8_bytes(b)
  @cluster.ct_bytes_eq(ab[:], bb[:])
}

///|
/// Verify `Authorization: Bearer <token>` or `X-LunaCast-Token: <token>` in constant time.
fn verify_admin_token(
  headers : Map[@http.CaseInsensitiveString, String],
  expected_token : String,
) -> Bool {
  if expected_token.is_empty() {
    return false
  }
  if headers.get(@http.CaseInsensitiveString("authorization")) is Some(auth_val) {
    if auth_val.has_prefix("Bearer ") &&
      ct_string_eq(auth_val[7:].to_owned(), expected_token) {
      return true
    }
  }
  if headers.get(@http.CaseInsensitiveString("x-lunacast-token")) is Some(tok) {
    if ct_string_eq(tok, expected_token) {
      return true
    }
  }
  false
}

///|
/// Validate `new_session_uri` supplied to `POST /drain` (`""` allowed for automatic directory pick).
fn is_valid_drain_uri(uri : String) -> Bool {
  if uri.is_empty() {
    return true
  }
  let raw = @cluster.string_to_utf8_bytes(uri)
  if raw.length() > max_admin_uri_bytes {
    return false
  }
  if !(uri.has_prefix("moqt://") || uri.has_prefix("https://")) {
    return false
  }
  for i = 0; i < raw.length(); i = i + 1 {
    let b = raw.unsafe_get(i).to_int()
    if b <= 0x20 || b >= 0x7F {
      return false
    }
  }
  true
}

///|
/// Read at most `max_bytes` from `reader`, returning `None` if the client sends more than `max_bytes`.
async fn read_bounded_body(reader : &@io.Reader, max_bytes : Int32) -> Bytes? {
  let buf = Buffer(capacity=256)
  let scratch = FixedArray::make(1024, b'\x00')
  let mut total = 0
  while true {
    let n = reader.read(scratch, offset=0, max_len=1024)
    if n <= 0 {
      break
    }
    if total + n > max_bytes {
      return None
    }
    for i = 0; i < n; i = i + 1 {
      buf.write_byte(scratch[i])
    }
    total += n
  }
  Some(buf.to_bytes())
}

///|
fn json_err(msg : String) -> Json {
  { "error": Json::string(msg) }
}

///|
async fn drain_bounded_body(reader : &@io.Reader) -> Unit {
  ignore(
    read_bounded_body(reader, max_admin_drain_body_bytes) catch {
      e => if @async.is_being_cancelled() { raise e } else { None }
    },
  )
}

///|
/// Render worker telemetry in Prometheus Text Exposition Format (`0.0.4`).
fn render_prometheus_metrics(rt : WorkerRuntime) -> String {
  let st = rt.relay.stats()
  let nid = rt.cfg.node_id
  let slot = rt.cfg.worker_slot.to_int()
  let labels = "node_id=\"\{nid}\",worker_slot=\"\{slot}\""
  let drain_val = if rt.draining { 1 } else { 0 }
  let pulls = rt.active_cascade_pull_count()
  let sb = StringBuilder(capacity=1536)
  sb.write_string(
    "# HELP lunacast_node_draining Whether this worker is draining (1) or healthy (0).\n",
  )
  sb.write_string("# TYPE lunacast_node_draining gauge\n")
  sb.write_string("lunacast_node_draining{\{labels}} \{drain_val}\n")
  sb.write_string(
    "# HELP lunacast_active_peers Current connected MOQT peer sessions on this worker.\n",
  )
  sb.write_string("# TYPE lunacast_active_peers gauge\n")
  sb.write_string("lunacast_active_peers{\{labels}} \{st.active_peers}\n")
  sb.write_string(
    "# HELP lunacast_active_tracks Current active published/pulled tracks on this worker.\n",
  )
  sb.write_string("# TYPE lunacast_active_tracks gauge\n")
  sb.write_string("lunacast_active_tracks{\{labels}} \{st.active_tracks}\n")
  sb.write_string(
    "# HELP lunacast_cascade_active_pulls Active outbound L2 loopback + L3 mesh pulls.\n",
  )
  sb.write_string("# TYPE lunacast_cascade_active_pulls gauge\n")
  sb.write_string("lunacast_cascade_active_pulls{\{labels}} \{pulls}\n")
  sb.write_string(
    "# HELP lunacast_cache_bytes_used Current group cache memory used in bytes.\n",
  )
  sb.write_string("# TYPE lunacast_cache_bytes_used gauge\n")
  sb.write_string(
    "lunacast_cache_bytes_used{\{labels}} \{st.cache_bytes_used}\n",
  )
  sb.write_string(
    "# HELP lunacast_cache_cap_bytes Configured worker global cache budget in bytes.\n",
  )
  sb.write_string("# TYPE lunacast_cache_cap_bytes gauge\n")
  sb.write_string("lunacast_cache_cap_bytes{\{labels}} \{st.cache_cap_bytes}\n")
  sb.write_string(
    "# HELP lunacast_objects_in_total Total MOQT media objects ingested.\n",
  )
  sb.write_string("# TYPE lunacast_objects_in_total counter\n")
  sb.write_string(
    "lunacast_objects_in_total{\{labels}} \{st.total_objects_in}\n",
  )
  sb.write_string(
    "# HELP lunacast_bytes_in_total Total MOQT media payload bytes ingested.\n",
  )
  sb.write_string("# TYPE lunacast_bytes_in_total counter\n")
  sb.write_string("lunacast_bytes_in_total{\{labels}} \{st.total_bytes_in}\n")
  sb.write_string(
    "# HELP lunacast_objects_fanned_out_total Total MOQT media object deliveries fanned out.\n",
  )
  sb.write_string("# TYPE lunacast_objects_fanned_out_total counter\n")
  sb.write_string(
    "lunacast_objects_fanned_out_total{\{labels}} \{st.total_objects_fanned_out}\n",
  )
  sb.write_string(
    "# HELP lunacast_upstream_dedup_hits_total Downstream subscriptions served via deduplicated upstream pull.\n",
  )
  sb.write_string("# TYPE lunacast_upstream_dedup_hits_total counter\n")
  sb.write_string(
    "lunacast_upstream_dedup_hits_total{\{labels}} \{st.upstream_dedup_hits}\n",
  )
  sb.write_string(
    "# HELP lunacast_late_join_replays_total Cached objects replayed on late-join subscriptions.\n",
  )
  sb.write_string("# TYPE lunacast_late_join_replays_total counter\n")
  sb.write_string(
    "lunacast_late_join_replays_total{\{labels}} \{st.late_join_replays}\n",
  )
  sb.write_string(
    "# HELP lunacast_cache_evicted_groups_total Groups evicted from TrackCache by per-track or global LRU caps.\n",
  )
  sb.write_string("# TYPE lunacast_cache_evicted_groups_total counter\n")
  sb.write_string(
    "lunacast_cache_evicted_groups_total{\{labels}} \{st.cache_evicted_groups}\n",
  )
  sb.to_string()
}

///|
/// Check `Origin` & `Host` headers on sensitive endpoints (`/metrics`, `/drain`) to block
/// browser-based DNS Rebinding attacks against loopback / internal admin sockets.
fn check_admin_host_origin(req : @http.Request, cfg : LunaCastConfig) -> Bool {
  let is_loopback_host = fn(host : String) -> Bool {
    let h = host.to_lower()
    h == "localhost" ||
    h.has_prefix("localhost:") ||
    h == "127.0.0.1" ||
    h.has_prefix("127.0.0.1:") ||
    h == "[::1]" ||
    h.has_prefix("[::1]:")
  }
  if req.headers.get(@http.CaseInsensitiveString("origin")) is Some(orig) {
    let mut origin_ok = false
    if !cfg.allowed_origins.is_empty() {
      for allow in cfg.allowed_origins {
        if allow == "*" || allow == orig {
          origin_ok = true
          break
        }
      }
    } else {
      let lo = orig.to_lower()
      origin_ok = lo.has_prefix("http://localhost") ||
        lo.has_prefix("https://localhost") ||
        lo.has_prefix("http://127.0.0.1") ||
        lo.has_prefix("https://127.0.0.1") ||
        lo.has_prefix("http://[::1]") ||
        lo.has_prefix("https://[::1]")
    }
    if !origin_ok {
      return false
    }
  }
  let bound_loop = cfg.admin_http.has_prefix("127.") ||
    cfg.admin_http.has_prefix("localhost") ||
    cfg.admin_http.has_prefix("[::1]")
  if bound_loop {
    if req.headers.get(@http.CaseInsensitiveString("host")) is Some(h) {
      if !is_loopback_host(h) {
        return false
      }
    }
  }
  true
}

///|
fn strip_query_string(path : String) -> String {
  for i = 0; i < path.length(); i = i + 1 {
    if path.code_unit_at(i).to_int() == 63 {
      return path[:i].to_owned()
    }
  }
  path
}

///|
fn format_namespace_slash(ns : @wire.TrackNamespace) -> String {
  let sb = StringBuilder(capacity=64)
  for i = 0; i < ns.parts.length(); i = i + 1 {
    if i > 0 {
      sb.write_char('/')
    }
    let s = @cluster.decode_utf8_strict(ns.parts[i][:]) catch { _ => "" }
    sb.write_string(s)
  }
  sb.to_string()
}

///|
async fn handle_admin_request(
  rt : WorkerRuntime,
  dir : &@cluster.ClusterDirectory,
  clock : @driver.MonotonicClock,
  req : @http.Request,
  body_reader : &@io.Reader,
  conn : @http.ServerConnection,
  on_drain_triggered : (String) -> Unit,
) -> Unit {
  let hdrs : Map[@http.CaseInsensitiveString, String] = Map([
    (@http.CaseInsensitiveString("content-type"), "application/json"),
  ])
  let cors_hdrs : Map[@http.CaseInsensitiveString, String] = Map([
    (@http.CaseInsensitiveString("access-control-allow-origin"), "*"),
    (
      @http.CaseInsensitiveString("access-control-allow-methods"),
      "GET, HEAD, OPTIONS",
    ),
    (
      @http.CaseInsensitiveString("access-control-allow-headers"),
      "Content-Type, Authorization",
    ),
  ])
  let clean_path = strip_query_string(req.path)

  // WebSocket `QMUX-v1` MOQT fallback upgrade (`GET /ws`).
  if clean_path == "/ws" {
    handle_ws_qmux_session(rt, clock, req, conn)
    return
  }

  // Authenticated SFU Room Governance Admin API (`/rooms` & `/rooms/...`).
  if clean_path == "/rooms" || clean_path.has_prefix("/rooms/") {
    handle_room_admin_request(rt, clock, req, body_reader, conn, clean_path)
    return
  }

  // CORS preflight for developer-experience endpoints.
  if req.meth == Options &&
    (
      clean_path == "/certificate.sha256" ||
      clean_path == "/announced" ||
      clean_path.has_prefix("/announced/") ||
      clean_path.has_prefix("/fetch/")
    ) {
    drain_bounded_body(body_reader)
    conn.send_response(204, "No Content", extra_headers=cors_hdrs)
    conn.end_response()
    return
  }

  // DX endpoint 1: `GET /certificate.sha256` (self-signed WebTransport SHA-256 hex digest).
  if clean_path == "/certificate.sha256" {
    if req.meth != Get && req.meth != Head {
      drain_bounded_body(body_reader)
      conn.send_response(405, "Method Not Allowed", extra_headers=hdrs)
      conn.write(json_err("GET required"))
      conn.end_response()
      return
    }
    drain_bounded_body(body_reader)
    let cert_hdrs = cors_hdrs.copy()
    cert_hdrs[@http.CaseInsensitiveString("content-type")] = "text/plain; charset=utf-8"
    conn.send_response(200, "OK", extra_headers=cert_hdrs)
    if req.meth == Get {
      conn.write(rt.cert.sha256_hex())
    }
    conn.end_response()
    return
  }

  // DX endpoint 2: `GET /announced` or `GET /announced/<prefix>` (JSON namespace discovery).
  if clean_path == "/announced" || clean_path.has_prefix("/announced/") {
    if req.meth != Get && req.meth != Head {
      drain_bounded_body(body_reader)
      conn.send_response(405, "Method Not Allowed", extra_headers=hdrs)
      conn.write(json_err("GET required"))
      conn.end_response()
      return
    }
    drain_bounded_body(body_reader)
    let pfx_str = if clean_path.has_prefix("/announced/") {
      clean_path[11:].to_owned()
    } else {
      ""
    }
    let pfx : @wire.TrackNamespace = { parts: split_prefix_segments(pfx_str), }
    let local_list = rt.relay.list_announced_namespaces(prefix=pfx)
    let items : Array[Json] = []
    for ns in local_list {
      items.push(Json::string(format_namespace_slash(ns)))
    }
    let now_ms = (clock.now_us() / 1000L).reinterpret_as_uint64()
    for ext_ns in dir.lookup_sub_namespaces(pfx, exclude_node=0, now_ms~) {
      let s = format_namespace_slash(ext_ns)
      let j = Json::string(s)
      if !items.contains(j) {
        items.push(j)
      }
    }
    let ann_hdrs = cors_hdrs.copy()
    ann_hdrs[@http.CaseInsensitiveString("content-type")] = "application/json"
    let body : Json = { "announced": Json::array(items) }
    conn.send_response(200, "OK", extra_headers=ann_hdrs)
    if req.meth == Get {
      conn.write(body)
    }
    conn.end_response()
    return
  }

  // DX endpoint 3: `GET /fetch/<ns...>/<track>` (latest cached object / MSF catalog inspection).
  if clean_path.has_prefix("/fetch/") {
    if req.meth != Get && req.meth != Head {
      drain_bounded_body(body_reader)
      conn.send_response(405, "Method Not Allowed", extra_headers=hdrs)
      conn.write(json_err("GET required"))
      conn.end_response()
      return
    }
    drain_bounded_body(body_reader)
    let segs = split_prefix_segments(clean_path[7:].to_owned())
    if segs.length() < 2 {
      let eh = cors_hdrs.copy()
      eh[@http.CaseInsensitiveString("content-type")] = "application/json"
      conn.send_response(400, "Bad Request", extra_headers=eh)
      conn.write(json_err("expected /fetch/<namespace...>/<track>"))
      conn.end_response()
      return
    }
    let track_name = segs[segs.length() - 1]
    let ns_parts : Array[Bytes] = Array(capacity=segs.length() - 1)
    for i = 0; i < segs.length() - 1; i = i + 1 {
      ns_parts.push(segs[i])
    }
    let full_tr : @wire.FullTrackName = {
      track_ns: { parts: ns_parts, },
      name: track_name,
    }
    let now_ms = (clock.now_us() / 1000L).reinterpret_as_uint64()
    match rt.relay.latest_cached_object(full_tr, now_ms~) {
      Some((gid, oid, payload)) => {
        let fh = cors_hdrs.copy()
        fh[@http.CaseInsensitiveString("content-type")] = "application/octet-stream"
        fh[@http.CaseInsensitiveString("x-moq-group")] = "\{gid}"
        fh[@http.CaseInsensitiveString("x-moq-object")] = "\{oid}"
        conn.send_response(200, "OK", extra_headers=fh)
        if req.meth == Get {
          conn.write(payload)
        }
        conn.end_response()
      }
      None => {
        let nh = cors_hdrs.copy()
        nh[@http.CaseInsensitiveString("content-type")] = "application/json"
        conn.send_response(404, "Not Found", extra_headers=nh)
        conn.write(json_err("no cached object for track"))
        conn.end_response()
      }
    }
    return
  }

  if clean_path == "/healthz" {
    if req.meth != Get && req.meth != Head {
      drain_bounded_body(body_reader)
      conn.send_response(405, "Method Not Allowed", extra_headers=hdrs)
      conn.write(json_err("GET required"))
      conn.end_response()
      return
    }
    drain_bounded_body(body_reader)
    let st = rt.relay.stats()
    let status_str = if rt.draining { "draining" } else { "healthy" }
    let body : Json = {
      "node_id": Json::number(rt.cfg.node_id.to_double()),
      "worker_slot": Json::number(rt.cfg.worker_slot.to_double()),
      "status": Json::string(status_str),
      "active_peers": Json::number(st.active_peers.to_double()),
      "active_tracks": Json::number(st.active_tracks.to_double()),
      "objects_in": Json::number(st.total_objects_in.to_double()),
      "objects_fanned_out": Json::number(
        st.total_objects_fanned_out.to_double(),
      ),
      "cache_bytes": Json::number(st.cache_bytes_used.to_double()),
      "cert_sha256": Json::string(rt.cert.sha256_hex()),
    }
    conn.send_response(200, "OK", extra_headers=hdrs)
    conn.write(body)
    conn.end_response()
    return
  }

  if clean_path == "/metrics" {
    if !check_admin_host_origin(req, rt.cfg) {
      drain_bounded_body(body_reader)
      conn.send_response(403, "Forbidden", extra_headers=hdrs)
      conn.write(json_err("forbidden host or origin"))
      conn.end_response()
      return
    }
    if req.meth != Get && req.meth != Head {
      drain_bounded_body(body_reader)
      conn.send_response(405, "Method Not Allowed", extra_headers=hdrs)
      conn.write(json_err("GET required"))
      conn.end_response()
      return
    }
    drain_bounded_body(body_reader)
    let prom_hdrs : Map[@http.CaseInsensitiveString, String] = Map([
      (
        @http.CaseInsensitiveString("content-type"),
        "text/plain; version=0.0.4; charset=utf-8",
      ),
    ])
    conn.send_response(200, "OK", extra_headers=prom_hdrs)
    if req.meth == Get {
      conn.write(render_prometheus_metrics(rt))
    }
    conn.end_response()
    return
  }

  if clean_path == "/drain" {
    if !check_admin_host_origin(req, rt.cfg) {
      drain_bounded_body(body_reader)
      conn.send_response(403, "Forbidden", extra_headers=hdrs)
      conn.write(json_err("forbidden host or origin"))
      conn.end_response()
      return
    }
    if req.meth != Post {
      drain_bounded_body(body_reader)
      conn.send_response(405, "Method Not Allowed", extra_headers=hdrs)
      conn.write(json_err("POST required for /drain"))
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
    let body_opt = read_bounded_body(body_reader, max_admin_drain_body_bytes) catch {
      e => if @async.is_being_cancelled() { raise e } else { None }
    }
    guard body_opt is Some(raw_bytes) else {
      conn.send_response(413, "Payload Too Large", extra_headers=hdrs)
      conn.write(json_err("drain request body exceeds 4096 bytes"))
      conn.end_response()
      return
    }
    let mut target_uri = ""
    if !raw_bytes.is_empty() {
      let raw_text_opt = Some(@cluster.decode_utf8_strict(raw_bytes[:])) catch {
        _ => None
      }
      guard raw_text_opt is Some(raw_text) else {
        conn.send_response(400, "Bad Request", extra_headers=hdrs)
        conn.write(json_err("drain body must be valid UTF-8 JSON"))
        conn.end_response()
        return
      }
      match (Some(@json.parse(raw_text[:])) catch { _ => None }) {
        Some(Object(o)) =>
          if o.get("new_session_uri") is Some(v) {
            match v {
              String(u) => target_uri = u
              _ => {
                conn.send_response(400, "Bad Request", extra_headers=hdrs)
                conn.write(json_err("new_session_uri must be a string"))
                conn.end_response()
                return
              }
            }
          }
        _ => {
          conn.send_response(400, "Bad Request", extra_headers=hdrs)
          conn.write(json_err("drain body must be a JSON object"))
          conn.end_response()
          return
        }
      }
    }
    if !is_valid_drain_uri(target_uri) {
      conn.send_response(400, "Bad Request", extra_headers=hdrs)
      conn.write(
        json_err(
          "new_session_uri must use moqt:// or https:// and <= 1024 bytes",
        ),
      )
      conn.end_response()
      return
    }
    let now_us = clock.now_us()
    let now_ms = (now_us / 1000L).reinterpret_as_uint64()
    ignore(
      dir.mark_node_draining(rt.cfg.node_id, now_ms~) catch {
        e => if @async.is_being_cancelled() { raise e } else { None }
      },
    )
    if target_uri.is_empty() {
      target_uri = dir
        .pick_goaway_uri(
          draining_node=rt.cfg.node_id,
          session_seed=now_ms,
          now_ms~,
        )
        .unwrap_or("")
    }
    let notified = rt.trigger_local_goaway(target_uri, now_us)
    let ub = @cluster.string_to_utf8_bytes(target_uri)
    rt.broadcast_to_siblings(@cascade.loop_op_drain_goaway, ub[:])
    rt.notify_supervisor_drain(ub[:])
    on_drain_triggered(target_uri)
    let resp : Json = {
      "draining": Json::boolean(true),
      "new_session_uri": Json::string(target_uri),
      "sessions_notified": Json::number(notified.to_double()),
    }
    conn.send_response(200, "OK", extra_headers=hdrs)
    conn.write(resp)
    conn.end_response()
    return
  }

  drain_bounded_body(body_reader)
  conn.send_response(404, "Not Found", extra_headers=hdrs)
  conn.write(json_err("not found"))
  conn.end_response()
}
