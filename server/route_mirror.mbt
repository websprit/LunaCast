///|
/// Worker zero mirrors the directory into stand-alone sibling stores. Lease
/// renewals carry no topology delta, so refresh the TTL even in a quiet room.
/// On a sibling restart, send the same snapshot directly to its new address.
async fn WorkerRuntime::refresh_route_mirror(
  self : WorkerRuntime,
  ctx : WorkerRunCtx,
  now_ms : UInt64,
  target? : String,
) -> Unit {
  let destinations : Array[String] = []
  for (slot, addr) in self.sibling_loops {
    if slot != self.cfg.worker_slot &&
      slot.to_int() < self.cfg.workers &&
      !addr.is_empty() &&
      (target is None || target == Some(addr)) {
      destinations.push(addr)
    }
  }
  if destinations.is_empty() {
    return
  }
  let nodes = ctx.dir.healthy_nodes(now_ms~)
  let routes = ctx.dir.healthy_routes(exclude_node=self.cfg.node_id, now_ms~)
  // Preserve the existing L2 protocol. Group complete frames into bounded TCP
  // writes and retry a failed sibling on the next snapshot, not on every route.
  let batch = Buffer()
  let flush = async fn() -> Unit {
    if batch.length() == 0 {
      return
    }
    let frames = batch.to_bytes()
    batch.reset()
    let mut i = 0
    while i < destinations.length() {
      if self.write_l2_ctrl_frames(destinations[i], frames) {
        i += 1
      } else {
        ignore(destinations.remove(i))
      }
    }
  }
  let append = async fn(op : Byte, raw : Bytes) -> Unit {
    if encode_l2_ctrl_frame(op, 0U, raw[:]) is Some(frame) {
      if batch.length() + frame.length() > 65_536 {
        flush()
      }
      batch.write_bytesview(frame[:])
    }
  }
  for nd in nodes {
    if destinations.is_empty() {
      return
    }
    if nd.node_id != self.cfg.node_id &&
      (Some(@cluster.encode_node_record(nd)) catch { _ => None }) is Some(raw) {
      append(@cascade.loop_op_dir_node_upsert, raw)
    }
  }
  for rt in routes {
    if destinations.is_empty() {
      return
    }
    if (Some(@cluster.encode_route_origin(rt)) catch { _ => None }) is Some(raw) {
      append(@cascade.loop_op_dir_route_upsert, raw)
    }
  }
  flush()
}
