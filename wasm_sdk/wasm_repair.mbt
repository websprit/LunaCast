///|
/// Separate export to keep the original four-argument pause ABI stable.
#export_name("lunacast_client_request_group")
pub fn lunacast_client_request_group(
  handle : Int32,
  stream_id : Int64,
  requested_group : Int64,
) -> Int32 {
  guard get_client(handle) is Some(cli) else { return 0 }
  if cli.update_subscription_pause(
      stream_id.reinterpret_as_uint64(),
      false,
      request_keyframe=true,
      requested_group=requested_group.reinterpret_as_uint64(),
    ) {
    1
  } else {
    0
  }
}

///|
/// Stage a FullTrackName exactly as for SUBSCRIBE. The returned ID belongs
/// to the local FETCH request, independent of the live subscription.
#export_name("lunacast_client_request_repair")
pub fn lunacast_client_request_repair(
  handle : Int32,
  group_id : Int64,
  object_id : Int64,
) -> Int64 {
  let raw = take_in_bytes()
  guard get_client(handle) is Some(cli) else { return -1L }
  guard decode_track_name_le(raw[:]) is Some(track) else { return -1L }
  match
    cli.request_repair(
      track,
      group_id.reinterpret_as_uint64(),
      object_id.reinterpret_as_uint64(),
    ) {
    Some(sid) => sid.reinterpret_as_int64()
    None => -1L
  }
}

///|
#export_name("lunacast_client_cancel_repair")
pub fn lunacast_client_cancel_repair(
  handle : Int32,
  stream_id : Int64,
) -> Int32 {
  guard get_client(handle) is Some(cli) else { return 0 }
  if cli.cancel_repair(stream_id.reinterpret_as_uint64()) {
    1
  } else {
    0
  }
}

///|
/// Stage the original ciphertext, or an empty buffer for a cache miss.
#export_name("lunacast_client_respond_repair")
pub fn lunacast_client_respond_repair(
  handle : Int32,
  stream_id : Int64,
  timestamp_us : Int64,
) -> Int32 {
  let data = take_in_bytes()
  guard get_client(handle) is Some(cli) else { return 0 }
  if cli.respond_repair(
      stream_id.reinterpret_as_uint64(),
      timestamp_us.reinterpret_as_uint64(),
      data[:],
    ) {
    1
  } else {
    0
  }
}
