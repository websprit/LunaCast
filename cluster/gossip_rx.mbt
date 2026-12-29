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
