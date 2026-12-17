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
/// Parse once for both deployment policy and the actual dialer. Authentication
/// belongs in the password setting, never in a URI or diagnostic message.
pub fn parse_redis_endpoint(
  endpoint : String,
) -> (Bool, String, Int32) raise ClusterError {
  let tls = endpoint.has_prefix("rediss://")
  let addr = if tls {
    endpoint[9:].to_owned()
  } else if endpoint.has_prefix("redis://") {
    endpoint[8:].to_owned()
  } else {
    endpoint
  }
  for ch in addr {
    if ch.to_int() <= 32 ||
      ch.to_int() >= 127 ||
      ch == '@' ||
      ch == '/' ||
      ch == '\\' ||
      ch == '?' ||
      ch == '#' ||
      ch == '%' {
      raise InvalidConfig(
        "expected Redis host:port without credentials or path",
      )
    }
  }
  let (host, port) = split_host_port(addr)
  if host.is_empty() ||
    host.contains("[") ||
    host.contains("]") ||
    host.contains(":") != addr.has_prefix("[") {
    raise InvalidConfig("invalid Redis host")
  }
  let authority = if addr.has_prefix("[") {
    "[\{host}]:\{port}"
  } else {
    "\{host}:\{port}"
  }
  if authority != addr {
    raise InvalidConfig("noncanonical Redis host:port")
  }
  (tls, host, port)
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
priv enum RedisStream {
  PlainTcp(@socket.Tcp)
  TlsConn(@socket.Tcp, @tls.Tls)
}

///|
fn RedisStream::close(self : RedisStream) -> Unit {
  match self {
    PlainTcp(c) => c.close()
    TlsConn(c, t) => {
      t.close()
      c.close()
    }
  }
}

///|
async fn RedisStream::write_all(self : RedisStream, data : BytesView) -> Unit {
  match self {
    PlainTcp(c) => c.write(data)
    TlsConn(_, t) => t.write(data)
  }
}

///|
async fn[R : @io.Reader] read_resp_line_bounded(stream : R) -> String {
  let line_opt = stream.read_until("\r\n") catch {
    _ => raise IoFailure("socket error reading RESP line")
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
async fn[R : @io.Reader] read_resp_val_reader(
  stream : R,
  depth : Int32,
) -> RespVal {
  if depth > 4 {
    raise WireMalformed("RESP nesting depth exceeded")
  }
  let line = read_resp_line_bounded(stream)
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
      let raw = stream.read_exactly(n + 2) catch {
        _ => raise WireMalformed("truncated RESP bulk payload")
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
        items.push(read_resp_val_reader(stream, depth + 1))
      }
      Arr(items)
    }
    _ => raise WireMalformed("unknown RESP type byte")
  }
}

///|
async fn read_resp_val(stream : RedisStream, depth : Int32) -> RespVal {
  match stream {
    PlainTcp(c) => read_resp_val_reader(c, depth)
    TlsConn(_, t) => read_resp_val_reader(t, depth)
  }
}

///|
pub struct RedisDirectory {
  priv host : String
  priv port : Int32
  priv use_tls : Bool
  priv mut resolved_addr : @socket.Addr?
  priv prefix : String
  priv username : String
  priv password : String
  priv auth_secret : Bytes
  priv store : ClusterStateStore
  priv io_mutex : @async.Semaphore
  priv mut conn : RedisStream?
  priv mut needs_full_reconcile : Bool
  priv mut full_resync_count : UInt64
}

///|
pub fn RedisDirectory::new(
  local_node~ : UInt16,
  endpoint~ : String,
  prefix~ : String = "lunacast:v1",
  username~ : String = "",
  password~ : String = "",
  auth_secret~ : Bytes = b"",
) -> RedisDirectory raise ClusterError {
  let (use_tls, host, port) = parse_redis_endpoint(endpoint)
  let clean_ep = if host.contains(":") {
    "[\{host}]:\{port}"
  } else {
    "\{host}:\{port}"
  }
  let resolved_addr = Some(@socket.Addr::parse(clean_ep[:])) catch { _ => None }
  {
    host,
    port,
    use_tls,
    resolved_addr,
    prefix,
    username,
    password,
    auth_secret,
    store: ClusterStateStore::new(local_node~),
    io_mutex: @async.Semaphore(1),
    conn: None,
    needs_full_reconcile: false,
    full_resync_count: 0UL,
  }
}

///|
fn RedisDirectory::close_unlocked(self : RedisDirectory) -> Unit {
  if self.conn is Some(c) {
    c.close()
    self.conn = None
  }
}

///|
pub fn RedisDirectory::close(self : RedisDirectory) -> Unit {
  if self.io_mutex.try_acquire() {
    defer self.io_mutex.release()
    self.close_unlocked()
  } else {
    self.close_unlocked()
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
    _ =>
      raise IoFailure("failed to resolve Redis host \{self.host}:\{self.port}")
  }
  self.resolved_addr = Some(a)
  a
}

///|
async fn RedisDirectory::exec(
  self : RedisDirectory,
  args : ArrayView[Bytes],
) -> RespVal {
  self.io_mutex.acquire()
  defer self.io_mutex.release()
  for attempt = 0; attempt < 2; attempt = attempt + 1 {
    let stream = match self.conn {
      Some(c) => c
      None => {
        let addr = self.resolve_endpoint()
        let raw_tcp = @async.with_timeout(5000, () => @socket.Tcp::connect(addr)) catch {
          _ => raise IoFailure("failed to connect to Redis \{addr}")
        }
        let c : RedisStream = if self.use_tls {
          let t = @async.with_timeout(5000, () => {
            @tls.Tls::client(raw_tcp, host=self.host, sni=true)
          }) catch {
            _ => {
              raw_tcp.close()
              raise IoFailure(
                "failed TLS handshake with Redis \{self.host}:\{self.port}",
              )
            }
          }
          TlsConn(raw_tcp, t)
        } else {
          PlainTcp(raw_tcp)
        }
        if !self.password.is_empty() {
          errdefer c.close()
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
          let w_ok = @async.with_timeout_opt(5000, () => {
            c.write_all(auth_wire[:])
          }) catch {
            _ => None
          }
          if w_ok is None {
            raise IoFailure("failed writing AUTH to Redis")
          }
          let auth_reply = @async.with_timeout(5000, () => read_resp_val(c, 0)) catch {
            _ => raise IoFailure("Redis AUTH reply timed out or failed")
          }
          if auth_reply is ErrMsg(msg) {
            raise AuthFailed("Redis AUTH rejected: \{msg}")
          }
        }
        self.conn = Some(c)
        c
      }
    }
    let wire = encode_resp_command(args)
    let w_ok = @async.with_timeout_opt(5000, () => stream.write_all(wire[:])) catch {
      _ => None
    }
    if w_ok is Some(_) {
      let r_res : Result[RespVal, Error] = try {
        let v = @async.with_timeout(5000, () => read_resp_val(stream, 0)) catch {
          _ => raise IoFailure("Redis read timeout or socket error")
        }
        Ok(v)
      } catch {
        e => Err(e)
      }
      match r_res {
        Ok(ErrMsg(msg)) => raise IoFailure("Redis error: \{msg}")
        Ok(val) => return val
        Err(e) => {
          self.close_unlocked()
          self.needs_full_reconcile = true
          if e is CapacityExceeded(m) {
            raise CapacityExceeded(m)
          }
        }
      }
    } else {
      self.close_unlocked()
      self.needs_full_reconcile = true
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
  let encoded = encode_node_record(stamped)
  self.set_key(
    "\{self.prefix}:node:\{rec.node_id}",
    seal_directory_value(self.auth_secret[:], encoded[:]),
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
  let encoded = encode_node_record(updated)
  self.set_key(
    "\{self.prefix}:node:\{node_id}",
    seal_directory_value(self.auth_secret[:], encoded[:]),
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
  let encoded = encode_route_origin(stamped)
  self.set_key(
    "\{self.prefix}:route:\{suffix}",
    seal_directory_value(self.auth_secret[:], encoded[:]),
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
pub impl ClusterDirectory for RedisDirectory with fn publish_revocation(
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
  let suffix = subject_kv_suffix(rec.subject)
  let encoded = encode_subject_revocation(stamped)
  self.set_key(
    "\{self.prefix}:revoke:\{suffix}",
    seal_directory_value(self.auth_secret[:], encoded[:]),
    ttl_ms,
  )
  let exp = if ttl_ms == 0UL { 0UL } else { now_ms + ttl_ms }
  self.store.upsert_revocation({ ..stamped, lease_until_ms: exp, })
}

///|
pub impl ClusterDirectory for RedisDirectory with fn publish_track_mute(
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
  let suffix = track_kv_suffix(rec.track)
  let encoded = encode_track_mute_record(stamped)
  self.set_key(
    "\{self.prefix}:mute:\{suffix}",
    seal_directory_value(self.auth_secret[:], encoded[:]),
    ttl_ms,
  )
  let exp = if ttl_ms == 0UL { 0UL } else { now_ms + ttl_ms }
  self.store.upsert_track_mute({ ..stamped, lease_until_ms: exp, })
}

///|
pub impl ClusterDirectory for RedisDirectory with fn policy_snapshot_complete(
  self,
) {
  !self.needs_full_reconcile
}

///|
pub impl ClusterDirectory for RedisDirectory with fn sync(self, now_ms~) {
  let match_pat = string_to_utf8_bytes("\{self.prefix}:*")
  let keys : Array[Bytes] = []
  let max_keys = self.store.max_nodes +
    self.store.max_routes +
    self.store.max_policies * 2
  let mut cursor = b"0"
  let mut rounds = 0
  let mut scan_complete = false
  errdefer {
    self.needs_full_reconcile = true
  }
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
      guard found[i] is Bulk(Some(kb)) && keys.length() < max_keys else {
        raise WireMalformed("invalid or oversized Redis SCAN result")
      }
      keys.push(kb)
    }
    if next_cur == b"0" {
      scan_complete = true
      break
    }
    cursor = next_cur
  }

  let remote_nodes : Array[NodeRecord] = []
  let remote_routes : Array[RouteOrigin] = []
  let remote_revocations : Array[SubjectRevocation] = []
  let remote_mutes : Array[TrackMuteRecord] = []
  let node_pfx = "\{self.prefix}:node:"
  let route_pfx = "\{self.prefix}:route:"
  let rev_pfx = "\{self.prefix}:revoke:"
  let mute_pfx = "\{self.prefix}:mute:"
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
    if vals_reply is Arr(vals) && vals.length() == batch_end - idx {
      let take = vals.length()
      for j = 0; j < take; j = j + 1 {
        if vals[j] is Bulk(Some(vraw)) {
          let kstr_opt = Some(decode_utf8_strict(keys[idx + j][:])) catch {
            _ => None
          }
          guard kstr_opt is Some(kstr) else { continue }
          if kstr.has_prefix(node_pfx) {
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
          } else if kstr.has_prefix(route_pfx) {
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
            if (Some(decode_track_mute_record(verified[:])) catch { _ => None })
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
    } else {
      raise WireMalformed("incomplete Redis MGET reply")
    }
    idx = batch_end
  }

  if scan_complete {
    self.store.reconcile_snapshot(remote_nodes, remote_routes, now_ms)
    if self.needs_full_reconcile {
      self.full_resync_count += 1UL
      self.needs_full_reconcile = false
    }
  } else {
    self.needs_full_reconcile = true
    self.store.merge_partial_snapshot(remote_nodes, remote_routes, now_ms)
  }
  self.store.merge_remote_policies(
    remote_revocations, remote_mutes, scan_complete, now_ms,
  )
  self.store.expire_stale(now_ms)
  self.store.take_deltas()
}

///|
pub impl ClusterDirectory for RedisDirectory with fn lookup_revocation(
  self,
  subject,
  now_ms~,
) {
  self.store.lookup_revocation(subject, now_ms)
}

///|
pub impl ClusterDirectory for RedisDirectory with fn is_track_muted_in_dir(
  self,
  track,
  now_ms~,
) {
  self.store.is_track_muted(track, now_ms)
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
pub impl ClusterDirectory for RedisDirectory with fn lookup_sub_namespaces(
  self,
  sub_prefix,
  exclude_node~,
  now_ms~,
) {
  self.store.lookup_sub_namespaces(sub_prefix, exclude_node, now_ms)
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

///|
pub impl ClusterDirectory for RedisDirectory with fn full_resync_count(self) {
  self.full_resync_count
}
