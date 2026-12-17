///|
/// Room-Level AI Agent Dispatch (`server/agent_dispatch.mbt`):
/// - Validates `--agent-dispatch-webhook=<url>` / `LUNACAST_AGENT_DISPATCH_WEBHOOK` using the
///   binary RFC 6890 SSRF guard in `server/webhook_ssrf.mbt`
/// - Automatically pushes a signed `agent.dispatch` Webhook (once per active room lifecycle) when
///   the first non-hidden human participant joins a room
/// - Serves authenticated `POST /rooms/<id>/agents/dispatch` for explicit on-demand agent dispatch

///|
fn LunaCastConfig::webhook_key_permitted(
  self : LunaCastConfig,
  url : String,
) -> Bool {
  if self.webhook_secret.length() >= 32 {
    return true
  }
  self.allow_private_webhooks &&
  parse_webhook_url(url) is Some((_, host, _, _, _)) &&
  is_loopback_destination(host)
}

///|
fn validate_agent_dispatch_webhook_syntax(
  url : String,
  allow_private_webhooks : Bool,
) -> Result[Unit, String] {
  if url.is_empty() {
    return Ok(())
  }
  guard parse_webhook_url(url) is Some((tls, host_only, _, _, _)) else {
    return Err(
      "agent_dispatch_webhook must be a valid http:// or https:// URL without userinfo, query, or fragment",
    )
  }
  if !tls && !(allow_private_webhooks && is_loopback_destination(host_only)) {
    return Err("agent dispatch requires HTTPS outside explicit loopback tests")
  }
  if !allow_private_webhooks && is_forbidden_webhook_host_or_ip(host_only) {
    return Err(
      "agent_dispatch_webhook host '\{host_only}' blocked by RFC 6890 SSRF policy (set --allow-private-webhooks=true only in isolated local tests)",
    )
  }
  Ok(())
}

///|
fn is_likely_agent_uid(uid : String) -> Bool {
  let low = uid.to_lower()
  low == "agent" ||
  low == "bot" ||
  low.has_prefix("agent-") ||
  low.has_prefix("agent_") ||
  low.has_prefix("ai-") ||
  low.has_prefix("ai_") ||
  low.has_prefix("bot-") ||
  low.has_prefix("bot_")
}

///|
fn build_agent_dispatch_detail(
  room_id : String,
  participant_uid : String,
  agent_profile : String,
  trigger : String,
) -> String {
  let m : Map[String, Json] = Map([
    ("room_catalog_track", Json::string("lunacast/v1/room/\{room_id}/catalog")),
    ("room_namespace_prefix", Json::string("room/\{room_id}")),
    ("trigger", Json::string(trigger)),
  ])
  if !participant_uid.is_empty() {
    m["participant_uid"] = Json::string(participant_uid)
  }
  if !agent_profile.is_empty() {
    m["agent_profile"] = Json::string(agent_profile)
  }
  Json::object(m).stringify()
}

///|
fn WorkerRuntime::enqueue_agent_dispatch_event(
  self : WorkerRuntime,
  target_url : String,
  room_id : String,
  participant_uid : String,
  agent_profile : String,
  trigger : String,
  now_ms : UInt64,
) -> Bool {
  if target_url.is_empty() {
    return false
  }
  let ev : @sfu.WebhookEvent = {
    event_type: "agent.dispatch",
    room_id,
    participant_id: participant_uid,
    detail: build_agent_dispatch_detail(
      room_id, participant_uid, agent_profile, trigger,
    ),
    timestamp_ms: now_ms,
    webhook_url: target_url,
  }
  self.webhook_queue.try_put((target_url, ev)) catch {
    _ => false
  }
}

///|
/// Auto-dispatch an AI Agent once per active room session when the first non-hidden human joins.
fn WorkerRuntime::maybe_auto_dispatch_room_agent(
  self : WorkerRuntime,
  room_id : String,
  uid : String,
  hidden : Bool,
  recorder : Bool,
  now_ms : UInt64,
) -> Unit {
  if self.cfg.worker_slot != b'\x00' ||
    self.cfg.server_mode == Relay ||
    hidden ||
    recorder ||
    is_likely_agent_uid(uid) {
    return
  }
  // Reclaim stale dispatch markers for rooms that emptied earlier.
  let stale : Array[String] = []
  for entry in self.agent_dispatched_rooms {
    let rid = entry.0
    if rid != room_id && self.rooms.participant_count(rid) <= 0 {
      stale.push(rid)
    }
  }
  for rid in stale {
    self.agent_dispatched_rooms.remove(rid)
  }
  if self.agent_dispatched_rooms.contains(room_id) {
    return
  }
  let target_url = if !self.cfg.agent_dispatch_webhook.is_empty() {
    self.cfg.agent_dispatch_webhook
  } else {
    ""
  }
  if target_url.is_empty() {
    return
  }
  if self.agent_dispatched_rooms.length() >= self.cfg.max_rooms_per_node {
    return
  }
  if self.enqueue_agent_dispatch_event(
      target_url, room_id, uid, "default", "first_participant_join", now_ms,
    ) {
    self.agent_dispatched_rooms[room_id] = now_ms
  }
}

