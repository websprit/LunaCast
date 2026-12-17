///|
/// `EtcdDirectory` — etcd v3 HTTP/JSON gRPC-Gateway `ClusterDirectory` adapter
/// (`/v3/lease/*`, `/v3/kv/*`, multi-endpoint failover, strict base64 KV decoding).

///|
pub struct EtcdDirectory {
  priv endpoints : Array[String]
  priv prefix : String
  priv bearer_token : String
  priv auth_secret : Bytes
  priv store : ClusterStateStore
  priv mut active_ep_idx : Int32
  priv mut lease_id : String
  priv mut last_ttl_sec : Int64
  priv mut last_keepalive_ms : UInt64
  priv mut policy_lease_id : String
  priv mut policy_ttl_sec : Int64
  priv mut policy_keepalive_ms : UInt64
  priv mut last_etcd_revision : Int64
  priv mut consecutive_sync_errors : Int32
  priv mut force_full_resync : Bool
  priv mut full_resync_count : UInt64
}

///|
pub fn EtcdDirectory::new(
  local_node~ : UInt16,
  endpoints~ : Array[String],
  prefix~ : String = "/lunacast/v1/",
  bearer_token~ : String = "",
  auth_secret~ : Bytes = b"",
) -> EtcdDirectory raise ClusterError {
  if endpoints.is_empty() {
    raise InvalidConfig("EtcdDirectory requires at least one HTTP endpoint")
  }
  let clean_eps : Array[String] = Array(capacity=endpoints.length())
  for i = 0; i < endpoints.length(); i = i + 1 {
    let ep = endpoints[i]
    if ep.is_empty() {
      continue
    }
    let trimmed = if ep.has_suffix("/") {
      ep[0:ep.length() - 1].to_owned()
    } else {
      ep
    }
    clean_eps.push(trimmed)
  }
  if clean_eps.is_empty() {
    raise InvalidConfig("EtcdDirectory endpoints are all empty")
  }
  let norm_prefix = if prefix.has_suffix("/") { prefix } else { "\{prefix}/" }
  {
    endpoints: clean_eps,
    prefix: norm_prefix,
    bearer_token,
    auth_secret,
    store: ClusterStateStore::new(local_node~),
    active_ep_idx: 0,
    lease_id: "",
    last_ttl_sec: 0L,
    last_keepalive_ms: 0UL,
    policy_lease_id: "",
    policy_ttl_sec: 0L,
    policy_keepalive_ms: 0UL,
    last_etcd_revision: 0L,
    consecutive_sync_errors: 0,
    force_full_resync: false,
    full_resync_count: 0UL,
  }
}

///|
fn prefix_range_end_bytes(prefix_utf8 : Bytes) -> Bytes {
  let n = prefix_utf8.length()
  let buf = Buffer(capacity=n)
  let mut incremented = false
  let mut idx = n - 1
  while idx >= 0 {
    if prefix_utf8[idx] != b'\xFF' {
      for k = 0; k < idx; k = k + 1 {
        buf.write_byte(prefix_utf8[k])
      }
      buf.write_byte((prefix_utf8[idx].to_int() + 1).to_byte())
      incremented = true
      break
    }
    idx -= 1
  }
  if !incremented {
    return b"\x00"
  }
  buf.to_bytes()
}

///|
fn parse_positive_ttl_field(j : Json) -> Int64 {
  match j {
    String(s) => parse_decimal_int64(s[:]) catch { _ => 0L }
    Number(n, ..) => n.to_int64()
    _ => 0L
  }
}

///|
fn etcd_keepalive_alive(resp : Json) -> Bool {
  if resp is Object(root) {
    if root.get("error") is Some(_) {
      return false
    }
    if root.get("result") is Some(Object(res)) {
      if res.get("TTL") is Some(t) {
        return parse_positive_ttl_field(t) > 0L
      }
      return false
    }
    if root.get("TTL") is Some(t) {
      return parse_positive_ttl_field(t) > 0L
    }
  }
  false
}

///|
fn increment_key_bytes(k : Bytes) -> Bytes {
  let out = FixedArray::make(k.length() + 1, b'\x00')
  for i = 0; i < k.length(); i = i + 1 {
    out[i] = k[i]
  }
  out.unsafe_reinterpret_as_bytes()
}

