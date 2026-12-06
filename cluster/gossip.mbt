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
  priv sock : @socket.UdpServer
  priv peers : Array[@socket.Addr]
  priv secret : Bytes
  priv store : ClusterStateStore
  priv rx_scratch : FixedArray[Byte]
  /// Bounded per-sender monotonic sequence tracker preventing packet replay attacks.
  priv sender_seqs : Map[UInt16, UInt64]
  priv mut tx_seq : UInt64
  priv mut auth_failures : UInt64
  priv mut replay_drops : UInt64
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
