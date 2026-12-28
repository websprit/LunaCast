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
let gossip_op_revoke_upsert : Byte = b'\x06'

///|
let gossip_op_mute_upsert : Byte = b'\x07'

///|
let gossip_op_room_snapshot : Byte = b'\x08'

///|
let gossip_max_body_bytes : Int32 = 6000

///|
let gossip_max_relative_ttl_ms : UInt64 = 86_400_000UL

///|
let gossip_hdr_bytes : Int32 = 23

///|
let gossip_max_clock_skew_ms : Int64 = 30_000L

///|
let gossip_pull_cooldown_ms : Int64 = 1_000L

///|
/// RFC 6479-style 64-packet sliding anti-replay window tolerating UDP packet reordering while
/// deterministically rejecting duplicate or stale (>63 behind `max_seq`) packets.
#valtype
priv struct SeqWindow {
  max_seq : UInt64
  bits : UInt64
}

///|
fn accept_gossip_seq(prev : SeqWindow?, seq : UInt64) -> SeqWindow? {
  if seq == 0UL {
    return None
  }
  match prev {
    None => Some({ max_seq: seq, bits: 1UL, })
    Some(w) =>
      if seq > w.max_seq {
        let shift = seq - w.max_seq
        let new_bits = if shift >= 64UL {
          1UL
        } else {
          (w.bits << shift.to_int()) | 1UL
        }
        Some({ max_seq: seq, bits: new_bits, })
      } else if seq == w.max_seq {
        None
      } else {
        let diff = w.max_seq - seq
        if diff >= 64UL {
          None
        } else {
          let mask = 1UL << diff.to_int()
          if (w.bits & mask) != 0UL {
            None
          } else {
            Some({ max_seq: w.max_seq, bits: w.bits | mask, })
          }
        }
      }
  }
}

///|
struct StaticGossipDirectory {
  sock : @socket.UdpServer
  room_inbox : Array[GossipRoomSnapshot]?
  peers : Array[@socket.Addr]
  secret : Bytes
  store : ClusterStateStore
  rx_scratch : FixedArray[Byte]
  /// Bounded per-sender 64-packet sliding sequence tracker preventing packet replay attacks.
  sender_seqs : Map[UInt16, SeqWindow]
  /// Per-sender cooldown timestamps throttling `op=0x05` anti-entropy replies against UDP amplification.
  last_pull_reply_ms : Map[UInt16, Int64]
  /// Per-sender cooldown timestamps throttling epoch-reset anti-entropy pulls.
  last_epoch_pull_ms : Map[UInt16, Int64]
  mut tx_seq : UInt64
  mut auth_failures : UInt64
  mut replay_drops : UInt64
  mut full_resync_count : UInt64
}

