///|
/// Server-Side SFU Runtime Integration (`server`):
/// - Bridges `moonquic` `Session.sender` congestion telemetry directly into `@sfu.TransportCongestion`
/// - Publishes synthesized `@sfu.CatalogPublishUpdate` snapshots onto virtual MOQT system tracks
///   `lunacast/v1/room/<id>/catalog` inside `RelayEngine` (live fanout + Late-Join + HTTP `/fetch`)
/// - Applies room kicks and one-way mute policies from `room_admin.mbt`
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
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  match parse_room_revocation_key(uid) {
    Some((rid, part_uid)) =>
      self.remove_revoked_participant(rid, part_uid, revoke_below_gen, now_ms)
    None =>
      for rid in self.rooms.room_ids() {
        self.remove_revoked_participant(rid, uid, revoke_below_gen, now_ms)
      }
  }
  kicked_conns
}

///|
fn WorkerRuntime::remove_revoked_participant(
  self : WorkerRuntime,
  rid : String,
  uid : String,
  floor : Int64,
  now_ms : UInt64,
) -> Unit {
  guard self.rooms.participant_generation(rid, uid) is Some(gen) && gen < floor else {
    return
  }
  let tracks = self.rooms.resolve_participant_tracks(rid, uid, "")
  // Only worker zero emits the kick webhook and publishes the room catalog.
  if self.cfg.worker_slot == b'\x00' {
    guard self.rooms.kick_participant(rid, uid, now_ms) is Ok(k) else { return }
    self.on_sfu_participant_removed(rid, uid, tracks, now_ms)
    if k.catalog_update is Some(upd) {
      self.publish_room_catalog_update(upd, now_ms)
    }
  } else {
    ignore(self.rooms.remove_participant(rid, uid, now_ms))
    self.on_sfu_participant_removed(rid, uid, tracks, now_ms)
  }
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