///|
async fn EtcdDirectory::post_json(
  self : EtcdDirectory,
  path : String,
  payload : Json,
) -> Json {
  let n = self.endpoints.length()
  let headers : Map[@http.CaseInsensitiveString, String] = Map([
    (@http.CaseInsensitiveString("content-type"), "application/json"),
  ])
  if !self.bearer_token.is_empty() {
    headers[@http.CaseInsensitiveString("authorization")] = "Bearer \{self.bearer_token}"
  }
  for attempt = 0; attempt < n; attempt = attempt + 1 {
    let idx = (self.active_ep_idx + attempt) % n
    let url = "\{self.endpoints[idx]}\{path}"
    let res = @async.with_timeout_opt(5000, () => {
      @http.post(url, payload, headers~)
    }) catch {
      _ => None
    }
    if res is Some((resp, body_data)) && resp.code >= 200 && resp.code < 300 {
      if idx != self.active_ep_idx {
        self.active_ep_idx = idx
        self.force_full_resync = true
      }
      let parsed = Some(body_data.json()) catch { _ => None }
      match parsed {
        Some(j) => return j
        None => raise WireMalformed("etcd gateway returned invalid JSON")
      }
    }
  }
  raise IoFailure("all etcd endpoints failed for \{path}")
}

///|
async fn EtcdDirectory::ensure_lease(
  self : EtcdDirectory,
  ttl_ms : UInt64,
  now_ms~ : UInt64 = 0UL,
  force_keepalive~ : Bool = true,
) -> String {
  let ttl_sec = if ttl_ms == 0UL {
    10L
  } else {
    let s = (ttl_ms / 1000UL).reinterpret_as_int64()
    if s < 1L {
      1L
    } else {
      s
    }
  }
  if !self.lease_id.is_empty() && self.last_ttl_sec == ttl_sec {
    // Coalesce burst route publications when the lease was recently renewed.
    if !force_keepalive &&
      now_ms > 0UL &&
      self.last_keepalive_ms > 0UL &&
      now_ms >= self.last_keepalive_ms &&
      (now_ms - self.last_keepalive_ms) * 3UL < ttl_ms {
      return self.lease_id
    }
    let ka_req : Json = { "ID": Json::string(self.lease_id) }
    let ka_ok = Some(self.post_json("/v3/lease/keepalive", ka_req)) catch {
      _ => None
    }
    if ka_ok is Some(ka_json) && etcd_keepalive_alive(ka_json) {
      if now_ms > 0UL {
        self.last_keepalive_ms = now_ms
      }
      return self.lease_id
    }
    self.lease_id = ""
    self.last_keepalive_ms = 0UL
  }
  let grant_req : Json = { "TTL": Json::string(ttl_sec.to_string()) }
  let resp = self.post_json("/v3/lease/grant", grant_req)
  if resp is Object(obj) {
    match obj.get("ID") {
      Some(String(id_str)) =>
        if !id_str.is_empty() && id_str != "0" {
          self.lease_id = id_str
          self.last_ttl_sec = ttl_sec
          self.last_keepalive_ms = now_ms
          return id_str
        }
      Some(Number(id_num, repr~)) => {
        let id_str = match repr {
          Some(raw) => raw
          None => id_num.to_int64().to_string()
        }
        if !id_str.is_empty() && id_str != "0" {
          self.lease_id = id_str
          self.last_ttl_sec = ttl_sec
          self.last_keepalive_ms = now_ms
          return id_str
        }
      }
      _ => ()
    }
  }
  raise WireMalformed("etcd /v3/lease/grant missing valid ID")
}

