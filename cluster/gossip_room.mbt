///|
/// A direct peer's opaque publisher snapshot, after the ordinary Gossip
/// authentication, replay, clock and incarnation checks. Never re-broadcast.
pub struct GossipRoomSnapshot {
  node_id : UInt16
  node_epoch : UInt64
  seq : UInt64
  payload : Bytes
}

///|
pub async fn StaticGossipDirectory::broadcast_room_snapshot(
  self : StaticGossipDirectory,
  node_epoch : UInt64,
  payload : Bytes,
) -> Unit {
  if self.room_inbox is None ||
    node_epoch == 0UL ||
    payload.is_empty() ||
    payload.length() > gossip_max_body_bytes - 8 {
    return
  }
  let buf = Buffer(capacity=payload.length() + 8)
  write_u64_be(buf, node_epoch)
  buf.write_bytesview(payload[:])
  if self.seal_packet(gossip_op_room_snapshot, buf.to_bytes()[:]) is Some(pkt) {
    self.broadcast_packet(pkt)
  }
}

///|
pub fn StaticGossipDirectory::take_room_snapshots(
  self : StaticGossipDirectory,
) -> Array[GossipRoomSnapshot] {
  guard self.room_inbox is Some(inbox) else { return [] }
  let batch = inbox.copy()
  inbox.clear()
  batch
}
