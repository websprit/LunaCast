///|
/// Reuse only idle authenticated connections. A writer takes ownership of
/// the socket until the entire message has been sent or the socket is closed.
priv struct L2ControlSlot {
  lock : @async.Semaphore
  clock : @driver.MonotonicClock
  mut retry_us : Int64
}

///|
let l2_control_write_timeout_ms : Int32 = 250

///|
let l2_control_retry_us : Int64 = 500_000L

///|
async fn WorkerRuntime::send_l2_ctrl_frame(
  self : WorkerRuntime,
  addr_str : String,
  op : Byte,
  track_slot : UInt32,
  payload : BytesView,
  keep_alive~ : Bool = true,
) -> Unit {
  if addr_str.is_empty() {
    return
  }
  if encode_l2_ctrl_frame(op, track_slot, payload) is Some(frame) {
    ignore(self.write_l2_ctrl_frames(addr_str, frame, keep_alive~))
  }
}

///|
fn encode_l2_ctrl_frame(
  op : Byte,
  track_slot : UInt32,
  payload : BytesView,
  flags~ : Byte = b'\x00',
) -> Bytes? {
  let hdr : @cascade.LoopHeader = {
    op,
    flags,
    track_slot,
    group_id: 0UL,
    subgroup_id: 0U,
    object_id: 0U,
    priority: b'\x00',
    status_byte: b'\x00',
    loc_flags16: 0,
    props_len: 0,
    payload_len: 0,
  }
  Some(@cascade.encode_loop_frame(hdr, b""[:], payload)) catch {
    _ => None
  }
}

///|
/// Send one frame or a batch on a dedicated L2 control connection. A timed-out
/// write can end mid-frame, so never reuse that stream or replay the batch.
async fn WorkerRuntime::write_l2_ctrl_frames(
  self : WorkerRuntime,
  addr_str : String,
  frame : Bytes,
  keep_alive~ : Bool = true,
  bypass_backoff~ : Bool = false,
) -> Bool {
  let slot = match self.l2_ctrl_locks.get(addr_str) {
    Some(s) => s
    None => {
      let s : L2ControlSlot = {
        lock: @async.Semaphore(1),
        clock: @driver.MonotonicClock::start(),
        retry_us: 0L,
      }
      self.l2_ctrl_locks[addr_str] = s
      s
    }
  }
  let current = fn() {
    self.l2_ctrl_locks.get(addr_str) is Some(s) && physical_equal(slot, s)
  }
  slot.lock.acquire()
  defer slot.lock.release()
  // One-shot notifications still serialize on this slot and reuse its stream.
  if !current() ||
    (keep_alive && !bypass_backoff && slot.clock.now_us() < slot.retry_us) {
    return false
  }
  let mut owned = if keep_alive {
    self.l2_ctrl_conns.remove_and_get(addr_str)
  } else {
    None
  }
  defer (if owned is Some(tcp) { tcp.close() })
  for _ in 0..<2 {
    let cached = owned is Some(_)
    if !cached {
      guard (Some(@socket.Addr::parse(addr_str[:])) catch { _ => None })
        is Some(addr) else {
        break
      }
      // Keep a reference outside the timeout so cancellation during the
      // handshake and a timeout racing connect completion both release the fd.
      let connected = @async.with_timeout_opt(1000, () => {
        let tcp = @socket.Tcp::connect(addr)
        owned = Some(tcp)
        ignore(
          @cascade.perform_loop_client_handshake(
            tcp,
            self.cfg.worker_slot,
            effective_l2_secret(self.cfg)[:],
            timeout_ms=500,
          ),
        )
      }) catch {
        _ => None
      }
      if connected is None || !current() {
        break
      }
    }
    guard owned is Some(tcp) else { break }
    let wrote = @async.with_timeout_opt(l2_control_write_timeout_ms, () => {
      tcp.write(frame)
      true
    }) catch {
      _ => Some(false)
    }
    if wrote == Some(true) {
      if !current() {
        return false
      }
      if keep_alive {
        slot.retry_us = 0L
        self.l2_ctrl_conns[addr_str] = tcp
        owned = None
      }
      return true
    }
    // A stale cached connection may have been closed by a restarted sibling.
    // Retry that ordinary I/O error once, on a fresh authenticated connection.
    if !cached || wrote is None || !current() || @async.is_being_cancelled() {
      break
    }
    tcp.close()
    owned = None
  }
  if keep_alive {
    slot.retry_us = slot.clock.now_us() + l2_control_retry_us
  }
  false
}