///|
pub async fn StaticGossipDirectory::bind(
  local_node~ : UInt16,
  bind_addr~ : String,
  seed_peers~ : Array[String],
  secret~ : Bytes,
  room_catalog~ : Bool = false,
) -> StaticGossipDirectory {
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
    room_inbox: if room_catalog {
      Some([])
    } else {
      None
    },
    peers,
    secret: derived_secret,
    store: ClusterStateStore::new(local_node~),
    rx_scratch: FixedArray::make(8192, b'\x00'),
    sender_seqs: Map([]),
    last_pull_reply_ms: Map([]),
    last_epoch_pull_ms: Map([]),
    tx_seq: (epoch_ms << 16) + 1UL,
    auth_failures: 0UL,
    replay_drops: 0UL,
    full_resync_count: 0UL,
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
  let sent_wall_ms = (@async.now() & 0x7FFF_FFFF_FFFF_FFFFL).reinterpret_as_uint64()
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
  write_u64_be(buf, sent_wall_ms)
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
      _ => ()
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
  if sender_node == 0 || sender_node == self.store.local_node {
    return
  }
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
  let sent_wall_ms = (read_u64_be(pkt, 15) catch { _ => return }).reinterpret_as_int64()
  let now_wall_ms = @async.now()
  let skew = if now_wall_ms >= sent_wall_ms {
    now_wall_ms - sent_wall_ms
  } else {
    sent_wall_ms - now_wall_ms
  }
  if sent_wall_ms <= 0L || skew > gossip_max_clock_skew_ms {
    self.replay_drops += 1UL
    return
  }
  let op = pkt.unsafe_get(2)
  let body = pkt[gossip_hdr_bytes:gossip_hdr_bytes + body_len]
  // Authenticated restart recovery: ONLY after HMAC-SHA256 & clock-skew verification succeed,
  // if a `node_upsert` carries a strictly newer `node_epoch` for `sender_node`, safely reset its
  // 64-packet `SeqWindow` (handling NTP step-back or sub-millisecond restart) and schedule pull.
  let mut predecoded_node : NodeRecord? = None
  let mut epoch_advanced = false
  if op == gossip_op_node_upsert && seq > 0UL {
    if (Some(decode_node_record(body)) catch { _ => None }) is Some(nd) {
      predecoded_node = Some(nd)
      let known_ep = self.store.known_node_epoch(sender_node)
      if nd.node_id == sender_node &&
        nd.node_epoch > 0UL &&
        nd.node_epoch > known_ep {
        self.sender_seqs.remove(sender_node)
        epoch_advanced = known_ep > 0UL
      }
    }
  }
  match accept_gossip_seq(self.sender_seqs.get(sender_node), seq) {
    Some(next_win) =>
      if self.sender_seqs.contains(sender_node) ||
        self.sender_seqs.length() < 1024 {
        self.sender_seqs[sender_node] = next_win
      } else {
        // Fail closed when replay table is saturated (never bypass anti-replay!).
        self.replay_drops += 1UL
        return
      }
    None => {
      self.replay_drops += 1UL
      return
    }
  }
  // Authenticated non-replayed peer: learn return address for symmetric anti-entropy.
  self.add_peer(from_addr)

  match op {
    b'\x01' => {
      let nd_opt = match predecoded_node {
        Some(nd) => Some(nd)
        None => Some(decode_node_record(body)) catch { _ => None }
      }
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
        if epoch_advanced {
          let cooled = match self.last_epoch_pull_ms.get(sender_node) {
            Some(prev_ms) => now_wall_ms - prev_ms >= gossip_pull_cooldown_ms
            None => true
          }
          if cooled {
            if self.last_epoch_pull_ms.contains(sender_node) ||
              self.last_epoch_pull_ms.length() < 1024 {
              self.last_epoch_pull_ms[sender_node] = now_wall_ms
            }
            if self.seal_packet(gossip_op_pull, b""[:]) is Some(pull_pkt) {
              self.sock.sendto(pull_pkt, from_addr) catch {
                _ => ()
              }
              self.full_resync_count += 1UL
            }
          }
        }
      }
    }
    b'\x02' =>
      if body.length() == 10 {
        let nid = ((body.unsafe_get(0).to_uint() << 8) |
        body.unsafe_get(1).to_uint()).to_uint16()
        if nid != sender_node {
          return
        }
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
        let next_path = append_hop_path(
          rt.hop_path,
          rt.origin_node,
          sender_node,
        )
        ignore(
          Some(
            self.store.upsert_route({
              ..rt,
              hop_count: next_hop,
              hop_path: next_path,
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
      if rt_opt is Some(rt) && rt.origin_node == sender_node {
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
      // Rate-limit anti-entropy pull responses per sender and bound burst size against UDP amplification.
      if self.last_pull_reply_ms.get(sender_node) is Some(prev_ms) &&
        now_wall_ms - prev_ms < gossip_pull_cooldown_ms {
        return
      }
      if self.last_pull_reply_ms.contains(sender_node) ||
        self.last_pull_reply_ms.length() < 1024 {
        self.last_pull_reply_ms[sender_node] = now_wall_ms
      }
      let mut sent_nodes = 0
      for i = 0; i < self.store.nodes.length() && sent_nodes < 32; i = i + 1 {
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
            _ => ()
          }
          sent_nodes += 1
        }
      }
      let mut sent_routes = 0
      for i = 0; i < self.store.routes.length() && sent_routes < 64; i = i + 1 {
        let rt = self.store.routes[i]
        if rt.lease_until_ms > 0UL && rt.lease_until_ms <= now_ms {
          continue
        }
        let rem = if rt.lease_until_ms > now_ms {
          rt.lease_until_ms - now_ms
        } else {
          default_ttl_ms
        }
        // Preserve origin-announced data-plane `hop_count` across gossip anti-entropy pulls so
        // control-plane relaying does not artificially inflate cascade hop counts.
        let wire_hop = if rt.origin_node != self.store.local_node &&
          rt.hop_count > b'\x00' {
          (rt.hop_count.to_int() - 1).to_byte()
        } else {
          rt.hop_count
        }
        let enc_opt = Some(
          encode_route_origin({
            ..rt,
            hop_count: wire_hop,
            lease_until_ms: rem,
          }),
        ) catch {
          _ => None
        }
        if enc_opt is Some(encoded) &&
          self.seal_packet(gossip_op_route_upsert, encoded[:]) is Some(reply) {
          self.sock.sendto(reply, from_addr) catch {
            _ => ()
          }
          sent_routes += 1
        }
      }
      let mut sent_revs = 0
      for i = 0
          i < self.store.revocations.length() && sent_revs < 64
          i = i + 1 {
        let rv = self.store.revocations[i]
        if rv.lease_until_ms > 0UL && rv.lease_until_ms <= now_ms {
          continue
        }
        let rem = if rv.lease_until_ms > now_ms {
          rv.lease_until_ms - now_ms
        } else {
          default_policy_ttl_ms
        }
        let enc_opt = Some(
          encode_subject_revocation({ ..rv, lease_until_ms: rem, }),
        ) catch {
          _ => None
        }
        if enc_opt is Some(encoded) &&
          self.seal_packet(gossip_op_revoke_upsert, encoded[:]) is Some(reply) {
          self.sock.sendto(reply, from_addr) catch {
            _ => ()
          }
          sent_revs += 1
        }
      }
      let mut sent_mutes = 0
      for i = 0; i < self.store.mutes.length() && sent_mutes < 64; i = i + 1 {
        let mt = self.store.mutes[i]
        if mt.lease_until_ms > 0UL && mt.lease_until_ms <= now_ms {
          continue
        }
        let rem = if mt.lease_until_ms > now_ms {
          mt.lease_until_ms - now_ms
        } else {
          default_policy_ttl_ms
        }
        let enc_opt = Some(
          encode_track_mute_record({ ..mt, lease_until_ms: rem, }),
        ) catch {
          _ => None
        }
        if enc_opt is Some(encoded) &&
          self.seal_packet(gossip_op_mute_upsert, encoded[:]) is Some(reply) {
          self.sock.sendto(reply, from_addr) catch {
            _ => ()
          }
          sent_mutes += 1
        }
      }
    }
    b'\x06' => {
      let rv_opt = Some(decode_subject_revocation(body)) catch { _ => None }
      if rv_opt is Some(rv) {
        let ttl = clamp_gossip_ttl(rv.lease_until_ms, default_policy_ttl_ms)
        let exp = if ttl > 0xFFFF_FFFF_FFFF_FFFFUL - now_ms {
          0xFFFF_FFFF_FFFF_FFFFUL
        } else {
          now_ms + ttl
        }
        ignore(
          Some(self.store.upsert_revocation({ ..rv, lease_until_ms: exp, })) catch {
            _ => None
          },
        )
      }
    }
    b'\x07' => {
      let mt_opt = Some(decode_track_mute_record(body)) catch { _ => None }
      if mt_opt is Some(mt) {
        let ttl = clamp_gossip_ttl(mt.lease_until_ms, default_policy_ttl_ms)
        let exp = if ttl > 0xFFFF_FFFF_FFFF_FFFFUL - now_ms {
          0xFFFF_FFFF_FFFF_FFFFUL
        } else {
          now_ms + ttl
        }
        ignore(
          Some(self.store.upsert_track_mute({ ..mt, lease_until_ms: exp, })) catch {
            _ => None
          },
        )
      }
    }
    b'\x08' =>
      if self.room_inbox is Some(inbox) &&
        inbox.length() < 256 &&
        body.length() > 8 &&
        (Some(read_u64_be(body, 0)) catch { _ => None }) is Some(epoch) &&
        epoch != 0UL &&
        self.store.get_node(sender_node, now_ms) is Some(node) &&
        node.node_epoch == epoch {
        // rx_scratch is reused on the next recvfrom.
        inbox.push({
          node_id: sender_node,
          node_epoch: epoch,
          seq,
          payload: body[8:].to_owned(),
        })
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
  let now_ms = (@async.now() & 0x7FFF_FFFF_FFFF_FFFFL).reinterpret_as_uint64()
  let rev = self.store.alloc_revision(now_ms~)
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
  let now_ms = (@async.now() & 0x7FFF_FFFF_FFFF_FFFFL).reinterpret_as_uint64()
  let rev = self.store.alloc_revision(now_ms~)
  let dummy : RouteOrigin = {
    namespace_prefix: ns,
    origin_node,
    hop_count: b'\x00',
    revision: rev,
    lease_until_ms: 0UL,
    hop_path: [],
    route_cost: 0U,
    origin_epoch: 0UL,
  }
  if self.seal_packet(gossip_op_route_withdraw, encode_route_origin(dummy)[:])
    is Some(pkt) {
    self.broadcast_packet(pkt)
  }
  ignore(self.store.delete_route(ns, origin_node))
}

///|
pub impl ClusterDirectory for StaticGossipDirectory with fn publish_revocation(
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
  let eff_ttl = clamp_gossip_ttl(ttl_ms, default_policy_ttl_ms)
  let wire_rv : SubjectRevocation = {
    subject: rec.subject,
    revoke_below_gen: eff_gen,
    revision: rev,
    lease_until_ms: eff_ttl,
  }
  let changed = self.store.upsert_revocation({
    ..wire_rv,
    lease_until_ms: now_ms + eff_ttl,
  })
  if self.seal_packet(
      gossip_op_revoke_upsert,
      encode_subject_revocation(wire_rv)[:],
    )
    is Some(pkt) {
    self.broadcast_packet(pkt)
  }
  changed
}

///|
pub impl ClusterDirectory for StaticGossipDirectory with fn publish_track_mute(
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
  let eff_ttl = clamp_gossip_ttl(ttl_ms, default_policy_ttl_ms)
  let wire_mt : TrackMuteRecord = {
    ..rec,
    revision: rev,
    lease_until_ms: eff_ttl,
  }
  let changed = self.store.upsert_track_mute({
    ..wire_mt,
    lease_until_ms: now_ms + eff_ttl,
  })
  if self.seal_packet(
      gossip_op_mute_upsert,
      encode_track_mute_record(wire_mt)[:],
    )
    is Some(pkt) {
    self.broadcast_packet(pkt)
  }
  changed
}

///|
pub impl ClusterDirectory for StaticGossipDirectory with fn lookup_revocation(
  self,
  subject,
  now_ms~,
) {
  self.store.lookup_revocation(subject, now_ms)
}

///|
pub impl ClusterDirectory for StaticGossipDirectory with fn is_track_muted_in_dir(
  self,
  track,
  now_ms~,
) {
  self.store.is_track_muted(track, now_ms)
}

///|
pub impl ClusterDirectory for StaticGossipDirectory with fn sync(self, now_ms~) {
  let mut drained = 0
  while drained < 256 {
    let rx_opt = @async.with_timeout_opt(2, () => {
      self.sock.recvfrom(self.rx_scratch)
    }) catch {
      _ => None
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
  // Reclaim anti-replay state for expired nodes when map grows beyond live node count.
  if self.sender_seqs.length() > self.store.nodes.length() + 64 {
    let live_ids : Map[UInt16, Bool] = Map(
      [],
      capacity=self.store.nodes.length(),
    )
    for i = 0; i < self.store.nodes.length(); i = i + 1 {
      live_ids[self.store.nodes[i].node_id] = true
    }
    let stale_senders : Array[UInt16] = []
    for k, _ in self.sender_seqs {
      if !live_ids.contains(k) {
        stale_senders.push(k)
      }
    }
    for i = 0; i < stale_senders.length(); i = i + 1 {
      self.sender_seqs.remove(stale_senders[i])
    }
  }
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
pub impl ClusterDirectory for StaticGossipDirectory with fn lookup_sub_namespaces(
  self,
  sub_prefix,
  exclude_node~,
  now_ms~,
) {
  self.store.lookup_sub_namespaces(sub_prefix, exclude_node, now_ms)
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

///|
pub impl ClusterDirectory for StaticGossipDirectory with fn full_resync_count(
  self,
) {
  self.full_resync_count
}
