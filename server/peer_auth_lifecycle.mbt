///|
/// Per-stream authorization grant binding, periodic expiry sweeping, and role-level mute tracking.
/// Prevents single-slot `last_claims` overwrite from escaping `/kick`, enforces JWT `exp` on
/// long-lived subscriptions/publications, and blocks track-name rotation bypasses of `/mute`.

///|
priv enum GrantRoomScope {
  Room(String)
  BroadRoom
  NonRoom
}

///|
priv struct StreamAuthGrant {
  stream_id : UInt64
  subject : String
  room_scope : GrantRoomScope
  jti : String
  generation : Int64
  exp_sec : Int64?
}

///|
fn classify_root_room_scope(root : String) -> GrantRoomScope {
  match extract_room_id_from_root(root) {
    Some(rid) => Room(rid)
    None => if is_broad_room_root(root) { BroadRoom } else { NonRoom }
  }
}

///|
fn grant_scope_room_id(scope : GrantRoomScope) -> String {
  match scope {
    Room(rid) => rid
    BroadRoom | NonRoom => ""
  }
}

///|
let max_stream_grants_per_conn : Int32 = 256

///|
fn record_grant_in_list(
  list : Array[StreamAuthGrant],
  stream_id : UInt64,
  claims : AuthClaims,
) -> Unit {
  let g : StreamAuthGrant = {
    stream_id,
    subject: claims.subject,
    room_scope: classify_root_room_scope(claims.root),
    jti: claims.jti,
    generation: claims.generation,
    exp_sec: claims.exp_sec,
  }
  for i = 0; i < list.length(); i = i + 1 {
    if list[i].stream_id == stream_id {
      list[i] = g
      return
    }
  }
  if list.length() >= max_stream_grants_per_conn {
    ignore(list.remove(0))
  }
  list.push(g)
}

///|
fn remove_grant_from_list(
  list : Array[StreamAuthGrant],
  stream_id : UInt64,
) -> Unit {
  for i = 0; i < list.length(); i = i + 1 {
    if list[i].stream_id == stream_id {
      ignore(list.remove(i))
      return
    }
  }
}

///|
fn room_matches_scope(
  grant_scope : GrantRoomScope,
  target_room : String,
) -> Bool {
  if target_room.is_empty() {
    return true
  }
  match grant_scope {
    Room(rid) => rid == target_room
    BroadRoom => true
    NonRoom => false
  }
}

///|
fn list_matches_revoked_subject(
  list : Array[StreamAuthGrant],
  last_claims : AuthClaims?,
  revocation_key : String,
  revoke_below_gen : Int64,
) -> Bool {
  let (target_room, uid) = match parse_room_revocation_key(revocation_key) {
    Some((r, u)) => (r, u)
    None => ("", revocation_key)
  }
  if last_claims is Some(c) &&
    c.subject == uid &&
    c.generation < revoke_below_gen &&
    room_matches_scope(classify_root_room_scope(c.root), target_room) {
    return true
  }
  for g in list {
    if g.subject == uid &&
      g.generation < revoke_below_gen &&
      room_matches_scope(g.room_scope, target_room) {
      return true
    }
  }
  false
}

///|
fn list_max_gen_for_subject(
  list : Array[StreamAuthGrant],
  last_claims : AuthClaims?,
  revocation_key : String,
) -> Int64 {
  let (target_room, uid) = match parse_room_revocation_key(revocation_key) {
    Some((r, u)) => (r, u)
    None => ("", revocation_key)
  }
  let mut best = 0L
  if last_claims is Some(c) &&
    c.subject == uid &&
    room_matches_scope(classify_root_room_scope(c.root), target_room) &&
    c.generation > best {
    best = c.generation
  }
  for g in list {
    if g.subject == uid &&
      room_matches_scope(g.room_scope, target_room) &&
      g.generation > best {
      best = g.generation
    }
  }
  best
}

