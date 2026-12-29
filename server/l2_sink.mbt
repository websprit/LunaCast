///|
/// One writer drains each L2 subscription. The wakeup carries no payload, so
/// backpressure can discard an older complete object without reordering FIN,
/// RESET or any piece of a streaming object.
priv struct SiblingSubSink {
  peer_slot : Byte
  track_slot : UInt32
  pending : @deque.Deque[SiblingBatch]
  wake : @async.Queue[Unit]
  // Same (group, subgroup) key as LoopRxStreamTracker. Store no payload here.
  inflight : Map[(UInt64, UInt64), (UInt64, Int32)]
  mut queued_frames : Int32
  mut active : Bool
  mut final_status : UInt64?
}

///|
priv struct SiblingBatch {
  frames : Array[Bytes]
  evictable : Bool
}

///|
fn SiblingSubSink::new(peer_slot : Byte, track_slot : UInt32) -> SiblingSubSink {
  {
    peer_slot,
    track_slot,
    pending: @deque.Deque([]),
    wake: @async.Queue(kind=Blocking(1)),
    inflight: Map([]),
    queued_frames: 0,
    active: true,
    final_status: None,
  }
}

///|
/// Charge the budget per wire frame. All slices produced in one encoder
/// call stay together. An object spanning several calls is never evictable.
fn SiblingSubSink::enqueue_batch(
  self : SiblingSubSink,
  frames : Array[Bytes],
  limit : Int32,
  evict~ : Bool,
  evictable~ : Bool = false,
) -> Bool {
  let count = frames.length()
  if count == 0 || count > limit {
    return false
  }
  let needed = self.queued_frames + count - limit
  if needed > 0 {
    guard evict else { return false }
    // Preflight the whole admission before removing any older objects.
    let mut available = 0
    for batch in self.pending {
      if batch.evictable {
        available += batch.frames.length()
        if available >= needed {
          break
        }
      }
    }
    if available < needed {
      return false
    }
    let mut idx = 0
    while self.queued_frames + count > limit {
      if self.pending[idx].evictable {
        let old = self.pending.remove(idx)
        self.queued_frames -= old.frames.length()
      } else {
        idx += 1
      }
    }
  }
  let notify = self.pending.is_empty()
  self.pending.push_back({ frames, evictable, })
  self.queued_frames += count
  if notify {
    ignore(self.wake.try_put(()) catch { _ => false })
  }
  true
}

///|
fn SiblingSubSink::pop_batch(self : SiblingSubSink) -> Array[Bytes]? {
  guard self.pending.pop_front() is Some(batch) else { return None }
  self.queued_frames -= batch.frames.length()
  if self.pending.is_empty() {
    ignore(self.wake.try_get() catch { _ => None })
  }
  Some(batch.frames)
}

///|
async fn SiblingSubSink::next_batch(self : SiblingSubSink) -> Array[Bytes]? {
  if self.pending.is_empty() {
    ignore(queue_get_timeout(self.wake, 250))
  }
  self.pop_batch()
}

///|
fn enqueue_sink_ctrl_frame(sink : SiblingSubSink, frame : Bytes) -> Unit {
  if sink.enqueue_batch([frame], internal_queue_cap, evict=true) {
    return
  }
  // A lost RESET or FIN would desynchronize the receiver. Signal the
  // overloaded pull directly, leaving other subscribers untouched.
  if sink.active {
    sink.active = false
    sink.final_status = Some(@wire.pub_done_too_far_behind)
  }
  sink.pending.clear()
  sink.inflight.clear()
  sink.queued_frames = 0
  ignore(sink.enqueue_batch([b""], internal_queue_cap, evict=false))
}

///|
fn SiblingSubSink::finish(self : SiblingSubSink, status : UInt64) -> Unit {
  if self.active {
    self.active = false
    self.final_status = Some(status)
    enqueue_sink_ctrl_frame(self, b"")
  }
}

///|
/// A continuation is eligible only when this sink accepted the preceding
/// bytes. Late subscribers and reset streams can resume at the next object.
fn SiblingSubSink::push_object(
  self : SiblingSubSink,
  obj : @relay.FastObjectRef,
  vital : Bool,
) -> Bool {
  let first = obj.is_first_piece()
  let last = obj.is_last_piece()
  let key = (obj.group_id, obj.subgroup_id)
  if !first {
    guard self.inflight.get(key) is Some((id, next)) && id == obj.object_id else {
      return true
    }
    self.inflight.remove(key)
    if next != obj.offset {
      return false
    }
  } else {
    if !self.inflight.is_empty() {
      self.inflight.remove(key)
    }
    // Mirror the receiver's maximum number of open objects.
    if !last && self.inflight.length() >= 1024 {
      return false
    }
  }
  let frames : Array[Bytes] = []
  @cascade.encode_object_to_loop_frames(self.track_slot, obj, frames) catch {
    _ => return false
  }
  if !self.enqueue_batch(
      frames,
      internal_queue_cap - 4,
      evict=vital,
      evictable=first && last,
    ) {
    return false
  }
  if !last {
    self.inflight[key] = (obj.object_id, obj.offset + obj.payload.length())
  }
  true
}
