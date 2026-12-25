///|
priv struct SubscriptionOrder {
  pending : Array[@client.ReceivedObject]
  mut last_emitted : (UInt64, UInt64)?
}

///|
fn SubscriptionOrder::new() -> SubscriptionOrder {
  { pending: [], last_emitted: None, }
}

///|
/// None selects immediate output. Independent QUIC
/// streams can finish in different receive batches, so keep the newest objects
/// until the capture completes or the reorder window needs to advance.
fn SubscriptionOrder::take(
  self : SubscriptionOrder,
  batch : Array[@client.ReceivedObject],
  remaining~ : Int32?,
  finished~ : Bool = false,
) -> Array[@client.ReceivedObject] raise {
  if batch.is_empty() && !finished {
    return batch
  }
  if !self.pending.is_empty() {
    batch.append(self.pending)
    self.pending.clear()
  }
  batch.sort_by_key(obj => (obj.group_id, obj.object_id))
  guard remaining is Some(limit) else { return batch }
  if limit <= 0 {
    return []
  }
  if batch.is_empty() {
    return batch
  }
  if self.last_emitted is Some(last) &&
    (batch[0].group_id, batch[0].object_id) < last {
    raise Failure::Failure(
      "file capture received an object older than the reorder window",
    )
  }
  if batch.length() >= limit {
    batch.truncate(limit)
  } else if !finished {
    // Bound retained payloads and metadata independently of --max-objects.
    let mut free = 8 * 1024 * 1024
    let mut start = batch.length()
    while start > 0 && batch.length() - start < 32 {
      let obj = batch[start - 1]
      if obj.payload.length() > free {
        break
      }
      free -= obj.payload.length()
      if obj.properties.length() > free {
        break
      }
      free -= obj.properties.length()
      start -= 1
    }
    self.pending.append(batch[start:])
    batch.truncate(start)
  }
  if batch.last() is Some(obj) {
    self.last_emitted = Some((obj.group_id, obj.object_id))
  }
  batch
}
