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