///|
/// Grant or renew a node-independent etcd lease for governance records (`revocations/` & `mutes/`)
/// so `remove_node` or a node restart NEVER erases active participant kicks or track mutes.
async fn EtcdDirectory::ensure_policy_lease(
  self : EtcdDirectory,
  ttl_ms : UInt64,
  now_ms : UInt64,
) -> String {
  if ttl_ms == 0UL {
    return ""
  }
  let raw_s = (ttl_ms / 1000UL).reinterpret_as_int64()
  let ttl_sec = if raw_s < 1L { 1L } else { raw_s }
  if !self.policy_lease_id.is_empty() && self.policy_ttl_sec == ttl_sec {
    if now_ms > 0UL &&
      self.policy_keepalive_ms > 0UL &&
      now_ms >= self.policy_keepalive_ms &&
      (now_ms - self.policy_keepalive_ms) * 3UL < ttl_ms {
      return self.policy_lease_id
    }
    let ka_req : Json = { "ID": Json::string(self.policy_lease_id) }
    let ka_ok = Some(self.post_json("/v3/lease/keepalive", ka_req)) catch {
      _ => None
    }
    if ka_ok is Some(ka_json) && etcd_keepalive_alive(ka_json) {
      if now_ms > 0UL {
        self.policy_keepalive_ms = now_ms
      }
      return self.policy_lease_id
    }
    self.policy_lease_id = ""
    self.policy_keepalive_ms = 0UL
  }
  let grant_req : Json = { "TTL": Json::string(ttl_sec.to_string()) }
  let resp = self.post_json("/v3/lease/grant", grant_req)
  if resp is Object(obj) {
    match obj.get("ID") {
      Some(String(id_str)) =>
        if !id_str.is_empty() && id_str != "0" {
          self.policy_lease_id = id_str
          self.policy_ttl_sec = ttl_sec
          self.policy_keepalive_ms = now_ms
          return id_str
        }
      Some(Number(id_num, repr~)) => {
        let id_str = match repr {
          Some(raw) => raw
          None => id_num.to_int64().to_string()
        }
        if !id_str.is_empty() && id_str != "0" {
          self.policy_lease_id = id_str
          self.policy_ttl_sec = ttl_sec
          self.policy_keepalive_ms = now_ms
          return id_str
        }
      }
      _ => ()
    }
  }
  ""
}

///|
async fn EtcdDirectory::kv_put(
  self : EtcdDirectory,
  key_str : String,
  val_bytes : Bytes,
  lease_id : String,
) -> Unit {
  let kb64 = base64_encode(string_to_utf8_bytes(key_str)[:])
  let vb64 = base64_encode(val_bytes[:])
  let req : Json = if lease_id.is_empty() {
    { "key": Json::string(kb64), "value": Json::string(vb64) }
  } else {
    {
      "key": Json::string(kb64),
      "value": Json::string(vb64),
      "lease": Json::string(lease_id),
    }
  }
  ignore(self.post_json("/v3/kv/put", req))
}

///|
async fn EtcdDirectory::kv_delete(
  self : EtcdDirectory,
  key_str : String,
) -> Unit {
  let kb64 = base64_encode(string_to_utf8_bytes(key_str)[:])
  let req : Json = { "key": Json::string(kb64) }
  ignore(self.post_json("/v3/kv/deleterange", req))
}

///|
pub impl ClusterDirectory for EtcdDirectory with fn register_or_renew_node(
  self,
  rec,
  ttl_ms~,
  now_ms~,
) {
  let rev = if rec.revision == 0UL {
    self.store.alloc_revision(now_ms~)
  } else {
    rec.revision
  }
  let stamped : NodeRecord = { ..rec, revision: rev, lease_until_ms: 0UL, }
  let lease = if ttl_ms > 0UL {
    self.ensure_lease(ttl_ms, now_ms~, force_keepalive=true)
  } else {
    ""
  }
  let key = "\{self.prefix}nodes/\{rec.node_id}"
  let encoded = encode_node_record(stamped)
  self.kv_put(key, seal_directory_value(self.auth_secret[:], encoded[:]), lease)
  let local_exp = if ttl_ms == 0UL { 0UL } else { now_ms + ttl_ms }
  ignore(self.store.upsert_node({ ..stamped, lease_until_ms: local_exp, }))
}

///|
pub impl ClusterDirectory for EtcdDirectory with fn mark_node_draining(
  self,
  node_id,
  now_ms~,
) {
  guard self.store.get_node(node_id, now_ms) is Some(cur) else { return None }
  let updated : NodeRecord = {
    ..cur,
    status: Draining,
    revision: self.store.alloc_revision(now_ms~),
    lease_until_ms: 0UL,
  }
  let key = "\{self.prefix}nodes/\{node_id}"
  let encoded = encode_node_record(updated)
  self.kv_put(
    key,
    seal_directory_value(self.auth_secret[:], encoded[:]),
    self.lease_id,
  )
  ignore(
    self.store.upsert_node({ ..updated, lease_until_ms: cur.lease_until_ms, }),
  )
  Some(updated)
}

