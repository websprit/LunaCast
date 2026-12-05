///|
/// Production `ClusterDirectory` network adapters:
/// 2. `EtcdDirectory` — etcd v3 HTTP/JSON gRPC-Gateway (`/v3/lease/*`, `/v3/kv/*`, multi-endpoint failover)
/// 3. `RedisDirectory` — Redis 6/7 & Valkey RESP2 over TCP (`AUTH`, `SET ... PX`, `SCAN` + `MGET`, `DEL`)
/// 4. `StaticGossipDirectory` — Zero-dependency authenticated UDP anti-entropy mesh (`HMAC-SHA256`)

// ===========================================================================
// Adapter 2: EtcdDirectory (etcd v3 HTTP/JSON gRPC-Gateway)
// ===========================================================================

///|
pub struct EtcdDirectory {
  endpoints : Array[String]
  prefix : String
  store : ClusterStateStore
  mut active_ep_idx : Int32
  mut lease_id : String
  mut last_ttl_sec : Int64
}

///|
pub fn EtcdDirectory::new(
  local_node~ : UInt16,
  endpoints~ : Array[String],
  prefix~ : String = "/lunacast/v1/",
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
    store: ClusterStateStore::new(local_node~),
    active_ep_idx: 0,
    lease_id: "",
    last_ttl_sec: 0L,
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
  for attempt = 0; attempt < n; attempt = attempt + 1 {
    let idx = (self.active_ep_idx + attempt) % n
    let url = "\{self.endpoints[idx]}\{path}"
    let res = @async.with_timeout_opt(5000, () => {
      @http.post(url, payload, headers~)
    }) catch {
      e => if @async.is_being_cancelled() { raise e } else { None }
    }
    if res is Some((resp, body_data)) && resp.code >= 200 && resp.code < 300 {
      self.active_ep_idx = idx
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
    let ka_req : Json = { "ID": Json::string(self.lease_id) }
    let ka_ok = Some(self.post_json("/v3/lease/keepalive", ka_req)) catch {
      e => if @async.is_being_cancelled() { raise e } else { None }
    }
    if ka_ok is Some(ka_json) && etcd_keepalive_alive(ka_json) {
      return self.lease_id
    }
    self.lease_id = ""
  }
  let grant_req : Json = { "TTL": Json::string(ttl_sec.to_string()) }
  let resp = self.post_json("/v3/lease/grant", grant_req)
  if resp is Object(obj) {
    match obj.get("ID") {
      Some(String(id_str)) =>
        if !id_str.is_empty() && id_str != "0" {
          self.lease_id = id_str
          self.last_ttl_sec = ttl_sec
          return id_str
        }
      Some(Number(id_num, ..)) => {
        let id_str = id_num.to_int64().to_string()
        if id_str != "0" {
          self.lease_id = id_str
          self.last_ttl_sec = ttl_sec
          return id_str
        }
      }
      _ => ()
    }
  }
  raise WireMalformed("etcd /v3/lease/grant missing valid ID")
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
  let lease = if ttl_ms > 0UL { self.ensure_lease(ttl_ms) } else { "" }
  let key = "\{self.prefix}nodes/\{rec.node_id}"
  self.kv_put(key, encode_node_record(stamped), lease)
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
  self.kv_put(key, encode_node_record(updated), self.lease_id)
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
      e => if @async.is_being_cancelled() { raise e } else { () }
    }
  }
  if node_id == self.store.local_node && !self.lease_id.is_empty() {
    let lid = self.lease_id
    self.lease_id = ""
    let rev_req : Json = { "ID": Json::string(lid) }
    ignore(
      self.post_json("/v3/lease/revoke", rev_req) catch {
        e => if @async.is_being_cancelled() { raise e } else { Json::null() }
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
  let lease = if ttl_ms > 0UL { self.ensure_lease(ttl_ms) } else { "" }
  let suffix = route_kv_suffix(rt.namespace_prefix, rt.origin_node)
  self.kv_put(
    "\{self.prefix}routes/\{suffix}",
    encode_route_origin(stamped),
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
pub impl ClusterDirectory for EtcdDirectory with fn sync(self, now_ms~) {
  let mut cursor_key = string_to_utf8_bytes(self.prefix)
  let end_key = prefix_range_end_bytes(cursor_key)
  let page_limit = 512
  let remote_nodes : Array[NodeRecord] = []
  let remote_routes : Array[RouteOrigin] = []
  let nodes_pfx = "\{self.prefix}nodes/"
  let routes_pfx = "\{self.prefix}routes/"
  let mut complete = false
  for page = 0; page < 64; page = page + 1 {
    let req : Json = {
      "key": Json::string(base64_encode(cursor_key[:])),
      "range_end": Json::string(base64_encode(end_key[:])),
      "limit": Json::string(page_limit.to_string()),
    }
    let resp = self.post_json("/v3/kv/range", req)
    let mut last_key : Bytes? = None
    let mut has_more = false
    if resp is Object(obj) {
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
              if (Some(decode_node_record(vraw[:])) catch { _ => None })
                is Some(nd) {
                remote_nodes.push(nd)
              }
            } else if kstr.has_prefix(routes_pfx) {
              if (Some(decode_route_origin(vraw[:])) catch { _ => None })
                is Some(rt) {
                remote_routes.push(rt)
              }
            }
          }
        }
      }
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
  } else {
    self.store.merge_partial_snapshot(remote_nodes, remote_routes, now_ms)
  }
  self.store.take_deltas()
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

// ===========================================================================
// Adapter 3: RedisDirectory (RESP2 over TCP, SCAN + MGET, zero `KEYS *`)
// ===========================================================================

///|
let max_resp_bulk_len : Int32 = 65_536

///|
let max_resp_array_len : Int32 = 20_000

///|
priv enum RespVal {
  OkScalar
  ErrMsg(String)
  Bulk(Bytes?)
  Arr(Array[RespVal])
}

///|
fn parse_decimal_int64(s : StringView) -> Int64 raise ClusterError {
  if s.length() == 0 {
    raise WireMalformed("empty RESP integer")
  }
  let mut neg = false
  let mut idx = 0
  let mut digits = 0
  let mut acc = 0L
  for ch in s {
    let c = ch.to_int()
    if idx == 0 && c == 45 {
      neg = true
      idx += 1
      continue
    }
    if c < 48 || c > 57 {
      raise WireMalformed("non-digit in RESP integer")
    }
    let d = (c - 48).to_int64()
    if acc > (9_223_372_036_854_775_807L - d) / 10L {
      raise WireMalformed("RESP integer overflow")
    }
    acc = acc * 10L + d
    digits += 1
    idx += 1
  }
  if digits == 0 {
    raise WireMalformed("lone minus sign in RESP integer")
  }
  if neg {
    -acc
  } else {
    acc
  }
}

///|
fn split_host_port(endpoint : String) -> (String, Int32) raise ClusterError {
  let n = endpoint.length()
  if n == 0 {
    raise InvalidConfig("empty Redis endpoint")
  }
  // Bracketed IPv6: `[::1]:6379`
  if endpoint.has_prefix("[") {
    let mut close_idx = -1
    for i = 1; i < n; i = i + 1 {
      if endpoint.code_unit_at(i) == 93 {
        close_idx = i
        break
      }
    }
    if close_idx < 0 ||
      close_idx + 2 >= n ||
      endpoint.code_unit_at(close_idx + 1) != 58 {
      raise InvalidConfig("invalid bracketed IPv6 endpoint: \{endpoint}")
    }
    let host = endpoint[1:close_idx].to_owned()
    let p64 = parse_decimal_int64(endpoint[close_idx + 2:])
    if p64 < 1L || p64 > 65535L {
      raise InvalidConfig("invalid port in endpoint: \{endpoint}")
    }
    return (host, p64.to_int())
  }
  let mut colon = -1
  for i = n - 1; i >= 0; i = i - 1 {
    if endpoint.code_unit_at(i) == 58 {
      colon = i
      break
    }
  }
  if colon <= 0 || colon + 1 >= n {
    raise InvalidConfig("invalid host:port endpoint: \{endpoint}")
  }
  let host = endpoint[0:colon].to_owned()
  let p64 = parse_decimal_int64(endpoint[colon + 1:])
  if p64 < 1L || p64 > 65535L {
    raise InvalidConfig("invalid port in endpoint: \{endpoint}")
  }
  (host, p64.to_int())
}

///|
fn encode_resp_command(args : ArrayView[Bytes]) -> Bytes {
  let buf = Buffer(capacity=128)
  buf.write_byte(b'*')
  buf.write_string_utf8(args.length().to_string()[:])
  buf.write_bytesview(b"\r\n"[:])
  for i = 0; i < args.length(); i = i + 1 {
    let a = args[i]
    buf.write_byte(b'$')
    buf.write_string_utf8(a.length().to_string()[:])
    buf.write_bytesview(b"\r\n"[:])
    buf.write_bytesview(a[:])
    buf.write_bytesview(b"\r\n"[:])
  }
  buf.to_bytes()
}

///|
async fn read_resp_line_bounded(tcp : @socket.Tcp) -> String {
  let line_opt = tcp.read_until("\r\n") catch {
    e =>
      if @async.is_being_cancelled() {
        raise e
      } else {
        raise IoFailure("socket error reading RESP line")
      }
  }
  guard line_opt is Some(line) && line.length() >= 1 else {
    raise IoFailure("unexpected EOF reading RESP line")
  }
  if line.length() > max_resp_bulk_len {
    raise CapacityExceeded("RESP header line exceeds 64 KiB cap")
  }
  line
}

///|
async fn read_resp_val(tcp : @socket.Tcp, depth : Int32) -> RespVal {
  if depth > 4 {
    raise WireMalformed("RESP nesting depth exceeded")
  }
  let line = read_resp_line_bounded(tcp)
  let tag = line[0].to_int()
  let rest = line[1:]
  match tag {
    43 => OkScalar // '+'
    45 => ErrMsg(rest.to_owned()) // '-'
    58 => {
      // ':'
      ignore(parse_decimal_int64(rest))
      OkScalar
    }
    36 => {
      // '$'
      let n64 = parse_decimal_int64(rest)
      if n64 < 0L {
        return Bulk(None)
      }
      if n64 > max_resp_bulk_len.to_int64() {
        raise CapacityExceeded("RESP bulk string exceeds 64 KiB cap")
      }
      let n = n64.to_int()
      let raw = tcp.read_exactly(n + 2) catch {
        e =>
          if @async.is_being_cancelled() {
            raise e
          } else {
            raise WireMalformed("truncated RESP bulk payload")
          }
      }
      if raw.length() != n + 2 || raw[n] != b'\r' || raw[n + 1] != b'\n' {
        raise WireMalformed("malformed RESP bulk CRLF")
      }
      Bulk(Some(raw[0:n].to_owned()))
    }
    42 => {
      // '*'
      let cnt64 = parse_decimal_int64(rest)
      if cnt64 < 0L {
        return Arr([])
      }
      if cnt64 > max_resp_array_len.to_int64() {
        raise CapacityExceeded("RESP array length exceeds safety cap")
      }
      let cnt = cnt64.to_int()
      let items : Array[RespVal] = Array(capacity=cnt)
      for i = 0; i < cnt; i = i + 1 {
        items.push(read_resp_val(tcp, depth + 1))
      }
      Arr(items)
    }
    _ => raise WireMalformed("unknown RESP type byte")
  }
}

///|
pub struct RedisDirectory {
  host : String
  port : Int32
  mut resolved_addr : @socket.Addr?
  prefix : String
  username : String
  password : String
  store : ClusterStateStore
  mut conn : @socket.Tcp?
}

///|
pub fn RedisDirectory::new(
  local_node~ : UInt16,
  endpoint~ : String,
  prefix~ : String = "lunacast:v1",
  username~ : String = "",
  password~ : String = "",
) -> RedisDirectory raise ClusterError {
  let (host, port) = split_host_port(endpoint)
  let resolved_addr = Some(@socket.Addr::parse(endpoint[:])) catch { _ => None }
  {
    host,
    port,
    resolved_addr,
    prefix,
    username,
    password,
    store: ClusterStateStore::new(local_node~),
    conn: None,
  }
}

///|
pub fn RedisDirectory::close(self : RedisDirectory) -> Unit {
  if self.conn is Some(c) {
    c.close()
    self.conn = None
  }
}

///|
async fn RedisDirectory::resolve_endpoint(
  self : RedisDirectory,
) -> @socket.Addr {
  if self.resolved_addr is Some(a) {
    return a
  }
  let a = @async.with_timeout(5000, () => {
    @socket.Addr::resolve(self.host, port=self.port)
  }) catch {
    e =>
      if @async.is_being_cancelled() {
        raise e
      } else {
        raise IoFailure(
          "failed to resolve Redis host \{self.host}:\{self.port}",
        )
      }
  }
  self.resolved_addr = Some(a)
  a
}

///|
async fn RedisDirectory::exec(
  self : RedisDirectory,
  args : ArrayView[Bytes],
) -> RespVal {
  for attempt = 0; attempt < 2; attempt = attempt + 1 {
    let tcp = match self.conn {
      Some(c) => c
      None => {
        let addr = self.resolve_endpoint()
        let c = @async.with_timeout(5000, () => @socket.Tcp::connect(addr)) catch {
          e =>
            if @async.is_being_cancelled() {
              raise e
            } else {
              raise IoFailure("failed to connect to Redis \{addr}")
            }
        }
        if !self.password.is_empty() {
          let auth_args : Array[Bytes] = if self.username.is_empty() {
            [b"AUTH", string_to_utf8_bytes(self.password)]
          } else {
            [
              b"AUTH",
              string_to_utf8_bytes(self.username),
              string_to_utf8_bytes(self.password),
            ]
          }
          let auth_wire = encode_resp_command(auth_args[:])
          let w_ok = @async.with_timeout_opt(5000, () => c.write(auth_wire)) catch {
            e => if @async.is_being_cancelled() { raise e } else { None }
          }
          if w_ok is None {
            c.close()
            raise IoFailure("failed writing AUTH to Redis")
          }
          let auth_reply = {
            errdefer c.close()
            @async.with_timeout(5000, () => read_resp_val(c, 0)) catch {
              e =>
                if @async.is_being_cancelled() {
                  raise e
                } else {
                  raise IoFailure("Redis AUTH reply timed out or failed")
                }
            }
          }
          if auth_reply is ErrMsg(msg) {
            c.close()
            raise AuthFailed("Redis AUTH rejected: \{msg}")
          }
        }
        self.conn = Some(c)
        c
      }
    }
    let wire = encode_resp_command(args)
    let w_ok = @async.with_timeout_opt(5000, () => tcp.write(wire)) catch {
      e => if @async.is_being_cancelled() { raise e } else { None }
    }
    if w_ok is Some(_) {
      let r_res : Result[RespVal, Error] = try {
        let v = @async.with_timeout(5000, () => read_resp_val(tcp, 0)) catch {
          e =>
            if @async.is_being_cancelled() {
              raise e
            } else {
              raise IoFailure("Redis read timeout or socket error")
            }
        }
        Ok(v)
      } catch {
        e => Err(e)
      }
      match r_res {
        Ok(ErrMsg(msg)) => raise IoFailure("Redis error: \{msg}")
        Ok(val) => return val
        Err(e) => {
          self.close()
          if @async.is_being_cancelled() {
            raise e
          }
          if e is CapacityExceeded(m) {
            raise CapacityExceeded(m)
          }
        }
      }
    } else {
      self.close()
    }
  }
  raise IoFailure("Redis command execution failed after reconnect")
}

///|
async fn RedisDirectory::set_key(
  self : RedisDirectory,
  key : String,
  val : Bytes,
  ttl_ms : UInt64,
) -> Unit {
  let kbytes = string_to_utf8_bytes(key)
  if ttl_ms > 0UL {
    let args : Array[Bytes] = [
      b"SET",
      kbytes,
      val,
      b"PX",
      string_to_utf8_bytes(ttl_ms.to_string()),
    ]
    ignore(self.exec(args[:]))
  } else {
    let args : Array[Bytes] = [b"SET", kbytes, val]
    ignore(self.exec(args[:]))
  }
}

///|
pub impl ClusterDirectory for RedisDirectory with fn register_or_renew_node(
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
  self.set_key(
    "\{self.prefix}:node:\{rec.node_id}",
    encode_node_record(stamped),
    ttl_ms,
  )
  let exp = if ttl_ms == 0UL { 0UL } else { now_ms + ttl_ms }
  ignore(self.store.upsert_node({ ..stamped, lease_until_ms: exp, }))
}

///|
pub impl ClusterDirectory for RedisDirectory with fn mark_node_draining(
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
  let rem_ttl = if cur.lease_until_ms > now_ms {
    cur.lease_until_ms - now_ms
  } else {
    default_lease_ttl_ms
  }
  self.set_key(
    "\{self.prefix}:node:\{node_id}",
    encode_node_record(updated),
    rem_ttl,
  )
  ignore(
    self.store.upsert_node({ ..updated, lease_until_ms: now_ms + rem_ttl, }),
  )
  Some(updated)
}

///|
pub impl ClusterDirectory for RedisDirectory with fn remove_node(self, node_id) {
  let del_keys : Array[Bytes] = [
    b"DEL",
    string_to_utf8_bytes("\{self.prefix}:node:\{node_id}"),
  ]
  for rt in self.store.routes {
    if rt.origin_node == node_id {
      del_keys.push(
        string_to_utf8_bytes(
          "\{self.prefix}:route:\{route_kv_suffix(rt.namespace_prefix, node_id)}",
        ),
      )
    }
  }
  ignore(self.exec(del_keys[:]))
  ignore(self.store.delete_node(node_id))
}

///|
pub impl ClusterDirectory for RedisDirectory with fn publish_route(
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
  let suffix = route_kv_suffix(rt.namespace_prefix, rt.origin_node)
  self.set_key(
    "\{self.prefix}:route:\{suffix}",
    encode_route_origin(stamped),
    ttl_ms,
  )
  let exp = if ttl_ms == 0UL { 0UL } else { now_ms + ttl_ms }
  self.store.upsert_route({ ..stamped, lease_until_ms: exp, })
}

///|
pub impl ClusterDirectory for RedisDirectory with fn withdraw_route(
  self,
  ns,
  origin_node,
) {
  let suffix = route_kv_suffix(ns, origin_node)
  let args : Array[Bytes] = [
    b"DEL",
    string_to_utf8_bytes("\{self.prefix}:route:\{suffix}"),
  ]
  ignore(self.exec(args[:]))
  ignore(self.store.delete_route(ns, origin_node))
}

///|
pub impl ClusterDirectory for RedisDirectory with fn sync(self, now_ms~) {
  let match_pat = string_to_utf8_bytes("\{self.prefix}:*")
  let keys : Array[Bytes] = []
  let max_keys = self.store.max_nodes + self.store.max_routes
  let mut cursor = b"0"
  let mut rounds = 0
  let mut scan_complete = false
  while rounds < 1024 && keys.length() < max_keys {
    rounds += 1
    let scan_args : Array[Bytes] = [
      b"SCAN", cursor, b"MATCH", match_pat, b"COUNT", b"256",
    ]
    let reply = self.exec(scan_args[:])
    guard reply is Arr(top) &&
      top.length() == 2 &&
      top[0] is Bulk(Some(next_cur)) &&
      top[1] is Arr(found) else {
      raise WireMalformed("malformed Redis SCAN reply")
    }
    for i = 0; i < found.length(); i = i + 1 {
      if found[i] is Bulk(Some(kb)) && keys.length() < max_keys {
        keys.push(kb)
      }
    }
    if next_cur == b"0" {
      scan_complete = true
      break
    }
    cursor = next_cur
  }

  let remote_nodes : Array[NodeRecord] = []
  let remote_routes : Array[RouteOrigin] = []
  let node_pfx = "\{self.prefix}:node:"
  let route_pfx = "\{self.prefix}:route:"

  let mut idx = 0
  while idx < keys.length() {
    let batch_end = if idx + 128 < keys.length() {
      idx + 128
    } else {
      keys.length()
    }
    let mget_args : Array[Bytes] = Array(capacity=1 + (batch_end - idx))
    mget_args.push(b"MGET")
    for k = idx; k < batch_end; k = k + 1 {
      mget_args.push(keys[k])
    }
    let vals_reply = self.exec(mget_args[:])
    if vals_reply is Arr(vals) {
      let take = if vals.length() < batch_end - idx {
        vals.length()
      } else {
        batch_end - idx
      }
      for j = 0; j < take; j = j + 1 {
        if vals[j] is Bulk(Some(vraw)) {
          let kstr_opt = Some(decode_utf8_strict(keys[idx + j][:])) catch {
            _ => None
          }
          guard kstr_opt is Some(kstr) else { continue }
          if kstr.has_prefix(node_pfx) {
            if (Some(decode_node_record(vraw[:])) catch { _ => None })
              is Some(nd) {
              remote_nodes.push(nd)
            }
          } else if kstr.has_prefix(route_pfx) {
            if (Some(decode_route_origin(vraw[:])) catch { _ => None })
              is Some(rt) {
              remote_routes.push(rt)
            }
          }
        }
      }
    }
    idx = batch_end
  }

  if scan_complete {
    self.store.reconcile_snapshot(remote_nodes, remote_routes, now_ms)
  } else {
    self.store.merge_partial_snapshot(remote_nodes, remote_routes, now_ms)
  }
  self.store.take_deltas()
}

///|
pub impl ClusterDirectory for RedisDirectory with fn healthy_nodes(
  self,
  now_ms~,
) {
  self.store.healthy_nodes(now_ms)
}

///|
pub impl ClusterDirectory for RedisDirectory with fn get_node(
  self,
  node_id,
  now_ms~,
) {
  self.store.get_node(node_id, now_ms)
}

///|
pub impl ClusterDirectory for RedisDirectory with fn lookup_route_origins(
  self,
  ns,
  exclude_node~,
  now_ms~,
) {
  self.store.lookup_route_origins(ns, exclude_node, now_ms)
}

///|
pub impl ClusterDirectory for RedisDirectory with fn pick_goaway_uri(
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

// ===========================================================================
// Adapter 4: StaticGossipDirectory (Authenticated UDP Anti-Entropy Mesh)
// ===========================================================================

///|
let gossip_magic_0 : Byte = b'\x4C' // 'L'

///|
let gossip_magic_1 : Byte = b'\x47' // 'G'

///|
let gossip_op_node_upsert : Byte = b'\x01'

///|
let gossip_op_node_remove : Byte = b'\x02'

///|
let gossip_op_route_upsert : Byte = b'\x03'

///|
let gossip_op_route_withdraw : Byte = b'\x04'

///|
let gossip_op_pull : Byte = b'\x05'

///|
let gossip_max_body_bytes : Int32 = 6000

///|
let gossip_max_relative_ttl_ms : UInt64 = 3_600_000UL

///|
let gossip_hdr_bytes : Int32 = 15

///|
pub struct StaticGossipDirectory {
  sock : @socket.UdpServer
  peers : Array[@socket.Addr]
  secret : Bytes
  store : ClusterStateStore
  rx_scratch : FixedArray[Byte]
  /// Bounded per-sender monotonic sequence tracker preventing packet replay attacks.
  priv sender_seqs : Map[UInt16, UInt64]
  mut tx_seq : UInt64
  mut auth_failures : UInt64
  mut replay_drops : UInt64
}

///|
pub async fn StaticGossipDirectory::bind(
  local_node~ : UInt16,
  bind_addr~ : String,
  seed_peers~ : Array[String],
  secret~ : Bytes,
) -> StaticGossipDirectory raise ClusterError {
  if secret.length() < 16 {
    raise InvalidConfig("StaticGossipDirectory secret must be >= 16 bytes")
  }
  let baddr = @socket.Addr::parse(bind_addr[:]) catch {
    _ => raise InvalidConfig("invalid gossip bind_addr: \{bind_addr}")
  }
  let peers : Array[@socket.Addr] = Array(capacity=seed_peers.length())
  for i = 0; i < seed_peers.length(); i = i + 1 {
    if seed_peers[i].is_empty() {
      continue
    }
    let paddr = @socket.Addr::parse(seed_peers[i][:]) catch {
      _ => raise InvalidConfig("invalid gossip seed peer: \{seed_peers[i]}")
    }
    peers.push(paddr)
  }
  let sock = @socket.UdpServer(baddr) catch {
    _ => raise IoFailure("failed binding gossip UDP socket on \{bind_addr}")
  }
  let derived_secret = derive_subkey(secret[:], b"lunacast-gossip-v1"[:])
  let epoch_ms = (@async.now() & 0xFFFF_FFFF_FFFFL).reinterpret_as_uint64()
  {
    sock,
    peers,
    secret: derived_secret,
    store: ClusterStateStore::new(local_node~),
    rx_scratch: FixedArray::make(8192, b'\x00'),
    sender_seqs: Map([]),
    tx_seq: (epoch_ms << 16) + 1UL,
    auth_failures: 0UL,
    replay_drops: 0UL,
  }
}

///|
pub fn StaticGossipDirectory::local_addr(
  self : StaticGossipDirectory,
) -> @socket.Addr {
  self.sock.addr
}

///|
fn gossip_addr_eq(a : @socket.Addr, b : @socket.Addr) -> Bool {
  if a.is_ipv6() != b.is_ipv6() {
    return false
  }
  if !a.is_ipv6() {
    a.ip() == b.ip() && a.port() == b.port()
  } else {
    a.port() == b.port() && a.to_string() == b.to_string()
  }
}

///|
pub fn StaticGossipDirectory::add_peer(
  self : StaticGossipDirectory,
  peer : @socket.Addr,
) -> Unit {
  for i = 0; i < self.peers.length(); i = i + 1 {
    if gossip_addr_eq(self.peers[i], peer) {
      return
    }
  }
  if self.peers.length() < 1024 {
    self.peers.push(peer)
  }
}

///|
pub fn StaticGossipDirectory::auth_failures(
  self : StaticGossipDirectory,
) -> UInt64 {
  self.auth_failures
}

///|
pub fn StaticGossipDirectory::replay_drops(
  self : StaticGossipDirectory,
) -> UInt64 {
  self.replay_drops
}

///|
pub fn StaticGossipDirectory::close(self : StaticGossipDirectory) -> Unit {
  self.sock.close()
}

///|
fn StaticGossipDirectory::seal_packet(
  self : StaticGossipDirectory,
  op : Byte,
  body : BytesView,
) -> Bytes? {
  let plen = body.length()
  if plen > gossip_max_body_bytes {
    return None
  }
  let seq = self.tx_seq
  self.tx_seq += 1UL
  let buf = Buffer(capacity=gossip_hdr_bytes + plen + 32)
  buf.write_byte(gossip_magic_0)
  buf.write_byte(gossip_magic_1)
  buf.write_byte(op)
  let sn = self.store.local_node.to_int()
  buf.write_byte(((sn >> 8) & 0xFF).to_byte())
  buf.write_byte((sn & 0xFF).to_byte())
  buf.write_byte(((plen >> 8) & 0xFF).to_byte())
  buf.write_byte((plen & 0xFF).to_byte())
  write_u64_be(buf, seq)
  buf.write_bytesview(body)
  let unsigned = buf.to_bytes()
  let tag = hmac_sha256(self.secret[:], unsigned[:])
  let full = Buffer(capacity=unsigned.length() + 32)
  full.write_bytesview(unsigned[:])
  full.write_bytesview(tag[:])
  Some(full.to_bytes())
}

///|
async fn StaticGossipDirectory::broadcast_packet(
  self : StaticGossipDirectory,
  pkt : Bytes,
) -> Unit {
  for i = 0; i < self.peers.length(); i = i + 1 {
    let target = self.peers[i]
    if gossip_addr_eq(target, self.sock.addr) {
      continue
    }
    self.sock.sendto(pkt, target) catch {
      e => if @async.is_being_cancelled() { raise e } else { () }
    }
  }
}

///|
pub async fn StaticGossipDirectory::request_anti_entropy(
  self : StaticGossipDirectory,
) -> Unit {
  if self.seal_packet(gossip_op_pull, b""[:]) is Some(pkt) {
    self.broadcast_packet(pkt)
  }
}

///|
fn clamp_gossip_ttl(raw_ttl : UInt64, default_ttl : UInt64) -> UInt64 {
  let eff = if raw_ttl == 0UL { default_ttl } else { raw_ttl }
  if eff > gossip_max_relative_ttl_ms {
    gossip_max_relative_ttl_ms
  } else {
    eff
  }
}

///|
async fn StaticGossipDirectory::handle_gossip_datagram(
  self : StaticGossipDirectory,
  pkt : BytesView,
  from_addr : @socket.Addr,
  now_ms : UInt64,
  default_ttl_ms : UInt64,
) -> Unit {
  if pkt.length() < gossip_hdr_bytes + 32 {
    return
  }
  if pkt.unsafe_get(0) != gossip_magic_0 || pkt.unsafe_get(1) != gossip_magic_1 {
    return
  }
  let sender_node = ((pkt.unsafe_get(3).to_uint() << 8) |
  pkt.unsafe_get(4).to_uint()).to_uint16()
  let body_len = (pkt.unsafe_get(5).to_int() << 8) | pkt.unsafe_get(6).to_int()
  if body_len > gossip_max_body_bytes ||
    gossip_hdr_bytes + body_len + 32 != pkt.length() {
    return
  }
  let unsigned = pkt[0:gossip_hdr_bytes + body_len]
  let rx_tag = pkt[gossip_hdr_bytes + body_len:gossip_hdr_bytes + body_len + 32]
  let expected_tag = hmac_sha256(self.secret[:], unsigned)
  if !ct_bytes_eq(rx_tag, expected_tag[:]) {
    self.auth_failures += 1UL
    return
  }
  let seq = read_u64_be(pkt, 7) catch { _ => return }
  if self.sender_seqs.get(sender_node) is Some(prev_seq) && seq <= prev_seq {
    self.replay_drops += 1UL
    return
  }
  if self.sender_seqs.contains(sender_node) || self.sender_seqs.length() < 1024 {
    self.sender_seqs[sender_node] = seq
  }
  // Authenticated non-replayed peer: learn return address for symmetric anti-entropy.
  self.add_peer(from_addr)

  let op = pkt.unsafe_get(2)
  let body = pkt[gossip_hdr_bytes:gossip_hdr_bytes + body_len]
  match op {
    b'\x01' => {
      let nd_opt = Some(decode_node_record(body)) catch { _ => None }
      if nd_opt is Some(nd) {
        let ttl = clamp_gossip_ttl(nd.lease_until_ms, default_ttl_ms)
        let exp = if ttl > 0xFFFF_FFFF_FFFF_FFFFUL - now_ms {
          0xFFFF_FFFF_FFFF_FFFFUL
        } else {
          now_ms + ttl
        }
        ignore(
          Some(self.store.upsert_node({ ..nd, lease_until_ms: exp, })) catch {
            _ => None
          },
        )
      }
    }
    b'\x02' =>
      if body.length() == 10 {
        let nid = ((body.unsafe_get(0).to_uint() << 8) |
        body.unsafe_get(1).to_uint()).to_uint16()
        let rev = read_u64_be(body, 2) catch { _ => 0UL }
        ignore(self.store.delete_node(nid, min_revision=rev))
      }
    b'\x03' => {
      let rt_opt = Some(decode_route_origin(body)) catch { _ => None }
      if rt_opt is Some(rt) {
        // Guard against Byte overflow wrap (`255 + 1 -> 0`) bypassing `HopLimit`!
        let next_hop = if rt.origin_node == self.store.local_node {
          rt.hop_count
        } else {
          let h = rt.hop_count.to_int()
          if h >= self.store.max_hops.to_int() || h >= 255 {
            return
          }
          (h + 1).to_byte()
        }
        let ttl = clamp_gossip_ttl(rt.lease_until_ms, default_ttl_ms)
        let exp = if ttl > 0xFFFF_FFFF_FFFF_FFFFUL - now_ms {
          0xFFFF_FFFF_FFFF_FFFFUL
        } else {
          now_ms + ttl
        }
        ignore(
          Some(
            self.store.upsert_route({
              ..rt,
              hop_count: next_hop,
              lease_until_ms: exp,
            }),
          ) catch {
            _ => None
          },
        )
      }
    }
    b'\x04' => {
      let rt_opt = Some(decode_route_origin(body)) catch { _ => None }
      if rt_opt is Some(rt) {
        ignore(
          self.store.delete_route(
            rt.namespace_prefix,
            rt.origin_node,
            min_revision=rt.revision,
          ),
        )
      }
    }
    b'\x05' => {
      // Reply ONLY with live (non-expired) records and cap burst size against UDP amplification.
      let mut sent_nodes = 0
      for i = 0; i < self.store.nodes.length() && sent_nodes < 128; i = i + 1 {
        let nd = self.store.nodes[i]
        if nd.lease_until_ms > 0UL && nd.lease_until_ms <= now_ms {
          continue
        }
        let rem = if nd.lease_until_ms > now_ms {
          nd.lease_until_ms - now_ms
        } else {
          default_ttl_ms
        }
        let enc_opt = Some(encode_node_record({ ..nd, lease_until_ms: rem, })) catch {
          _ => None
        }
        if enc_opt is Some(encoded) &&
          self.seal_packet(gossip_op_node_upsert, encoded[:]) is Some(reply) {
          self.sock.sendto(reply, from_addr) catch {
            e => if @async.is_being_cancelled() { raise e } else { () }
          }
          sent_nodes += 1
        }
      }
      let mut sent_routes = 0
      for i = 0; i < self.store.routes.length() && sent_routes < 256; i = i + 1 {
        let rt = self.store.routes[i]
        if rt.lease_until_ms > 0UL && rt.lease_until_ms <= now_ms {
          continue
        }
        let rem = if rt.lease_until_ms > now_ms {
          rt.lease_until_ms - now_ms
        } else {
          default_ttl_ms
        }
        let enc_opt = Some(encode_route_origin({ ..rt, lease_until_ms: rem, })) catch {
          _ => None
        }
        if enc_opt is Some(encoded) &&
          self.seal_packet(gossip_op_route_upsert, encoded[:]) is Some(reply) {
          self.sock.sendto(reply, from_addr) catch {
            e => if @async.is_being_cancelled() { raise e } else { () }
          }
          sent_routes += 1
        }
      }
    }
    _ => ()
  }
}

///|
pub impl ClusterDirectory for StaticGossipDirectory with fn register_or_renew_node(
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
  let eff_ttl = clamp_gossip_ttl(ttl_ms, default_lease_ttl_ms)
  let wire_rec : NodeRecord = { ..rec, revision: rev, lease_until_ms: eff_ttl, }
  if self.seal_packet(gossip_op_node_upsert, encode_node_record(wire_rec)[:])
    is Some(pkt) {
    self.broadcast_packet(pkt)
  }
  ignore(
    self.store.upsert_node({ ..wire_rec, lease_until_ms: now_ms + eff_ttl, }),
  )
}

///|
pub impl ClusterDirectory for StaticGossipDirectory with fn mark_node_draining(
  self,
  node_id,
  now_ms~,
) {
  guard self.store.get_node(node_id, now_ms) is Some(cur) else { return None }
  let rem_ttl = if cur.lease_until_ms > now_ms {
    cur.lease_until_ms - now_ms
  } else {
    default_lease_ttl_ms
  }
  let wire_rec : NodeRecord = {
    ..cur,
    status: Draining,
    revision: self.store.alloc_revision(now_ms~),
    lease_until_ms: rem_ttl,
  }
  if self.seal_packet(gossip_op_node_upsert, encode_node_record(wire_rec)[:])
    is Some(pkt) {
    self.broadcast_packet(pkt)
  }
  let updated = { ..wire_rec, lease_until_ms: now_ms + rem_ttl, }
  ignore(self.store.upsert_node(updated))
  Some(updated)
}

///|
pub impl ClusterDirectory for StaticGossipDirectory with fn remove_node(
  self,
  node_id,
) {
  let rev = self.store.alloc_revision()
  let b = Buffer(capacity=10)
  let u = node_id.to_int()
  b.write_byte(((u >> 8) & 0xFF).to_byte())
  b.write_byte((u & 0xFF).to_byte())
  write_u64_be(b, rev)
  if self.seal_packet(gossip_op_node_remove, b.to_bytes()[:]) is Some(pkt) {
    self.broadcast_packet(pkt)
  }
  ignore(self.store.delete_node(node_id))
}

///|
pub impl ClusterDirectory for StaticGossipDirectory with fn publish_route(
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
  let eff_ttl = clamp_gossip_ttl(ttl_ms, default_lease_ttl_ms)
  let wire_rt : RouteOrigin = { ..rt, revision: rev, lease_until_ms: eff_ttl, }
  let ok = self.store.upsert_route({
    ..wire_rt,
    lease_until_ms: now_ms + eff_ttl,
  })
  if ok {
    if self.seal_packet(gossip_op_route_upsert, encode_route_origin(wire_rt)[:])
      is Some(pkt) {
      self.broadcast_packet(pkt)
    }
  }
  ok
}

///|
pub impl ClusterDirectory for StaticGossipDirectory with fn withdraw_route(
  self,
  ns,
  origin_node,
) {
  let rev = self.store.alloc_revision()
  let dummy : RouteOrigin = {
    namespace_prefix: ns,
    origin_node,
    hop_count: b'\x00',
    revision: rev,
    lease_until_ms: 0UL,
  }
  if self.seal_packet(gossip_op_route_withdraw, encode_route_origin(dummy)[:])
    is Some(pkt) {
    self.broadcast_packet(pkt)
  }
  ignore(self.store.delete_route(ns, origin_node))
}

///|
pub impl ClusterDirectory for StaticGossipDirectory with fn sync(self, now_ms~) {
  let mut drained = 0
  while drained < 256 {
    let rx_opt = @async.with_timeout_opt(2, () => {
      self.sock.recvfrom(self.rx_scratch)
    }) catch {
      e => if @async.is_being_cancelled() { raise e } else { None }
    }
    match rx_opt {
      Some((n, from_addr)) => {
        drained += 1
        if n > 0 {
          let view = self.rx_scratch.unsafe_reinterpret_as_bytes()[0:n]
          self.handle_gossip_datagram(
            view, from_addr, now_ms, default_lease_ttl_ms,
          )
        }
      }
      None => break
    }
  }
  self.store.expire_stale(now_ms)
  self.store.take_deltas()
}

///|
pub impl ClusterDirectory for StaticGossipDirectory with fn healthy_nodes(
  self,
  now_ms~,
) {
  self.store.healthy_nodes(now_ms)
}

///|
pub impl ClusterDirectory for StaticGossipDirectory with fn get_node(
  self,
  node_id,
  now_ms~,
) {
  self.store.get_node(node_id, now_ms)
}

///|
pub impl ClusterDirectory for StaticGossipDirectory with fn lookup_route_origins(
  self,
  ns,
  exclude_node~,
  now_ms~,
) {
  self.store.lookup_route_origins(ns, exclude_node, now_ms)
}

///|
pub impl ClusterDirectory for StaticGossipDirectory with fn pick_goaway_uri(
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
