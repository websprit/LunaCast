///|
/// Per-stream authorization grant binding, periodic expiry sweeping, and role-level mute tracking.
/// Enforces `/kick` and JWT `exp` on every live request, including
/// long-lived subscriptions and publications.

///|
priv enum GrantRoomScope {
  Room(String)
  BroadRoom
  NonRoom
}

///|
priv struct StreamAuthGrant {
  stream_id : UInt64
  claims : AuthClaims
  room_scope : GrantRoomScope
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
fn record_grant_in_list(
  list : Array[StreamAuthGrant],
  stream_id : UInt64,
  claims : AuthClaims,
) -> Bool {
  let g : StreamAuthGrant = {
    stream_id,
    claims,
    room_scope: classify_root_room_scope(claims.root),
  }
  // Preserve authorization order so retiring the newest request restores
  // the claims of the most recently authorized live stream.
  remove_grant_from_list(list, stream_id)
  // Authorization precedes request admission. An over-limit request must
  // never evict a live grant, even when the request is rejected later.
  if list.length() >= max_req_streams_per_conn {
    return false
  }
  list.push(g)
  true
}

///|
fn bind_request_grant(
  session : @session.MoqtSession,
  grants : Array[StreamAuthGrant],
  stream_id : UInt64,
  claims : AuthClaims,
) -> Bool {
  guard record_grant_in_list(grants, stream_id, claims) else {
    ignore(
      session.respond_error(
        stream_id,
        @wire.req_err_excessive_load,
        reason=b"request stream limit reached",
      ),
    )
    return false
  }
  true
}

///|
fn ActivePeerConn::remove_req_stream(
  self : ActivePeerConn,
  stream_id : UInt64,
) -> SubStreamKind? {
  let retired = retire_request(self.req_streams, self.stream_grants, stream_id)
  if (stream_id & 3UL) == 1UL && retired is Some(SubSubscribe(_)) {
    for (_, kind) in self.req_streams {
      if kind is SubTracks(_, _, children) && children.contains(stream_id) {
        children.remove(stream_id)
        break
      }
    }
  }
  retired
}

///|
fn ActivePeerConn::find_req_stream(
  self : ActivePeerConn,
  stream_id : UInt64,
) -> SubStreamKind? {
  for entry in self.req_streams {
    if entry.0 == stream_id {
      return Some(entry.1)
    }
  }
  None
}

///|
fn retire_request(
  req_streams : Array[(UInt64, SubStreamKind)],
  stream_grants : Array[StreamAuthGrant],
  stream_id : UInt64,
) -> SubStreamKind? {
  remove_grant_from_list(stream_grants, stream_id)
  for i = 0; i < req_streams.length(); i = i + 1 {
    if req_streams[i].0 == stream_id {
      return Some(req_streams.remove(i).1)
    }
  }
  None
}

///|
fn latest_grant_claims(list : Array[StreamAuthGrant]) -> AuthClaims? {
  if list.is_empty() {
    None
  } else {
    Some(list[list.length() - 1].claims)
  }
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
  revocation_key : String,
  revoke_below_gen : Int64,
) -> Bool {
  let (target_room, uid) = match parse_room_revocation_key(revocation_key) {
    Some((r, u)) => (r, u)
    None => ("", revocation_key)
  }
  for g in list {
    if g.claims.subject == uid &&
      g.claims.generation < revoke_below_gen &&
      room_matches_scope(g.room_scope, target_room) {
      return true
    }
  }
  false
}

///|
fn list_max_gen_for_subject(
  list : Array[StreamAuthGrant],
  revocation_key : String,
) -> Int64 {
  let (target_room, uid) = match parse_room_revocation_key(revocation_key) {
    Some((r, u)) => (r, u)
    None => ("", revocation_key)
  }
  let mut best = 0L
  for g in list {
    if g.claims.subject == uid &&
      room_matches_scope(g.room_scope, target_room) &&
      g.claims.generation > best {
      best = g.claims.generation
    }
  }
  best
}

///|
fn list_has_expired_or_revoked_grant(
  list : Array[StreamAuthGrant],
  auth : AuthVerifier,
  now_sec : Int64,
) -> Bool {
  let leeway_sec = auth.leeway_sec
  for g in list {
    if !g.claims.jti.is_empty() && auth.revoked_jti.contains(g.claims.jti) {
      return true
    }
    if auth.is_subject_revoked(
        g.claims.subject,
        g.claims.generation,
        room_id=grant_scope_room_id(g.room_scope),
      ) {
      return true
    }
    if now_sec > 0L &&
      g.claims.exp_sec is Some(exp) &&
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
      let g = list_max_gen_for_subject(pc.stream_grants, uid)
      if g > best {
        best = g
      }
    }
  }
  for _, wp in self.ws_peers {
    let g = list_max_gen_for_subject(wp.stream_grants, uid)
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
  // JWT exp is in Unix seconds. QUIC close deadlines use driver-relative us.
  let now_sec = @async.now() / 1000L
  for cid, pc in self.conns {
    if !pc.closed &&
      !pc.is_mesh &&
      list_has_expired_or_revoked_grant(pc.stream_grants, self.auth, now_sec) {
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
    if list_has_expired_or_revoked_grant(wp.stream_grants, self.auth, now_sec) {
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