///|
pub impl ClusterDirectory for EtcdDirectory with fn remove_node(self, node_id) {
  self.kv_delete("\{self.prefix}nodes/\{node_id}")
  let owned_routes : Array[String] = []
  for rt in self.store.routes {
    if rt.origin_node == node_id {
      owned_routes.push(
        "\{self.prefix}routes/\{route_kv_suffix(rt.namespace_prefix, node_id)}",
      )
    }
  }
  for rk in owned_routes {
    self.kv_delete(rk) catch {
      _ => ()
    }
  }
  if node_id == self.store.local_node && !self.lease_id.is_empty() {
    let lid = self.lease_id
    self.lease_id = ""
    let rev_req : Json = { "ID": Json::string(lid) }
    ignore(
      self.post_json("/v3/lease/revoke", rev_req) catch {
        _ => Json::null()
      },
    )
  }
  ignore(self.store.delete_node(node_id))
}

///|
pub impl ClusterDirectory for EtcdDirectory with fn publish_route(
  self,
  rt,
  ttl_ms~,
  now_ms~,
) {
  if @wire.is_reserved_dot_namespace(rt.namespace_prefix) {
    return false
  }
  let rev = if rt.revision == 0UL {
    self.store.alloc_revision(now_ms~)
  } else {
    rt.revision
  }
  let stamped : RouteOrigin = { ..rt, revision: rev, lease_until_ms: 0UL, }
  let lease = if ttl_ms > 0UL {
    self.ensure_lease(ttl_ms, now_ms~, force_keepalive=false)
  } else {
    ""
  }
  let suffix = route_kv_suffix(rt.namespace_prefix, rt.origin_node)
  let encoded = encode_route_origin(stamped)
  self.kv_put(
    "\{self.prefix}routes/\{suffix}",
    seal_directory_value(self.auth_secret[:], encoded[:]),
    lease,
  )
  let local_exp = if ttl_ms == 0UL { 0UL } else { now_ms + ttl_ms }
  self.store.upsert_route({ ..stamped, lease_until_ms: local_exp, })
}

///|
pub impl ClusterDirectory for EtcdDirectory with fn withdraw_route(
  self,
  ns,
  origin_node,
) {
  let suffix = route_kv_suffix(ns, origin_node)
  self.kv_delete("\{self.prefix}routes/\{suffix}")
  ignore(self.store.delete_route(ns, origin_node))
}

///|
pub impl ClusterDirectory for EtcdDirectory with fn publish_revocation(
  self,
  rec,
  ttl_ms~,
  now_ms~,
) {
  let rev = if rec.revision == 0UL {
    self.store.alloc_revision(now_ms~)
  } else {
    rec.revision
  }
  let cur_floor = self.store.lookup_revocation(rec.subject, now_ms)
  let eff_gen = if rec.revoke_below_gen > cur_floor {
    rec.revoke_below_gen
  } else {
    cur_floor
  }
  let stamped : SubjectRevocation = {
    subject: rec.subject,
    revoke_below_gen: eff_gen,
    revision: rev,
    lease_until_ms: 0UL,
  }
  let lease = self.ensure_policy_lease(ttl_ms, now_ms)
  let suffix = subject_kv_suffix(rec.subject)
  let encoded = encode_subject_revocation(stamped)
  self.kv_put(
    "\{self.prefix}revocations/\{suffix}",
    seal_directory_value(self.auth_secret[:], encoded[:]),
    lease,
  )
  let local_exp = if ttl_ms == 0UL { 0UL } else { now_ms + ttl_ms }
  self.store.upsert_revocation({ ..stamped, lease_until_ms: local_exp, })
}

///|
pub impl ClusterDirectory for EtcdDirectory with fn publish_track_mute(
  self,
  rec,
  ttl_ms~,
  now_ms~,
) {
  let rev = if rec.revision == 0UL {
    self.store.alloc_revision(now_ms~)
  } else {
    rec.revision
  }
  let stamped : TrackMuteRecord = { ..rec, revision: rev, lease_until_ms: 0UL, }
  let lease = self.ensure_policy_lease(ttl_ms, now_ms)
  let suffix = track_kv_suffix(rec.track)
  let encoded = encode_track_mute_record(stamped)
  self.kv_put(
    "\{self.prefix}mutes/\{suffix}",
    seal_directory_value(self.auth_secret[:], encoded[:]),
    lease,
  )
  let local_exp = if ttl_ms == 0UL { 0UL } else { now_ms + ttl_ms }
  self.store.upsert_track_mute({ ..stamped, lease_until_ms: local_exp, })
}