///|
/// Clear auto-dispatch state when a room empties so future meetings in `room_id` re-dispatch cleanly.
fn WorkerRuntime::maybe_reset_room_agent_dispatch(
  self : WorkerRuntime,
  room_id : String,
) -> Unit {
  if self.rooms.participant_count(room_id) <= 0 {
    self.agent_dispatched_rooms.remove(room_id)
  }
}

///|
/// Handle authenticated `POST /rooms/<id>/agents/dispatch`.
async fn handle_room_agent_dispatch_http(
  rt : WorkerRuntime,
  conn : @http.ServerConnection,
  hdrs : Map[@http.CaseInsensitiveString, String],
  actor_fp : String,
  room_id : String,
  body_obj : Map[String, Json],
  now_ms : UInt64,
) -> Unit {
  let override_url = json_str_field(body_obj, "webhook_url")
  let agent_profile = {
    let p = json_str_field(body_obj, "agent_profile")
    if p.is_empty() {
      "default"
    } else {
      p
    }
  }
  let part_uid = json_str_field(body_obj, "participant_uid")
  if room_id.length() > 128 ||
    agent_profile.length() > 128 ||
    part_uid.length() > 128 {
    conn.send_response(400, "Bad Request", extra_headers=hdrs)
    conn.write(
      json_err("room_id/agent_profile/participant_uid exceeds 128 chars"),
    )
    conn.end_response()
    return
  }
  let target_url = if !override_url.is_empty() {
    override_url
  } else if !rt.cfg.agent_dispatch_webhook.is_empty() {
    rt.cfg.agent_dispatch_webhook
  } else {
    rt.rooms.room_webhook_url(room_id)
  }
  if target_url.is_empty() {
    conn.send_response(400, "Bad Request", extra_headers=hdrs)
    conn.write(
      json_err(
        "no agent dispatch webhook configured (pass webhook_url or set --agent-dispatch-webhook)",
      ),
    )
    conn.end_response()
    return
  }
  if !rt.cfg.webhook_key_permitted(target_url) {
    conn.send_response(403, "Forbidden", extra_headers=hdrs)
    conn.write(json_err("configure a dedicated webhook signing key first"))
    conn.end_response()
    return
  }
  match
    resolve_verified_webhook_target(target_url, rt.cfg.allow_private_webhooks) {
    Ok(_) => ()
    Err(err_msg) => {
      rt.audit(
        "agent_dispatch_blocked",
        actor_fp,
        room_id,
        part_uid,
        400,
        detail=err_msg,
      )
      conn.send_response(400, "Bad Request", extra_headers=hdrs)
      conn.write(json_err(err_msg))
      conn.end_response()
      return
    }
  }
  let queued = rt.enqueue_agent_dispatch_event(
    target_url, room_id, part_uid, agent_profile, "admin_api", now_ms,
  )
  if !queued {
    conn.send_response(503, "Service Unavailable", extra_headers=hdrs)
    conn.write(json_err("webhook dispatch queue full"))
    conn.end_response()
    return
  }
  if rt.agent_dispatched_rooms.length() < rt.cfg.max_rooms_per_node {
    rt.agent_dispatched_rooms[room_id] = now_ms
  }
  rt.audit(
    "agent_dispatch",
    actor_fp,
    room_id,
    part_uid,
    202,
    detail=agent_profile,
  )
  conn.send_response(202, "Accepted", extra_headers=hdrs)
  conn.write(
    Json::object(
      Map([
        ("ok", Json::boolean(true)),
        ("dispatched", Json::boolean(true)),
        ("room_id", Json::string(room_id)),
        ("agent_profile", Json::string(agent_profile)),
        (
          "room_catalog_track",
          Json::string("lunacast/v1/room/\{room_id}/catalog"),
        ),
      ]),
    ),
  )
  conn.end_response()
}
