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
  if req.path == "/healthz" {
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

  if req.path == "/metrics" {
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

  if req.path == "/drain" {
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