///|
pub impl ClusterDirectory for EtcdDirectory with fn policy_snapshot_complete(
  self,
) {
  !self.force_full_resync && self.consecutive_sync_errors == 0
}

///|
pub impl ClusterDirectory for EtcdDirectory with fn sync(self, now_ms~) {
  let mut cursor_key = string_to_utf8_bytes(self.prefix)
  let end_key = prefix_range_end_bytes(cursor_key)
  let page_limit = 512
  let remote_nodes : Array[NodeRecord] = []
  let remote_routes : Array[RouteOrigin] = []
  let remote_revocations : Array[SubjectRevocation] = []
  let remote_mutes : Array[TrackMuteRecord] = []
  let nodes_pfx = "\{self.prefix}nodes/"
  let routes_pfx = "\{self.prefix}routes/"
  let rev_pfx = "\{self.prefix}revocations/"
  let mute_pfx = "\{self.prefix}mutes/"
  let obs_ttl = default_lease_ttl_ms * 2UL
  let obs_exp = if obs_ttl > 0xFFFF_FFFF_FFFF_FFFFUL - now_ms {
    0xFFFF_FFFF_FFFF_FFFFUL
  } else {
    now_ms + obs_ttl
  }
  let pol_exp = if default_policy_ttl_ms > 0xFFFF_FFFF_FFFF_FFFFUL - now_ms {
    0xFFFF_FFFF_FFFF_FFFFUL
  } else {
    now_ms + default_policy_ttl_ms
  }
  let mut snap_rev = ""
  let mut complete = false
  errdefer {
    self.consecutive_sync_errors += 1
    self.force_full_resync = true
  }
  for page = 0; page < 64; page = page + 1 {
    let req : Json = if snap_rev.is_empty() {
      {
        "key": Json::string(base64_encode(cursor_key[:])),
        "range_end": Json::string(base64_encode(end_key[:])),
        "limit": Json::string(page_limit.to_string()),
      }
    } else {
      {
        "key": Json::string(base64_encode(cursor_key[:])),
        "range_end": Json::string(base64_encode(end_key[:])),
        "limit": Json::string(page_limit.to_string()),
        "revision": Json::string(snap_rev),
      }
    }
    let resp = self.post_json("/v3/kv/range", req)
    let mut last_key : Bytes? = None
    let mut has_more = false
    if resp is Object(obj) {
      if snap_rev.is_empty() &&
        obj.get("header") is Some(Object(hdr)) &&
        hdr.get("revision") is Some(String(rv)) &&
        !rv.is_empty() &&
        rv != "0" {
        snap_rev = rv
        let parsed_rev = parse_decimal_int64(rv[:]) catch { _ => 0L }
        if parsed_rev > 0L {
          if self.last_etcd_revision > 0L &&
            parsed_rev < self.last_etcd_revision {
            self.force_full_resync = true
          }
          self.last_etcd_revision = parsed_rev
        }
      }
      if obj.get("more") is Some(True) {
        has_more = true
      }
      if obj.get("kvs") is Some(Array(kvs)) {
        for i = 0; i < kvs.length(); i = i + 1 {
          if kvs[i] is Object(kv) &&
            kv.get("key") is Some(String(kb64)) &&
            kv.get("value") is Some(String(vb64)) {
            let kraw_opt = Some(base64_decode(kb64[:])) catch { _ => None }
            let vraw_opt = Some(base64_decode(vb64[:])) catch { _ => None }
            guard kraw_opt is Some(kraw) && vraw_opt is Some(vraw) else {
              continue
            }
            last_key = Some(kraw)
            let kstr_opt = Some(decode_utf8_strict(kraw[:])) catch { _ => None }
            guard kstr_opt is Some(kstr) else { continue }
            if kstr.has_prefix(nodes_pfx) {
              guard open_directory_value(self.auth_secret[:], vraw[:])
                is Some(verified) else {
                continue
              }
              if (Some(decode_node_record(verified[:])) catch { _ => None })
                is Some(nd) {
                let bounded_nd = if nd.lease_until_ms == 0UL {
                  { ..nd, lease_until_ms: obs_exp, }
                } else {
                  nd
                }
                remote_nodes.push(bounded_nd)
              }
            } else if kstr.has_prefix(routes_pfx) {
              guard open_directory_value(self.auth_secret[:], vraw[:])
                is Some(verified) else {
                continue
              }
              if (Some(decode_route_origin(verified[:])) catch { _ => None })
                is Some(rt) {
                let bounded_rt = if rt.lease_until_ms == 0UL {
                  { ..rt, lease_until_ms: obs_exp, }
                } else {
                  rt
                }
                remote_routes.push(bounded_rt)
              }
            } else if kstr.has_prefix(rev_pfx) {
              guard open_directory_value(self.auth_secret[:], vraw[:])
                is Some(verified) else {
                continue
              }
              if (Some(decode_subject_revocation(verified[:])) catch {
                  _ => None
                })
                is Some(rv) {
                let bounded_rv = if rv.lease_until_ms == 0UL {
                  { ..rv, lease_until_ms: pol_exp, }
                } else {
                  rv
                }
                remote_revocations.push(bounded_rv)
              }
            } else if kstr.has_prefix(mute_pfx) {
              guard open_directory_value(self.auth_secret[:], vraw[:])
                is Some(verified) else {
                continue
              }
              if (Some(decode_track_mute_record(verified[:])) catch {
                  _ => None
                })
                is Some(mt) {
                let bounded_mt = if mt.lease_until_ms == 0UL {
                  { ..mt, lease_until_ms: pol_exp, }
                } else {
                  mt
                }
                remote_mutes.push(bounded_mt)
              }
            }
          }
        }
      }
    } else {
      raise WireMalformed("invalid etcd range response")
    }
    if !has_more {
      complete = true
      break
    }
    match last_key {
      Some(lk) => cursor_key = increment_key_bytes(lk)
      None => break
    }
  }
  if complete {
    self.store.reconcile_snapshot(remote_nodes, remote_routes, now_ms)
    if self.force_full_resync || self.consecutive_sync_errors > 0 {
      self.full_resync_count += 1UL
      self.force_full_resync = false
      self.consecutive_sync_errors = 0
    }
  } else {
    self.force_full_resync = true
    self.store.merge_partial_snapshot(remote_nodes, remote_routes, now_ms)
  }
  self.store.merge_remote_policies(
    remote_revocations, remote_mutes, complete, now_ms,
  )
  self.store.expire_stale(now_ms)
  self.store.take_deltas()
}

