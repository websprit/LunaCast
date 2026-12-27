///|
priv struct SubscriptionOrder {
  sequence : Bool
  pending : Array[@client.ReceivedObject]
  mut last_emitted : (UInt64, UInt64)?
}

///|
fn SubscriptionOrder::new(sequence~ : Bool = false) -> SubscriptionOrder {
  { sequence, pending: [], last_emitted: None, }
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
  if self.sequence {
    return self.take_sequence(batch, limit, finished)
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

///|
/// This private property describes the CLI's line, raw and len32 Data layout.
/// External publishers may number groups arbitrarily. Only opt-in tracks
/// can distinguish a missing prefix from a valid late join by numbering.
let cli_data_sequence : @wire.KeyValuePair = BytesPair(
  0x3C03UL, b"lunacast/groups/1",
)

///|
fn CliOpts::publication_props(self : CliOpts) -> Array[@wire.KeyValuePair] {
  if self.media_kind != @client.Data {
    return []
  }
  let props : Array[@wire.KeyValuePair] = [
    IntPair(@wire.prop_max_cache_duration, self.data_replay_ms),
    @wire.lunacast_data_track,
  ]
  if self.framing != @client.AnnexB {
    props.push(cli_data_sequence)
  }
  props
}

///|
/// Emit only the contiguous prefix. The remaining budget is independent
/// of the requested file size and cannot be defeated by an oversized frame.
fn SubscriptionOrder::take_sequence(
  self : SubscriptionOrder,
  batch : Array[@client.ReceivedObject],
  limit : Int32,
  finished : Bool,
) -> Array[@client.ReceivedObject] raise {
  let mut next = match self.last_emitted {
    None => 1UL
    Some((group, _)) => group + 1UL
  }
  let mut end = 0
  while end < batch.length() && end < limit {
    let obj = batch[end]
    if obj.group_id < next || obj.object_id != 0UL || obj.subgroup_id != 0UL {
      raise Failure::Failure(
        "incomplete file capture: invalid data sequence at group \{next}",
      )
    }
    if obj.group_id != next {
      break
    }
    end += 1
    next += 1UL
  }
  if end < limit && end < batch.length() {
    let mut free = 8 * 1024 * 1024
    let mut overflow = batch.length() - end > 32
    for obj in batch[end:] {
      if overflow ||
        obj.payload.length() > free ||
        obj.properties.length() > free - obj.payload.length() {
        overflow = true
        break
      }
      free -= obj.payload.length() + obj.properties.length()
    }
    if finished || overflow {
      raise Failure::Failure(
        "incomplete file capture: missing data group \{next}",
      )
    }
    self.pending.append(batch[end:])
  }
  batch.truncate(end)
  if end > 0 {
    self.last_emitted = Some((next - 1UL, 0UL))
  }
  batch
}