///|
fn list_has_expired_or_revoked_grant(
  list : Array[StreamAuthGrant],
  last_claims : AuthClaims?,
  auth : AuthVerifier,
  now_sec : Int64,
) -> Bool {
  let leeway_sec = auth.leeway_sec
  for g in list {
    if !g.jti.is_empty() && auth.revoked_jti.contains(g.jti) {
      return true
    }
    if auth.is_subject_revoked(
        g.subject,
        g.generation,
        room_id=grant_scope_room_id(g.room_scope),
      ) {
      return true
    }
    if now_sec > 0L && g.exp_sec is Some(exp) && now_sec > exp + leeway_sec {
      return true
    }
  }
  if last_claims is Some(c) {
    if !c.jti.is_empty() && auth.revoked_jti.contains(c.jti) {
      return true
    }
    let c_room = extract_room_id_from_root(c.root).unwrap_or("")
    if auth.is_subject_revoked(c.subject, c.generation, room_id=c_room) {
      return true
    }
    if list.is_empty() &&
      now_sec > 0L &&
      c.exp_sec is Some(exp) &&
      now_sec > exp + leeway_sec {
      return true
    }
  }
  false
}

///|
fn WorkerRuntime::max_live_generation_for(
  self : WorkerRuntime,
  uid : String,
) -> Int64 {
  let mut best = 0L
  for _, pc in self.conns {
    if !pc.closed {
      let g = list_max_gen_for_subject(pc.stream_grants, pc.last_claims, uid)
      if g > best {
        best = g
      }
    }
  }
  for _, wp in self.ws_peers {
    let g = list_max_gen_for_subject(wp.stream_grants, wp.last_claims, uid)
    if g > best {
      best = g
    }
  }
  best
}

///|
/// Periodically close any active QUIC or WS session holding an expired JWT grant (`exp_sec`).
fn WorkerRuntime::sweep_expired_auth_sessions(
  self : WorkerRuntime,
  now_us : Int64,
) -> Unit {
  if !self.auth.is_enabled() {
    return
  }
  let now_sec = now_us / 1_000_000L
  for cid, pc in self.conns {
    if !pc.closed &&
      !pc.is_mesh &&
      list_has_expired_or_revoked_grant(
        pc.stream_grants,
        pc.last_claims,
        self.auth,
        now_sec,
      ) {
      if self.sess_refs.get(cid) is Some(sess) {
        sess.close(
          @wire.err_unauthorized,
          b"authorization token expired or revoked",
          now_us,
          application=true,
        )
      }
      pc.closed = true
    }
  }
  let dead_ws : Array[@relay.PeerId] = []
  for pid, wp in self.ws_peers {
    if list_has_expired_or_revoked_grant(
        wp.stream_grants,
        wp.last_claims,
        self.auth,
        now_sec,
      ) {
      (wp.kick_fn)(@wire.err_unauthorized)
      dead_ws.push(pid)
    }
  }
  for pid in dead_ws {
    self.ws_peers.remove(pid)
  }
}

///|
fn role_mute_key(room_id : String, uid : String, role : String) -> String {
  "\{room_id}\u0000\{uid}\u0000\{role}"
}

///|
fn WorkerRuntime::set_participant_role_muted(
  self : WorkerRuntime,
  room_id : String,
  uid : String,
  role : String,
  muted : Bool,
) -> Unit {
  if room_id.is_empty() || uid.is_empty() || role.is_empty() {
    return
  }
  let key = role_mute_key(room_id, uid, role)
  if muted {
    if !self.muted_participant_roles.contains(key) &&
      self.muted_participant_roles.length() >= 4096 {
      let mut drop_k = ""
      for k, _ in self.muted_participant_roles {
        drop_k = k
        break
      }
      if !drop_k.is_empty() {
        self.muted_participant_roles.remove(drop_k)
      }
    }
    self.muted_participant_roles[key] = true
  } else {
    self.muted_participant_roles.remove(key)
  }
}

///|
/// Check whether `track` falls under an active `(room_id, uid, source_role)` mute policy
/// (blocking track-name rotation or nested sub-namespace bypasses of `/mute`).
fn WorkerRuntime::is_track_role_muted(
  self : WorkerRuntime,
  track : @wire.FullTrackName,
) -> Bool {
  if self.muted_participant_roles.is_empty() {
    return false
  }
  guard parse_room_participant_ns(track.track_ns) is Some((room_id, uid)) else {
    return false
  }
  let role = match infer_track_source_role(track.name) {
    Some(r) => r
    None => return true
  }
  self.muted_participant_roles.contains(role_mute_key(room_id, uid, role))
}