///|
pub impl ClusterDirectory for EtcdDirectory with fn lookup_revocation(
  self,
  subject,
  now_ms~,
) {
  self.store.lookup_revocation(subject, now_ms)
}

///|
pub impl ClusterDirectory for EtcdDirectory with fn is_track_muted_in_dir(
  self,
  track,
  now_ms~,
) {
  self.store.is_track_muted(track, now_ms)
}

///|
pub impl ClusterDirectory for EtcdDirectory with fn healthy_nodes(self, now_ms~) {
  self.store.healthy_nodes(now_ms)
}

///|
pub impl ClusterDirectory for EtcdDirectory with fn get_node(
  self,
  node_id,
  now_ms~,
) {
  self.store.get_node(node_id, now_ms)
}

///|
pub impl ClusterDirectory for EtcdDirectory with fn lookup_route_origins(
  self,
  ns,
  exclude_node~,
  now_ms~,
) {
  self.store.lookup_route_origins(ns, exclude_node, now_ms)
}

///|
pub impl ClusterDirectory for EtcdDirectory with fn lookup_sub_namespaces(
  self,
  sub_prefix,
  exclude_node~,
  now_ms~,
) {
  self.store.lookup_sub_namespaces(sub_prefix, exclude_node, now_ms)
}

///|
pub impl ClusterDirectory for EtcdDirectory with fn pick_goaway_uri(
  self,
  draining_node~,
  session_seed~,
  now_ms~,
) {
  select_migration_target(
    self.store.nodes[:],
    draining_node,
    session_seed,
    now_ms,
  )
}

///|
pub impl ClusterDirectory for EtcdDirectory with fn full_resync_count(self) {
  self.full_resync_count
}
