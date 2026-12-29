///|
/// Multi-Tenant Room/Track Resource Quotas, Admin HTTP Write Rate Limiter,
/// Structured `sync_state` Response Helper & Redacted JSON Audit Logging (`server/quota_audit.mbt`).
/// All symbols stay package-private so `server/pkg.generated.mbti` remains minimal.

///|
let max_admin_rate_limit_keys : Int32 = 512

///|
let max_track_rate_limit_keys : Int32 = 4_096

///|
let admin_rate_window_ms : UInt64 = 60_000UL

///|
priv struct AdminRateLimiter {
  max_rpm : Int32
  buckets : Map[String, Array[UInt64]]
}

///|
fn AdminRateLimiter::new(max_rpm : Int32) -> AdminRateLimiter {
  { max_rpm, buckets: Map([]), }
}

///|
/// Sliding 60-second window limiter for Admin HTTP write endpoints.
/// Returns `(allowed, retry_after_sec)`. When `max_rpm <= 0`, limiting is disabled.
fn AdminRateLimiter::allow(
  self : AdminRateLimiter,
  source_key : String,
  now_ms : UInt64,
) -> (Bool, Int32) {
  if self.max_rpm <= 0 {
    return (true, 0)
  }
  let stamps = match self.buckets.get(source_key) {
    Some(arr) => arr
    None => {
      if self.buckets.length() >= max_admin_rate_limit_keys {
        // Evict one arbitrary stale/oldest key to keep memory strictly bounded.
        if self.buckets.keys().next() is Some(ek) {
          self.buckets.remove(ek)
        }
      }
      let fresh : Array[UInt64] = []
      self.buckets[source_key] = fresh
      fresh
    }
  }
  if now_ms >= admin_rate_window_ms {
    let cutoff = now_ms - admin_rate_window_ms
    while !stamps.is_empty() && stamps[0] <= cutoff {
      ignore(stamps.remove(0))
    }
  }
  if stamps.length() >= self.max_rpm {
    let oldest = stamps[0]
    // Subtract elapsed time so a clock near UInt64::MAX cannot wrap a deadline.
    let elapsed = if now_ms >= oldest { now_ms - oldest } else { 0UL }
    let wait_ms = admin_rate_window_ms - elapsed
    let retry_sec = ((wait_ms + 999UL) / 1_000UL).to_int()
    return (false, if retry_sec < 1 { 1 } else { retry_sec })
  }
  stamps.push(now_ms)
  (true, 0)
}

///|
priv struct TrackRateBucket {
  mut window_sec : UInt64
  mut count : Int32
}

///|
/// Per-track 1-second fixed-window object rate limiter (`--max-publish-ops-per-track`).
/// Zero overhead when `max_ops_per_sec <= 0`.
priv struct TrackRateLimiter {
  max_ops_per_sec : Int32
  buckets : Map[Bytes, TrackRateBucket]
}

///|
fn TrackRateLimiter::new(max_ops_per_sec : Int32) -> TrackRateLimiter {
  { max_ops_per_sec, buckets: Map([]), }
}

///|
fn TrackRateLimiter::allow(
  self : TrackRateLimiter,
  track_key : Bytes,
  now_ms : UInt64,
) -> Bool {
  if self.max_ops_per_sec <= 0 {
    return true
  }
  let cur_sec = now_ms / 1_000UL
  match self.buckets.get(track_key) {
    Some(b) => {
      if b.window_sec != cur_sec {
        b.window_sec = cur_sec
        b.count = 1
        return true
      }
      if b.count >= self.max_ops_per_sec {
        return false
      }
      b.count += 1
      true
    }
    None => {
      // One new track should only displace one budget, even in the same second.
      if self.buckets.length() >= max_track_rate_limit_keys &&
        self.buckets.keys().next() is Some(oldest) {
        self.buckets.remove(oldest)
      }
      self.buckets[track_key] = { window_sec: cur_sec, count: 1, }
      true
    }
  }
}

///|
/// Enforce node-level room cap (`--max-rooms-per-node`) and room-level participant cap
/// (`--max-participants-per-room`). Returns `Some(reason)` when rejected.
fn check_room_participant_quota(
  rooms : @sfu.RoomManager,
  cfg : LunaCastConfig,
  room_id : String,
  uid : String,
) -> String? {
  let exists = rooms.has_room(room_id)
  if !exists && rooms.room_count() >= cfg.max_rooms_per_node {
    return Some(
      "node room quota exceeded (max_rooms_per_node=\{cfg.max_rooms_per_node})",
    )
  }
  if exists &&
    !rooms.has_participant(room_id, uid) &&
    rooms.participant_count(room_id) >= cfg.max_participants_per_room {
    return Some(
      "room participant quota exceeded (max_participants_per_room=\{cfg.max_participants_per_room})",
    )
  }
  None
}

