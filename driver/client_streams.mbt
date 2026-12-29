///|
/// Return the peer's stream credit on native QUIC clients. Unlike the
/// server's Session::release, Streams::release only updates local accounting.
/// Queue the absolute limit when moonquic reports a window update is due.
pub fn release_client_stream(client : @conn.Client, id : UInt64) -> Unit {
  client.streams.release(id)
  let bidi = (id & 2UL) == 0UL
  if client.streams.max_streams(bidi~) is Some(max) {
    client.sender.queue_control(@frame.MaxStreams(bidi~, max~))
  }
}

///|
/// Retire a server-initiated uni stream before polling the next client event.
/// A later Readable in the same UDP batch may still refer to this ID.
pub fn reset_client_uni_stream(client : @conn.Client, id : UInt64) -> Unit {
  if prepare_uni_reset(client.streams, client.sender, id) {
    release_client_stream(client, id)
  }
}

///|
/// A RESET_STREAM may be the first frame, even before the MOQT header.
/// Only process peer-initiated unidirectional streams. Bidirectional
/// streams can still have a live send side and need the normal teardown.
fn prepare_uni_reset(
  streams : @stream.Streams,
  sender : @conn.Sender,
  id : UInt64,
) -> Bool {
  guard !@stream.is_bidi(id) && !@stream.is_local(id, server=streams.server) else {
    return false
  }
  if !streams.contains(id) {
    // accept checks MAX_STREAMS and ignores already released IDs.
    streams.accept(id, 0UL, b"", fin=false) catch {
      _ => return false
    }
    guard streams.contains(id) else { return false }
  }
  let unread = unread_span(streams, id)
  if unread > 0UL {
    let credit = if streams.server {
      uncredited_span(streams, id, unread)
    } else {
      // Client::Reset omits the final offset. Refund only the span
      // charged by received STREAM frames, including any gaps.
      unread
    }
    streams.connection.consume(credit)
  }
  if streams.max_data() is Some(max) {
    sender.queue_control(@frame.MaxData(max))
  }
  true
}

///|
fn unread_span(streams : @stream.Streams, id : UInt64) -> UInt64 {
  let w = streams.window(id)
  if w.received > w.consumed() {
    w.received - w.consumed()
  } else {
    0UL
  }
}

///|
/// Server sessions already consume the final size on RESET for known
/// streams, including gaps. If STREAM followed a reset on an unknown ID
/// in this batch, the new bytes have not been credited. Reserve every
/// other stream's unread span before returning any connection credit.
fn uncredited_span(
  streams : @stream.Streams,
  id : UInt64,
  unread : UInt64,
) -> UInt64 {
  let mut reserved = streams.connection.consumed()
  for other in streams.streams.keys() {
    if reserved >= streams.charged {
      return 0UL
    }
    if other != id {
      reserved += unread_span(streams, other)
    }
  }
  if streams.charged > reserved {
    (streams.charged - reserved).min(unread)
  } else {
    0UL
  }
}
