///|
/// Fetch one metadata track to completion before issuing the next FETCH.
/// A missing catalog can be an older replay publisher. A timeout is fatal
/// since a late data stream could otherwise be mistaken for the next reply.
async fn fetch_metadata(
  cli : @client.MoqtClient,
  ns : @wire.TrackNamespace,
  name : String,
  timeout_ms : Int32,
) -> @client.ReceivedObject? {
  let before_fin = cli.fetch_finished_count()
  // Metadata tracks need their latest snapshot, irrespective of the first
  // group number assigned by the publisher.
  guard cli.send_fetch({ track_ns: ns, name: @utf8.encode(name[:]), }, [])
    is Some(_) else {
    raise Failure::Failure("failed sending FETCH for \{name}")
  }
  let mut latest = None
  for _ in 0..<(timeout_ms / 10 + 20) {
    cli.pump_once(wait_ms=10)
    for obj in cli.take_received_objects() {
      latest = Some(obj)
    }
    if cli.last_req_error() is Some(_) {
      return None
    }
    if cli.fetch_finished_count() != before_fin {
      return latest
    }
  }
  raise Failure::Failure("FETCH timed out for \{name}")
}

///|
fn catalog_timeline(cat : @msf.MsfCatalog, media : String) -> String? {
  for t in cat.tracks() {
    if t.get_string("packaging") == Some("mediatimeline") &&
      t.fields().get("depends") is Some(Array(deps)) &&
      deps.any(dep => dep is String(n) && n == media) {
      return t.get_string("name")
    }
  }
  None
}

///|
async fn seek_media_group(
  cli : @client.MoqtClient,
  track : @wire.FullTrackName,
  opts : CliOpts,
  target_ms : Int64,
) -> UInt64 {
  let ns = track.track_ns
  let mut name = opts.timeline_track
  if name.is_empty() {
    name = "mediatimeline"
    if fetch_metadata(cli, ns, "catalog", opts.timeout_ms) is Some(obj) {
      let compression = @msf.compression_from_properties(obj.properties[:])
      if @msf.decode_catalog_bytes(obj.payload[:], compression~)
        is Independent(cat) {
        name = catalog_timeline(cat, opts.track).unwrap_or(name)
      }
    }
  }
  guard fetch_metadata(cli, ns, name, opts.timeout_ms) is Some(obj) else {
    raise Failure::Failure("no timeline available for \{opts.track} on \{name}")
  }
  let compression = @msf.compression_from_properties(obj.properties[:])
  let timeline = @msf.decode_media_timeline_bytes(obj.payload[:], compression~)
  match timeline.seek_by_media_time_ms(target_ms) {
    Some(entry) => entry.group_id
    None => 0UL
  }
}