///|
/// Enforce serialized MSF catalog byte ceiling (`--max-catalog-bytes`).
fn catalog_within_size_limit(cfg : LunaCastConfig, raw : BytesView) -> Bool {
  raw.length() <= cfg.max_catalog_bytes
}

///|
/// Structured cluster synchronization status included in `/kick` & `/mute` responses.
priv struct GovernanceSyncState {
  local_applied : Bool
  workers_notified : Bool
  directory_persisted : Bool
}

///|
fn GovernanceSyncState::to_json(self : GovernanceSyncState) -> Json {
  {
    "local_applied": Json::boolean(self.local_applied),
    "workers_notified": Json::boolean(self.workers_notified),
    "directory_persisted": Json::boolean(self.directory_persisted),
  }
}

///|
/// Derive a short, irreversible SHA-256 hex fingerprint (`sha256:<8hex>`) from an Admin
/// Bearer / `X-LunaCast-Token` credential so audit logs and rate limiters NEVER store or
/// emit plaintext secrets.
fn redacted_actor_fingerprint(
  headers : Map[@http.CaseInsensitiveString, String],
) -> String {
  let raw_tok : String? = match
    headers.get(@http.CaseInsensitiveString("authorization")) {
    Some(auth_val) if auth_val.has_prefix("Bearer ") =>
      Some(auth_val[7:].to_owned())
    _ => headers.get(@http.CaseInsensitiveString("x-lunacast-token"))
  }
  match raw_tok {
    Some(tok) if !tok.is_empty() => {
      let bytes = @cluster.string_to_utf8_bytes(tok)
      let digest = @sha2.hash(bytes[:], kind=Sha256)
      "sha256:\{encode_hex_bytes(digest[0:4])}"
    }
    _ => "anonymous"
  }
}

///|
/// Build a strictly JSON-escaped single-line structured audit record (never containing raw tokens).
fn format_admin_audit_json(
  action : String,
  actor_hint : String,
  room_id : String,
  target_uid : String,
  http_status : Int32,
  sync_state : GovernanceSyncState?,
  detail : String,
  ts_ms : Int64,
) -> String {
  let obj : Map[String, Json] = Map([
    ("ts_ms", Json::number(ts_ms.to_double())),
    ("event", Json::string("admin_audit")),
    ("action", Json::string(action)),
    ("actor", Json::string(actor_hint)),
    ("room_id", Json::string(room_id)),
    ("target_uid", Json::string(target_uid)),
    ("http_status", Json::number(http_status.to_double())),
    ("detail", Json::string(detail)),
  ])
  if sync_state is Some(st) {
    obj["sync_state"] = st.to_json()
  }
  Json::object(obj).stringify()
}

///|
/// Emit a structured single-line audit record (`[AUDIT] {...}` in text mode, pure JSON in json mode).
fn emit_admin_audit(
  action : String,
  actor_hint : String,
  room_id : String,
  target_uid : String,
  http_status : Int32,
  sync_state? : GovernanceSyncState,
  detail~ : String = "",
  format~ : LogFormat = Text,
) -> Unit {
  let ts_ms = @async.now()
  let line = format_admin_audit_json(
    action, actor_hint, room_id, target_uid, http_status, sync_state, detail, ts_ms,
  )
  match format {
    Json => println(line)
    Text => println("[AUDIT] \{line}")
  }
}

///|
fn WorkerRuntime::audit(
  self : WorkerRuntime,
  action : String,
  actor_hint : String,
  room_id : String,
  target_uid : String,
  http_status : Int32,
  sync_state? : GovernanceSyncState,
  detail~ : String = "",
) -> Unit {
  emit_admin_audit(
    action,
    actor_hint,
    room_id,
    target_uid,
    http_status,
    sync_state?,
    detail~,
    format=self.cfg.log_format,
  )
}

///|
/// Enforce room & participant quotas at MOQT `PUBLISH` admission when SFU auto-room-catalog is active.
fn WorkerRuntime::check_sfu_publish_quota(
  self : WorkerRuntime,
  track : @wire.FullTrackName,
) -> String? {
  if self.cfg.server_mode == Relay || !self.cfg.auto_room_catalog {
    return None
  }
  match parse_room_participant_ns(track.track_ns) {
    Some((room_id, uid)) =>
      match check_room_participant_quota(self.rooms, self.cfg, room_id, uid) {
        Some(q_err) => {
          self.audit("quota_exceeded", uid, room_id, uid, 429, detail=q_err)
          Some(q_err)
        }
        None => None
      }
    None => None
  }
}