///|
async fn WorkerRuntime::broadcast_to_siblings(
  self : WorkerRuntime,
  op : Byte,
  payload : BytesView,
  track_slot? : UInt32,
) -> Unit {
  if self.sibling_loops.is_empty() {
    return
  }
  let tslot = match track_slot {
    Some(s) => s
    None => self.cfg.worker_slot.to_uint()
  }
  guard encode_l2_ctrl_frame(op, tslot, payload) is Some(frame) else { return }
  // Periodic route snapshots cannot recover these one-shot control broadcasts.
  // Bulk replay via send_l2_ctrl_frame still respects per-address backoff.
  let bypass_backoff = op == @cascade.loop_op_auth_revoke ||
    op == @cascade.loop_op_track_mute ||
    op == @cascade.loop_op_room_sync ||
    op == @cascade.loop_op_drain_goaway
  for entry in self.sibling_loops {
    let (slot, addr_str) = entry
    if slot == self.cfg.worker_slot || addr_str.is_empty() {
      continue
    }
    if slot == b'\xFF' &&
      self.cfg.workers < 256 &&
      op != @cascade.loop_op_drain_goaway {
      continue
    }
    ignore(self.write_l2_ctrl_frames(addr_str, frame, bypass_backoff~))
  }
}

///|
async fn WorkerRuntime::notify_supervisor_drain(
  self : WorkerRuntime,
  payload : BytesView,
) -> Unit {
  if !self.cfg.supervisor_ctrl_tcp.is_empty() {
    self.send_l2_ctrl_frame(
      self.cfg.supervisor_ctrl_tcp,
      @cascade.loop_op_drain_goaway,
      self.cfg.worker_slot.to_uint(),
      payload,
      keep_alive=false,
    )
  }
}

///|
async fn WorkerRuntime::notify_supervisor_ready(
  self : WorkerRuntime,
  quic_addr : @socket.Addr,
  loop_addr : @socket.Addr,
) -> Unit {
  if !self.cfg.supervisor_ctrl_tcp.is_empty() {
    let payload = @cluster.string_to_utf8_bytes("\{quic_addr}|\{loop_addr}")
    self.send_l2_ctrl_frame(
      self.cfg.supervisor_ctrl_tcp,
      @cascade.loop_op_worker_ready,
      self.cfg.worker_slot.to_uint(),
      payload[:],
      keep_alive=false,
    )
  }
}

///|
/// Replay policy before bulk route data. A failed write stops this pass. A
/// later pass takes a fresh snapshot, never reusing a partially sent frame.
async fn WorkerRuntime::replay_sibling_state(
  self : WorkerRuntime,
  slot : Byte,
  addr : String,
) -> Bool {
  let send = async fn(op : Byte, data : Bytes) -> Bool {
    guard self.lookup_sibling_addr(slot) == Some(addr) else { return false }
    guard encode_l2_ctrl_frame(op, self.cfg.worker_slot.to_uint(), data[:])
      is Some(frame) else {
      return false
    }
    self.write_l2_ctrl_frames(addr, frame)
  }
  if self.cfg.worker_slot == b'\x00' {
    for (uid, min_gen) in self.auth.export_subject_revocations() {
      let ub = @cluster.string_to_utf8_bytes(uid)
      let rb = Buffer(capacity=8 + ub.length())
      let gu = min_gen.reinterpret_as_uint64()
      for k = 7; k >= 0; k = k - 1 {
        rb.write_byte(((gu >> (k * 8)) & 0xFFUL).to_byte())
      }
      rb.write_bytesview(ub[:])
      guard send(@cascade.loop_op_auth_revoke, rb.to_bytes()) else {
        return false
      }
    }
    for muted_tr in self.relay.export_muted_tracks() {
      if (Some(@cascade.encode_track_name_body(muted_tr)) catch { _ => None })
        is Some(tb) {
        let mb = Buffer(capacity=1 + tb.length())
        mb.write_byte(b'\x01')
        mb.write_bytesview(tb[:])
        guard send(@cascade.loop_op_track_mute, mb.to_bytes()) else {
          return false
        }
      }
    }
  }
  for ns in self.local_published_ns.values().to_array() {
    if self.local_published_ns.contains(lease_key(ns)) &&
      encode_ns_body(ns) is Some(nb) {
      guard send(@cascade.loop_op_pub_ns, nb) else { return false }
    }
  }
  for line in self.snapshot_local_room_syncs() {
    guard send(@cascade.loop_op_room_sync, line) else { return false }
  }
  for line in self.snapshot_live_room_ids() {
    guard send(@cascade.loop_op_room_sync, line) else { return false }
  }
  true
}

///|
/// One pending address per worker. Rotate failed attempts to the back and
/// skip peers in backoff so an offline sibling cannot starve healthy ones.
async fn WorkerRuntime::resync_one_sibling(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
) -> Unit {
  let mut ready : (Byte, String)? = None
  for slot, addr in self.pending_sibling_resync {
    if self.l2_ctrl_locks.get(addr) is Some(link) &&
      link.clock.now_us() < link.retry_us {
      continue
    }
    ready = Some((slot, addr))
    break
  }
  guard ready is Some((slot, addr)) else { return }
  self.pending_sibling_resync.remove(slot)
  let sent = self.replay_sibling_state(slot, addr)
  // Registration may have changed while the writer was suspended.
  if self.lookup_sibling_addr(slot) != Some(addr) {
    return
  }
  if !sent {
    self.pending_sibling_resync[slot] = addr
  } else if self.cfg.worker_slot == b'\x00' && slot.to_int() < self.cfg.workers {
    self.refresh_route_mirror(
      ctx,
      (ctx.clock.now_us() / 1000L).reinterpret_as_uint64(),
      target=addr,
    )
  }
}
