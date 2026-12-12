///|
let default_client_data_streams : Int32 = 64

///|
let max_client_received_objects : Int32 = 65_536

///|
let max_client_reassembly_bytes : Int32 = 4_194_304

///|
/// Preserve the original per-client payload budget even when QUIC admits
/// more streams. Charge allocated capacity, including unused growth space.
let max_partial_rx_bytes : Int32 = default_client_data_streams *
  max_client_reassembly_bytes

///|
priv struct PartialRxObject {
  properties : Bytes
  mut buf : FixedArray[Byte]
}

///|
fn MoqtClient::clear_partial_rx(self : MoqtClient) -> Unit {
  self.partial_rx.clear()
  self.partial_rx_bytes = 0
}

///|
fn MoqtClient::release_partial_rx(self : MoqtClient, sid : UInt64) -> Unit {
  if self.partial_rx.remove_and_get(sid) is Some(part) {
    self.partial_rx_bytes -= part.buf.length()
  }
}

///|
/// Finish the MOQT reader callback before sending STOP_SENDING. Changing the
/// stream's lane while feeding it would let subsequent callbacks re-open it.
fn MoqtClient::receive_uni(
  self : MoqtClient,
  sid : UInt64,
  data : BytesView,
  fin : Bool,
) -> Unit {
  let mut accepting = true
  self.moqt.on_uni_stream_data(sid, data, fin, ch => {
    if accepting {
      accepting = self.ingest_chunk(sid, ch)
    }
  })
  if fin || !accepting {
    self.release_partial_rx(sid)
  }
  if !fin && !accepting {
    ignore(self.moqt.stop_data_stream(sid, code=@wire.reset_excessive_load))
  }
}

///|
/// ObjectChunk offsets are contiguous within each decoded object. Allocate
/// ordinary media frames once and grow larger frames as their data arrives.
/// Return false only when this stream would exceed the shared payload budget.
fn MoqtClient::ingest_chunk(
  self : MoqtClient,
  stream_id : UInt64,
  ch : @wire.ObjectChunk,
) -> Bool {
  if ch.status != @wire.obj_status_normal {
    return true
  }
  if self.received_objects.length() >= max_client_received_objects {
    self.release_partial_rx(stream_id)
    return true
  }
  let (properties, payload) = if ch.is_first() && ch.is_last() {
    (ch.properties.to_owned(), ch.data.to_owned())
  } else if ch.is_first() {
    if ch.payload_len > max_client_reassembly_bytes {
      return true
    }
    let capacity = if ch.payload_len <= 65_536 {
      ch.payload_len
    } else {
      ch.data.length().max(4096)
    }
    if capacity > max_partial_rx_bytes - self.partial_rx_bytes {
      return false
    }
    let buf = FixedArray::make(capacity, b'\x00')
    buf.blit_from_bytesview(0, ch.data)
    self.partial_rx[stream_id] = { properties: ch.properties.to_owned(), buf, }
    self.partial_rx_bytes += capacity
    return true
  } else {
    guard self.partial_rx.get(stream_id) is Some(part) else { return true }
    let required = ch.offset + ch.data.length()
    let previous = part.buf.length()
    if required > previous {
      let available = max_partial_rx_bytes - self.partial_rx_bytes + previous
      if required > available {
        return false
      }
      let capacity = required
        .max(previous * 2)
        .min(ch.payload_len)
        .min(available)
      part.buf = FixedArray::make_and_blit(
        part.buf,
        allocate_len=capacity,
        init=b'\x00',
        len=ch.offset,
      )
      self.partial_rx_bytes += capacity - previous
    }
    part.buf.blit_from_bytesview(ch.offset, ch.data)
    if !ch.is_last() {
      return true
    }
    self.release_partial_rx(stream_id)
    // SAFETY: the initial capacity and each growth are capped at payload_len.
    // The final chunk fills it exactly. Removal above detaches the only stored
    // reference, and the array is never reused or mutated after this point.
    (part.properties, part.buf.unsafe_reinterpret_as_bytes())
  }
  self.received_objects.push({
    track: self.moqt.rx_track_for_alias(ch.track_alias),
    track_alias: ch.track_alias,
    group_id: ch.group_id,
    subgroup_id: ch.subgroup_id,
    object_id: ch.object_id,
    properties,
    payload,
  })
  true
}
