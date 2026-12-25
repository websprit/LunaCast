///|
/// Streaming Subgroup Writer & Barge-In `RESET_STREAM` Primitives (`client/subgroup_stream.mbt`):
/// Allows AI Voice/Multimodal Agents (and low-latency live encoders) to stream multiple sequential
/// objects onto one open QUIC Subgroup stream and immediately abort in-flight speech/generation
/// via `RESET_STREAM(CANCELLED = 0x0)` when human barge-in occurs.

///|
#derive(Eq, Debug)
pub(all) struct ReceivedSubgroupReset {
  track : @wire.FullTrackName?
  track_alias : UInt64
  group_id : UInt64
  subgroup_id : UInt64
  code : UInt64
}

///|
let max_client_tx_subgroups : Int32 = 256

///|
priv struct OpenTxSubgroup {
  writer : @wire.SubgroupWriter
}

///|
/// Open a multi-object unidirectional MOQT Subgroup stream and transmit its `SUBGROUP_HEADER`.
/// Returns the QUIC unidirectional `stream_id`.
pub fn MoqtClient::open_subgroup_stream(
  self : MoqtClient,
  track_alias : UInt64,
  group_id : UInt64,
  subgroup_id~ : UInt64 = 0UL,
  priority~ : Byte = b'\x80',
  has_properties~ : Bool = true,
  end_of_group~ : Bool = false,
) -> UInt64 {
  if self.tx_subgroups.length() >= max_client_tx_subgroups {
    let mut oldest_sid : UInt64? = None
    for entry in self.tx_subgroups {
      match oldest_sid {
        None => oldest_sid = Some(entry.0)
        Some(prev) if entry.0 < prev => oldest_sid = Some(entry.0)
        _ => ()
      }
    }
    if oldest_sid is Some(evict) {
      self.tx_subgroups.remove(evict)
      self.quic.sender.abandon(evict, @wire.reset_cancelled)
    }
  }
  let sid = self.open_publication_stream(track_alias)
  let sg_mode : @wire.SubgroupIdMode = if subgroup_id == 0UL {
    @wire.Zero
  } else {
    @wire.Explicit
  }
  let hdr : @wire.SubgroupHeader = {
    has_properties,
    subgroup_id_mode: sg_mode,
    end_of_group,
    default_priority: false,
    first_object: true,
    track_alias,
    group_id,
    subgroup_id,
    priority,
  }
  let buf = Buffer(capacity=24)
  @wire.encode_subgroup_header(buf, hdr)
  let writer = @wire.SubgroupWriter::new(hdr)
  self.tx_subgroups[sid] = { writer, }
  self.quic.write(sid, buf.to_bytes(), fin=false)
  sid
}

///|
/// Write one object onto an open Subgroup stream (`fin=true` closes the Subgroup cleanly after this object).
pub fn MoqtClient::write_subgroup_object(
  self : MoqtClient,
  stream_id : UInt64,
  object_id : UInt64,
  props : BytesView,
  payload : BytesView,
  fin~ : Bool = false,
) -> Bool {
  guard self.tx_subgroups.get(stream_id) is Some(st) else { return false }
  let buf = Buffer(capacity=24 + props.length() + payload.length())
  let ok = try {
    st.writer.write_object(buf, object_id, props, payload)
    true
  } catch {
    _ => false
  }
  if !ok {
    return false
  }
  if fin {
    self.tx_subgroups.remove(stream_id)
  }
  self.quic.write(stream_id, buf.to_bytes(), fin~)
  true
}

///|
/// Gracefully close an open Subgroup stream with QUIC FIN.
pub fn MoqtClient::finish_subgroup_stream(
  self : MoqtClient,
  stream_id : UInt64,
) -> Bool {
  guard self.tx_subgroups.contains(stream_id) else { return false }
  self.tx_subgroups.remove(stream_id)
  self.quic.write(stream_id, b"", fin=true)
  true
}

///|
/// Immediately abort an open Subgroup stream via QUIC `RESET_STREAM` (default `CANCELLED = 0x0`),
/// flushing the reset packet onto the UDP socket immediately for AI Barge-In interruption!
pub async fn MoqtClient::abort_subgroup_stream(
  self : MoqtClient,
  stream_id : UInt64,
  code~ : UInt64 = @wire.reset_cancelled,
) -> Bool {
  guard self.tx_subgroups.contains(stream_id) else { return false }
  self.tx_subgroups.remove(stream_id)
  self.quic.sender.abandon(stream_id, code)
  for pkt in self.quic.poll_out(self.clock.now_us()) {
    self.udp.send(pkt) catch {
      _ => ()
    }
  }
  true
}

///|
/// Drain any received peer Subgroup `RESET_STREAM` notifications.
pub fn MoqtClient::take_subgroup_resets(
  self : MoqtClient,
) -> Array[ReceivedSubgroupReset] {
  if self.subgroup_resets.is_empty() {
    return []
  }
  let out = self.subgroup_resets.copy()
  self.subgroup_resets.clear()
  out
}

///|
/// Sequence span from the oldest unacknowledged one-shot unidirectional
/// write through the newest opened stream, including holes. Intended for
/// publishers sending a complete subgroup per write. The cursor advances
/// past drained streams permanently, so it ignores later writes to them.
/// This measures local backlog independently of the peer's MAX_STREAMS.
pub fn MoqtClient::pending_uni_span(self : MoqtClient) -> UInt64 {
  while self.first_pending_uni < self.quic.next_uni {
    let sid = self.first_pending_uni * 4UL + 2UL
    if self.ctrl_sid != Some(sid) && self.quic.buffered(sid) > 0UL {
      break
    }
    self.first_pending_uni += 1UL
  }
  self.quic.next_uni - self.first_pending_uni
}

///|
priv struct PublicationStreams {
  request_sid : UInt64
  mut opened : UInt64
}

///|
/// Count streams, including empty and aborted subgroups. Multiple objects
/// on an existing stream never increment the subscription's stream count.
fn MoqtClient::open_publication_stream(
  self : MoqtClient,
  track_alias : UInt64,
) -> UInt64 {
  let sid = self.quic.open_uni()
  if self.publications.get(track_alias) is Some(p) {
    p.opened += 1UL
  }
  sid
}

///|
fn MoqtClient::publication_stream_count(
  self : MoqtClient,
  sid : UInt64,
) -> UInt64 {
  for _, p in self.publications {
    if p.request_sid == sid {
      return p.opened
    }
  }
  // draft-23 §9.9 reserves this value for an unknown stream count.
  0xFFFF_FFFF_FFFF_FFFFUL
}

///|
fn MoqtClient::forget_publication(self : MoqtClient, sid : UInt64) -> Unit {
  for track_alias, p in self.publications {
    if p.request_sid == sid {
      self.publications.remove(track_alias)
      return
    }
  }
}
