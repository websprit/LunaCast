///|
/// Sans-I/O MOQT control-plane codec for `draft-ietf-moq-transport-23`.
///
/// Wire rules implemented here (section numbers refer to draft-23):
/// - Control message framing: `Message Type (vi64) + Message Length (vi64) + Body` (§9).
/// - Key-Value-Pairs: ascending `Delta Type`, even type => vi64 value, odd type => length-prefixed
///   bytes of at most 65535 bytes (§8.3). Used for Setup Options, Track Properties, Object
///   Properties and Error Details.
/// - Message Parameters are NOT Key-Value-Pairs: `Type Delta + Value`, where the value encoding is
///   defined per parameter type (§9.19, §16.7). Unknown parameters close the session with
///   `INVALID_PARAMETER`.
/// - Track Namespace: 0..32 non-empty fields; Full Track Name <= 4096 bytes; Track Name non-empty
///   (§2.4.1, §8.7).
/// - Encoders validate every input and raise `WireError` instead of truncating or clamping.

///|
/// Session termination error codes (§12.2, §16.12.1).
pub let err_no_error : UInt64 = 0x0UL

///|
pub let err_internal_error : UInt64 = 0x1UL

///|
pub let err_unauthorized : UInt64 = 0x2UL

///|
pub let err_protocol_violation : UInt64 = 0x3UL

///|
pub let err_invalid_request_id : UInt64 = 0x4UL

///|
pub let err_duplicate_track_alias : UInt64 = 0x5UL

///|
pub let err_malformed_key_value : UInt64 = 0x6UL

///|
pub let err_invalid_path : UInt64 = 0x8UL

///|
pub let err_malformed_path : UInt64 = 0x9UL

///|
pub let err_goaway_timeout : UInt64 = 0x10UL

///|
pub let err_control_message_timeout : UInt64 = 0x11UL

///|
pub let err_data_stream_timeout : UInt64 = 0x12UL

///|
pub let err_invalid_authority : UInt64 = 0x19UL

///|
pub let err_malformed_authority : UInt64 = 0x1AUL

///|
pub let err_too_many_request_updates : UInt64 = 0x1BUL

///|
pub let err_invalid_stream_header : UInt64 = 0x200UL

///|
pub let err_malformed_object : UInt64 = 0x201UL

///|
pub let err_invalid_object_status : UInt64 = 0x202UL

///|
pub let err_truncated_object : UInt64 = 0x203UL

///|
pub let err_malformed_message : UInt64 = 0x300UL

///|
pub let err_invalid_field : UInt64 = 0x301UL

///|
pub let err_invalid_track_namespace : UInt64 = 0x302UL

///|
pub let err_unexpected_message : UInt64 = 0x303UL

///|
pub let err_role_violation : UInt64 = 0x304UL

///|
pub let err_invalid_parameter : UInt64 = 0x305UL

///|
pub let err_closed_control_stream : UInt64 = 0x306UL

///|
pub let err_delta_encoding_overflow : UInt64 = 0x400UL

///|
pub let err_field_length_exceeded : UInt64 = 0x401UL

///|
/// Control message types (§9, Table 5).
pub let msg_request_update : UInt64 = 0x2UL

///|
pub let msg_subscribe : UInt64 = 0x3UL

///|
pub let msg_subscribe_ok : UInt64 = 0x4UL

///|
pub let msg_request_error : UInt64 = 0x5UL

///|
pub let msg_publish_namespace : UInt64 = 0x6UL

///|
pub let msg_request_ok : UInt64 = 0x7UL

///|
pub let msg_namespace : UInt64 = 0x8UL

///|
pub let msg_publish_done : UInt64 = 0xBUL

///|
pub let msg_track_status : UInt64 = 0xDUL

///|
pub let msg_namespace_done : UInt64 = 0xEUL

///|
pub let msg_publish_skipped : UInt64 = 0xFUL

///|
pub let msg_goaway : UInt64 = 0x10UL

///|
pub let msg_fetch : UInt64 = 0x16UL

///|
pub let msg_publish : UInt64 = 0x1DUL

///|
pub let msg_publish_state_notify : UInt64 = 0x22UL

///|
pub let msg_subscribe_namespace : UInt64 = 0x50UL

///|
pub let msg_subscribe_tracks : UInt64 = 0x51UL

///|
pub let msg_setup : UInt64 = 0x2F00UL

///|
/// Setup Option types (§16.4).
pub let setup_opt_path : UInt64 = 0x01UL

///|
pub let setup_opt_authorization_token : UInt64 = 0x03UL

///|
pub let setup_opt_max_auth_token_cache_size : UInt64 = 0x04UL

///|
pub let setup_opt_authority : UInt64 = 0x05UL

///|
pub let setup_opt_max_filter_ranges : UInt64 = 0x06UL

///|
pub let setup_opt_moqt_implementation : UInt64 = 0x07UL

///|
pub let setup_opt_max_request_updates : UInt64 = 0x08UL

///|
pub let setup_opt_max_control_message_size : UInt64 = 0x09UL

///|
/// Message Parameter types (§16.7).
pub let param_object_delivery_timeout : UInt64 = 0x02UL

///|
pub let param_authorization_token : UInt64 = 0x03UL

///|
pub let param_rendezvous_timeout : UInt64 = 0x04UL

///|
pub let param_subgroup_delivery_timeout : UInt64 = 0x06UL

///|
pub let param_expires : UInt64 = 0x08UL

///|
pub let param_largest_object : UInt64 = 0x09UL

///|
pub let param_fill_timeout : UInt64 = 0x0AUL

///|
pub let param_paused : UInt64 = 0x11UL

///|
pub let param_subscriber_priority : UInt64 = 0x20UL

///|
pub let param_location_filter : UInt64 = 0x21UL

///|
pub let param_group_order : UInt64 = 0x22UL

///|
pub let param_fill_parameters : UInt64 = 0x23UL

///|
pub let param_subgroup_filter : UInt64 = 0x25UL

///|
pub let param_objectid_filter : UInt64 = 0x26UL

///|
pub let param_priority_filter : UInt64 = 0x27UL

///|
pub let param_object_property_filter : UInt64 = 0x28UL

///|
pub let param_track_property_filter : UInt64 = 0x29UL

///|
pub let param_new_group_request : UInt64 = 0x32UL

///|
pub let param_track_namespace_prefix : UInt64 = 0x34UL

///|
pub let param_include_properties : UInt64 = 0x35UL

///|
pub let param_subscribe_tracks_id : UInt64 = 0x36UL

///|
/// REQUEST_ERROR codes (§16.12.2, Table 21).
pub let req_err_internal_error : UInt64 = 0x0UL

///|
pub let req_err_unauthorized : UInt64 = 0x1UL

///|
pub let req_err_timeout : UInt64 = 0x2UL

///|
pub let req_err_not_supported : UInt64 = 0x3UL

///|
pub let req_err_malformed_auth_token : UInt64 = 0x4UL

///|
pub let req_err_expired_auth_token : UInt64 = 0x5UL

///|
pub let req_err_going_away : UInt64 = 0x6UL

///|
pub let req_err_excessive_load : UInt64 = 0x9UL

///|
pub let req_err_unavailable : UInt64 = 0xAUL

///|
pub let req_err_does_not_exist : UInt64 = 0x10UL

///|
pub let req_err_invalid_range : UInt64 = 0x11UL

///|
pub let req_err_malformed_track : UInt64 = 0x12UL

///|
pub let req_err_uninterested : UInt64 = 0x20UL

///|
pub let req_err_namespace_too_large : UInt64 = 0x31UL

///|
pub let req_err_unsupported_extension : UInt64 = 0x33UL

///|
pub let req_err_redirect : UInt64 = 0x34UL

///|
pub let req_err_conflicting_filters : UInt64 = 0x35UL

///|
pub let req_err_invalid_filter : UInt64 = 0x36UL

///|
/// PUBLISH_DONE status codes (§16.12.3, Table 22).
pub let pub_done_internal_error : UInt64 = 0x0UL

///|
pub let pub_done_unauthorized : UInt64 = 0x1UL

///|
pub let pub_done_track_ended : UInt64 = 0x2UL

///|
pub let pub_done_going_away : UInt64 = 0x4UL

///|
pub let pub_done_too_far_behind : UInt64 = 0x5UL

///|
pub let pub_done_expired : UInt64 = 0x6UL

///|
pub let pub_done_expired_auth_token : UInt64 = 0x7UL

///|
pub let pub_done_update_failed : UInt64 = 0x8UL

///|
pub let pub_done_excessive_load : UInt64 = 0x9UL

///|
pub let pub_done_malformed_track : UInt64 = 0x12UL

///|
/// Return `true` when `ns` uses the forbidden single-period first tuple `[b"."]` (§2.4.3).
pub fn is_reserved_dot_namespace(ns : TrackNamespace) -> Bool {
  if ns.parts.is_empty() {
    return false
  }
  let first = ns.parts[0]
  first.length() == 1 && first[0] == b'.'
}

///|
/// Stream reset error codes (§16.12.4, Table 23).
pub let reset_internal_error : UInt64 = 0x0UL

///|
pub let reset_cancelled : UInt64 = 0x1UL

///|
pub let reset_delivery_timeout : UInt64 = 0x2UL

///|
pub let reset_session_closed : UInt64 = 0x3UL

///|
pub let reset_going_away : UInt64 = 0x4UL

///|
pub let reset_too_far_behind : UInt64 = 0x5UL

///|
pub let reset_expired_auth_token : UInt64 = 0x7UL

///|
pub let reset_excessive_load : UInt64 = 0x9UL

///|
pub let reset_malformed_track : UInt64 = 0x12UL

///|
/// Location Filter types (§9.19.9, Table 6).
pub let loc_filter_none : UInt64 = 0x0UL

///|
pub let loc_filter_relative_start : UInt64 = 0x1UL

///|
pub let loc_filter_absolute_start : UInt64 = 0x2UL

///|
pub let loc_filter_absolute_group_end : UInt64 = 0x3UL

///|
pub let loc_filter_absolute_range : UInt64 = 0x4UL

///|
pub let loc_filter_next_object : UInt64 = 0x5UL

///|
/// Group Order parameter values (§9.19.8).
pub let group_order_ascending : Byte = b'\x01'

///|
pub let group_order_descending : Byte = b'\x02'

///|
/// Structural limits defined by draft-23 (§8.1 `vi64` spans the full 64-bit unsigned range).
pub let max_varint : UInt64 = 0xFFFF_FFFF_FFFF_FFFFUL

///|
pub let max_namespace_fields : Int32 = 32

///|
pub let max_full_track_name_bytes : Int32 = 4_096

///|
pub let max_kvp_value_bytes : Int32 = 65_535

///|
pub let max_reason_phrase_bytes : Int32 = 1_024

///|
pub let max_goaway_uri_bytes : Int32 = 8_192

///|
/// Default and minimum `MAX_CONTROL_MESSAGE_SIZE` (§9.1.8).
pub let default_max_control_message_bytes : Int32 = 65_535

///|
/// Wire-level failure carrying the session termination code to close with.
#derive(Eq, Debug)
pub(all) suberror WireError {
  WireError(UInt64, String)
}

///|
pub fn WireError::code(self : WireError) -> UInt64 {
  let WireError(code, _) = self
  code
}

///|
/// Stack-only `(group, object)` coordinate (§8.2).
#valtype
#derive(Eq, Debug)
pub(all) struct Location {
  group : UInt64
  object : UInt64
}

///|
/// Key-Value-Pair (§8.3): even type => vi64 value; odd type => length-prefixed bytes.
#derive(Eq, Debug)
pub(all) enum KeyValuePair {
  IntPair(UInt64, UInt64)
  BytesPair(UInt64, Bytes)
}

///|
pub fn KeyValuePair::key(self : KeyValuePair) -> UInt64 {
  match self {
    IntPair(k, _) => k
    BytesPair(k, _) => k
  }
}

///|
/// Track Namespace (§8.7): 0..32 fields, each at least one byte.
#derive(Eq, Debug)
pub(all) struct TrackNamespace {
  parts : Array[Bytes]
}

///|
/// Full Track Name = Track Namespace + non-empty Track Name (§2.4.1).
#derive(Eq, Debug)
pub(all) struct FullTrackName {
  track_ns : TrackNamespace
  name : Bytes
}

///|
/// `LOCATION_FILTER` parameter value (§9.19.9). Fields beyond those defined for `filter_type`
/// are ignored on encode and zero on decode.
#derive(Eq, Debug)
pub(all) struct LocationFilter {
  filter_type : UInt64
  start_group : UInt64
  start_object : UInt64
  end_group_delta : UInt64
  end_object : UInt64
}

///|
/// Typed Message Parameter value; the encoding is fixed by the parameter type (§16.7).
#derive(Eq, Debug)
pub(all) enum ParamValue {
  VarInt(UInt64)
  U8(Byte)
  Loc(Location)
  LenBytes(Bytes)
  Namespace(TrackNamespace)
  LocFilter(LocationFilter)
  Nested(Array[MessageParam])
}

///|
#derive(Eq, Debug)
pub(all) struct MessageParam {
  ptype : UInt64
  value : ParamValue
}

///|
/// Decoded control or request-stream message (§9).
#derive(Eq, Debug)
pub(all) enum ControlMsg {
  Setup(Array[KeyValuePair])
  Goaway(new_session_uri~ : Bytes, timeout_ms~ : UInt64)
  Subscribe(
    request_id~ : UInt64,
    track~ : FullTrackName,
    params~ : Array[MessageParam],
  )
  SubscribeOk(
    track_alias~ : UInt64,
    params~ : Array[MessageParam],
    track_properties~ : Array[KeyValuePair],
  )
  PublishStateNotify(params~ : Array[MessageParam])
  Publish(
    request_id~ : UInt64,
    track~ : FullTrackName,
    track_alias~ : UInt64,
    params~ : Array[MessageParam],
    track_properties~ : Array[KeyValuePair],
  )
  PublishDone(status_code~ : UInt64, stream_count~ : UInt64, reason~ : Bytes)
  Fetch(
    request_id~ : UInt64,
    track~ : FullTrackName,
    params~ : Array[MessageParam],
  )
  TrackStatus(
    request_id~ : UInt64,
    track~ : FullTrackName,
    params~ : Array[MessageParam],
  )
  PublishNamespace(
    request_id~ : UInt64,
    prefix~ : TrackNamespace,
    params~ : Array[MessageParam],
  )
  SubscribeNamespace(
    request_id~ : UInt64,
    prefix~ : TrackNamespace,
    params~ : Array[MessageParam],
  )
  SubscribeTracks(
    request_id~ : UInt64,
    prefix~ : TrackNamespace,
    params~ : Array[MessageParam],
  )
  Namespace(suffix~ : TrackNamespace, params~ : Array[MessageParam])
  NamespaceDone(suffix~ : TrackNamespace)
  PublishSkipped(suffix~ : TrackNamespace, name~ : Bytes)
  RequestUpdate(request_id~ : UInt64, params~ : Array[MessageParam])
  RequestOk(
    params~ : Array[MessageParam],
    track_properties~ : Array[KeyValuePair],
  )
  RequestError(
    error_code~ : UInt64,
    retry_interval_ms~ : UInt64,
    reason~ : Bytes,
    details~ : Array[KeyValuePair],
  )
}

///|
/// Wire type of a control message.
pub fn ControlMsg::msg_type(self : ControlMsg) -> UInt64 {
  match self {
    Setup(_) => msg_setup
    Goaway(..) => msg_goaway
    Subscribe(..) => msg_subscribe
    SubscribeOk(..) => msg_subscribe_ok
    PublishStateNotify(..) => msg_publish_state_notify
    Publish(..) => msg_publish
    PublishDone(..) => msg_publish_done
    Fetch(..) => msg_fetch
    TrackStatus(..) => msg_track_status
    PublishNamespace(..) => msg_publish_namespace
    SubscribeNamespace(..) => msg_subscribe_namespace
    SubscribeTracks(..) => msg_subscribe_tracks
    Namespace(..) => msg_namespace
    NamespaceDone(..) => msg_namespace_done
    PublishSkipped(..) => msg_publish_skipped
    RequestUpdate(..) => msg_request_update
    RequestOk(..) => msg_request_ok
    RequestError(..) => msg_request_error
  }
}

///|
/// `Request ID` carried by request messages; `None` for responses and control-only messages.
pub fn ControlMsg::request_id(self : ControlMsg) -> UInt64? {
  match self {
    Subscribe(request_id~, ..)
    | Publish(request_id~, ..)
    | Fetch(request_id~, ..)
    | TrackStatus(request_id~, ..)
    | PublishNamespace(request_id~, ..)
    | SubscribeNamespace(request_id~, ..)
    | SubscribeTracks(request_id~, ..)
    | RequestUpdate(request_id~, ..) => Some(request_id)
    _ => None
  }
}

// ---------------------------------------------------------------------------
// Varint primitives
// ---------------------------------------------------------------------------

///|
/// Write `v` using MOQT `draft-23` §8.1 `vi64` variable-length integer encoding directly into
/// `dst` at `off`, returning the updated offset with zero heap allocations.
pub fn put_varint_into(
  dst : FixedArray[Byte],
  off : Int32,
  v : UInt64,
) -> Int32 {
  if v <= 0x7FUL {
    dst[off] = v.to_byte()
    off + 1
  } else if v <= 0x3FFFUL {
    dst[off] = (0x80UL | (v >> 8)).to_byte()
    dst[off + 1] = v.to_byte()
    off + 2
  } else if v <= 0x1F_FFFFUL {
    dst[off] = (0xC0UL | (v >> 16)).to_byte()
    dst[off + 1] = (v >> 8).to_byte()
    dst[off + 2] = v.to_byte()
    off + 3
  } else if v <= 0x0FFF_FFFFUL {
    dst[off] = (0xE0UL | (v >> 24)).to_byte()
    dst[off + 1] = (v >> 16).to_byte()
    dst[off + 2] = (v >> 8).to_byte()
    dst[off + 3] = v.to_byte()
    off + 4
  } else if v <= 0x07_FFFF_FFFFUL {
    dst[off] = (0xF0UL | (v >> 32)).to_byte()
    dst[off + 1] = (v >> 24).to_byte()
    dst[off + 2] = (v >> 16).to_byte()
    dst[off + 3] = (v >> 8).to_byte()
    dst[off + 4] = v.to_byte()
    off + 5
  } else if v <= 0x03FF_FFFF_FFFFUL {
    dst[off] = (0xF8UL | (v >> 40)).to_byte()
    dst[off + 1] = (v >> 32).to_byte()
    dst[off + 2] = (v >> 24).to_byte()
    dst[off + 3] = (v >> 16).to_byte()
    dst[off + 4] = (v >> 8).to_byte()
    dst[off + 5] = v.to_byte()
    off + 6
  } else if v <= 0x01_FFFF_FFFF_FFFFUL {
    dst[off] = (0xFCUL | (v >> 48)).to_byte()
    dst[off + 1] = (v >> 40).to_byte()
    dst[off + 2] = (v >> 32).to_byte()
    dst[off + 3] = (v >> 24).to_byte()
    dst[off + 4] = (v >> 16).to_byte()
    dst[off + 5] = (v >> 8).to_byte()
    dst[off + 6] = v.to_byte()
    off + 7
  } else if v <= 0x00FF_FFFF_FFFF_FFFFUL {
    dst[off] = b'\xFE'
    dst[off + 1] = (v >> 48).to_byte()
    dst[off + 2] = (v >> 40).to_byte()
    dst[off + 3] = (v >> 32).to_byte()
    dst[off + 4] = (v >> 24).to_byte()
    dst[off + 5] = (v >> 16).to_byte()
    dst[off + 6] = (v >> 8).to_byte()
    dst[off + 7] = v.to_byte()
    off + 8
  } else {
    dst[off] = b'\xFF'
    dst[off + 1] = (v >> 56).to_byte()
    dst[off + 2] = (v >> 48).to_byte()
    dst[off + 3] = (v >> 40).to_byte()
    dst[off + 4] = (v >> 32).to_byte()
    dst[off + 5] = (v >> 24).to_byte()
    dst[off + 6] = (v >> 16).to_byte()
    dst[off + 7] = (v >> 8).to_byte()
    dst[off + 8] = v.to_byte()
    off + 9
  }
}

///|
/// Write `v` using MOQT `draft-23` §8.1 `vi64` variable-length integer encoding (1..9 bytes,
/// leading-ones unary length prefix, full 64-bit unsigned range `0..2^64-1`).
pub fn write_varint(buf : Buffer, v : UInt64) -> Unit {
  if v <= 0x7FUL {
    buf.write_byte(v.to_byte())
  } else if v <= 0x3FFFUL {
    buf.write_byte((0x80UL | (v >> 8)).to_byte())
    buf.write_byte(v.to_byte())
  } else if v <= 0x1F_FFFFUL {
    buf.write_byte((0xC0UL | (v >> 16)).to_byte())
    buf.write_byte((v >> 8).to_byte())
    buf.write_byte(v.to_byte())
  } else if v <= 0x0FFF_FFFFUL {
    buf.write_byte((0xE0UL | (v >> 24)).to_byte())
    buf.write_byte((v >> 16).to_byte())
    buf.write_byte((v >> 8).to_byte())
    buf.write_byte(v.to_byte())
  } else if v <= 0x07_FFFF_FFFFUL {
    buf.write_byte((0xF0UL | (v >> 32)).to_byte())
    buf.write_byte((v >> 24).to_byte())
    buf.write_byte((v >> 16).to_byte())
    buf.write_byte((v >> 8).to_byte())
    buf.write_byte(v.to_byte())
  } else if v <= 0x03FF_FFFF_FFFFUL {
    buf.write_byte((0xF8UL | (v >> 40)).to_byte())
    buf.write_byte((v >> 32).to_byte())
    buf.write_byte((v >> 24).to_byte())
    buf.write_byte((v >> 16).to_byte())
    buf.write_byte((v >> 8).to_byte())
    buf.write_byte(v.to_byte())
  } else if v <= 0x01_FFFF_FFFF_FFFFUL {
    buf.write_byte((0xFCUL | (v >> 48)).to_byte())
    buf.write_byte((v >> 40).to_byte())
    buf.write_byte((v >> 32).to_byte())
    buf.write_byte((v >> 24).to_byte())
    buf.write_byte((v >> 16).to_byte())
    buf.write_byte((v >> 8).to_byte())
    buf.write_byte(v.to_byte())
  } else if v <= 0x00FF_FFFF_FFFF_FFFFUL {
    buf.write_byte(b'\xFE')
    buf.write_byte((v >> 48).to_byte())
    buf.write_byte((v >> 40).to_byte())
    buf.write_byte((v >> 32).to_byte())
    buf.write_byte((v >> 24).to_byte())
    buf.write_byte((v >> 16).to_byte())
    buf.write_byte((v >> 8).to_byte())
    buf.write_byte(v.to_byte())
  } else {
    buf.write_byte(b'\xFF')
    buf.write_byte((v >> 56).to_byte())
    buf.write_byte((v >> 48).to_byte())
    buf.write_byte((v >> 40).to_byte())
    buf.write_byte((v >> 32).to_byte())
    buf.write_byte((v >> 24).to_byte())
    buf.write_byte((v >> 16).to_byte())
    buf.write_byte((v >> 8).to_byte())
    buf.write_byte(v.to_byte())
  }
}

///|
/// Decode one MOQT `draft-23` §8.1 `vi64` variable-length integer (including valid non-minimal
/// encodings such as `0x8000` or `0xc00000` for `0`). Returns `None` if `view` is truncated.
pub fn decode_varint(view : BytesView) -> (UInt64, Int32)? {
  if view.length() == 0 {
    return None
  }
  let b0 = view.unsafe_get(0).to_int()
  if (b0 & 0x80) == 0 {
    return Some((b0.to_uint64(), 1))
  }
  let (total_len, mask) = if (b0 & 0xC0) == 0x80 {
    (2, 0x3F)
  } else if (b0 & 0xE0) == 0xC0 {
    (3, 0x1F)
  } else if (b0 & 0xF0) == 0xE0 {
    (4, 0x0F)
  } else if (b0 & 0xF8) == 0xF0 {
    (5, 0x07)
  } else if (b0 & 0xFC) == 0xF8 {
    (6, 0x03)
  } else if (b0 & 0xFE) == 0xFC {
    (7, 0x01)
  } else if b0 == 0xFE {
    (8, 0x00)
  } else {
    (9, 0x00)
  }
  if view.length() < total_len {
    return None
  }
  let mut acc = (b0 & mask).to_uint64()
  for i = 1; i < total_len; i = i + 1 {
    acc = (acc << 8) | view.unsafe_get(i).to_uint64()
  }
  Some((acc, total_len))
}

///|
/// Minimal encoded byte length of a `draft-23` §8.1 `vi64` (1..9 bytes).
pub fn varint_size(v : UInt64) -> Int32 {
  if v <= 0x7FUL {
    1
  } else if v <= 0x3FFFUL {
    2
  } else if v <= 0x1F_FFFFUL {
    3
  } else if v <= 0x0FFF_FFFFUL {
    4
  } else if v <= 0x07_FFFF_FFFFUL {
    5
  } else if v <= 0x03FF_FFFF_FFFFUL {
    6
  } else if v <= 0x01_FFFF_FFFF_FFFFUL {
    7
  } else if v <= 0x00FF_FFFF_FFFF_FFFFUL {
    8
  } else {
    9
  }
}

///|
fn write_len_bytes(buf : Buffer, b : BytesView) -> Unit {
  write_varint(buf, b.length().to_uint64())
  buf.write_bytesview(b)
}

///|
/// Bounds-checked cursor over a fully received message body. Every read failure raises
/// `WireError(trunc_code, ..)`.
priv struct Cursor {
  buf : BytesView
  mut off : Int32
  trunc_code : UInt64
}

///|
fn Cursor::new(buf : BytesView, trunc_code : UInt64) -> Cursor {
  { buf, off: 0, trunc_code, }
}

///|
fn Cursor::remaining(self : Cursor) -> Int32 {
  self.buf.length() - self.off
}

///|
fn Cursor::u64(self : Cursor) -> UInt64 raise WireError {
  match decode_varint(self.buf[self.off:]) {
    Some((v, n)) => {
      self.off += n
      v
    }
    None => raise WireError(self.trunc_code, "truncated varint")
  }
}

///|
fn Cursor::byte(self : Cursor) -> Byte raise WireError {
  if self.off >= self.buf.length() {
    raise WireError(self.trunc_code, "truncated uint8")
  }
  let b = self.buf.unsafe_get(self.off)
  self.off += 1
  b
}

///|
/// Read a length-prefixed field. Lengths above `max_len` raise `over_code`.
fn Cursor::len_view(
  self : Cursor,
  max_len : Int32,
  over_code : UInt64,
) -> BytesView raise WireError {
  let n = self.u64()
  if n > max_len.to_uint64() {
    raise WireError(over_code, "length-prefixed field exceeds \{max_len} bytes")
  }
  let ni = n.to_int()
  if self.remaining() < ni {
    raise WireError(self.trunc_code, "truncated length-prefixed field")
  }
  let v = self.buf[self.off:self.off + ni]
  self.off += ni
  v
}

///|
fn Cursor::finish(self : Cursor) -> Unit raise WireError {
  if self.off != self.buf.length() {
    raise WireError(err_malformed_message, "trailing bytes in control message")
  }
}

// ---------------------------------------------------------------------------
// Track Namespace / Full Track Name (§8.7)
// ---------------------------------------------------------------------------

///|
fn namespace_bytes(ns : TrackNamespace) -> Int32 raise WireError {
  if ns.parts.length() > max_namespace_fields {
    raise WireError(
      err_invalid_track_namespace, "more than 32 namespace fields",
    )
  }
  let mut total = 0
  for p in ns.parts {
    if p.length() == 0 {
      raise WireError(err_invalid_track_namespace, "empty namespace field")
    }
    total += p.length()
    if total > max_full_track_name_bytes {
      raise WireError(
        err_field_length_exceeded, "track namespace exceeds 4096 bytes",
      )
    }
  }
  total
}

///|
fn write_namespace(buf : Buffer, ns : TrackNamespace) -> Unit raise WireError {
  ignore(namespace_bytes(ns))
  write_varint(buf, ns.parts.length().to_uint64())
  for p in ns.parts {
    write_len_bytes(buf, p[:])
  }
}

///|
fn Cursor::track_ns(self : Cursor) -> TrackNamespace raise WireError {
  let count = self.u64()
  if count > max_namespace_fields.to_uint64() {
    raise WireError(
      err_invalid_track_namespace, "more than 32 namespace fields",
    )
  }
  let n = count.to_int()
  let parts : Array[Bytes] = Array(capacity=n)
  let mut total = 0
  for _i = 0; _i < n; _i = _i + 1 {
    let f = self.len_view(max_full_track_name_bytes, err_field_length_exceeded)
    if f.length() == 0 {
      raise WireError(err_invalid_track_namespace, "empty namespace field")
    }
    total += f.length()
    if total > max_full_track_name_bytes {
      raise WireError(
        err_field_length_exceeded, "track namespace exceeds 4096 bytes",
      )
    }
    parts.push(f.to_owned())
  }
  { parts, }
}

///|
fn validate_track_name(
  ns_bytes : Int32,
  name : BytesView,
) -> Unit raise WireError {
  if name.length() == 0 {
    raise WireError(err_protocol_violation, "empty track name")
  }
  if ns_bytes + name.length() > max_full_track_name_bytes {
    raise WireError(
      err_field_length_exceeded, "full track name exceeds 4096 bytes",
    )
  }
}

///|
fn write_full_track(buf : Buffer, t : FullTrackName) -> Unit raise WireError {
  let nsb = namespace_bytes(t.track_ns)
  validate_track_name(nsb, t.name[:])
  write_namespace(buf, t.track_ns)
  write_len_bytes(buf, t.name[:])
}

///|
fn Cursor::full_track(self : Cursor) -> FullTrackName raise WireError {
  let ns = self.track_ns()
  let nsb = namespace_bytes(ns)
  let name = self.len_view(max_full_track_name_bytes, err_field_length_exceeded)
  validate_track_name(nsb, name)
  { track_ns: ns, name: name.to_owned(), }
}

///|
fn Cursor::suffix_and_name(
  self : Cursor,
) -> (TrackNamespace, Bytes) raise WireError {
  let ns = self.track_ns()
  let nsb = namespace_bytes(ns)
  let name = self.len_view(max_full_track_name_bytes, err_field_length_exceeded)
  validate_track_name(nsb, name)
  (ns, name.to_owned())
}

// ---------------------------------------------------------------------------
// Key-Value-Pairs (§8.3)
// ---------------------------------------------------------------------------

///|
/// Encode KVPs in ascending type order using `Delta Type`. Rejects parity mismatches and
/// values longer than 65535 bytes.
pub fn encode_kvps(
  buf : Buffer,
  kvps : Array[KeyValuePair],
) -> Unit raise WireError {
  let sorted : Array[KeyValuePair] = Array(capacity=kvps.length())
  for kv in kvps {
    match kv {
      IntPair(k, _) =>
        if (k & 1UL) != 0UL {
          raise WireError(
            err_malformed_key_value, "IntPair requires an even type",
          )
        }
      BytesPair(k, b) =>
        if (k & 1UL) != 1UL || b.length() > max_kvp_value_bytes {
          raise WireError(
            err_malformed_key_value, "BytesPair requires an odd type and <= 65535 bytes",
          )
        }
    }
    sorted.push(kv)
  }
  // Stable insertion sort: N is small and duplicates of unknown types keep their order.
  for i = 1; i < sorted.length(); i = i + 1 {
    let item = sorted[i]
    let ikey = item.key()
    let mut j = i - 1
    while j >= 0 && sorted[j].key() > ikey {
      sorted[j + 1] = sorted[j]
      j -= 1
    }
    sorted[j + 1] = item
  }
  let mut prev = 0UL
  for kv in sorted {
    let k = kv.key()
    write_varint(buf, k - prev)
    prev = k
    match kv {
      IntPair(_, v) => write_varint(buf, v)
      BytesPair(_, b) => write_len_bytes(buf, b[:])
    }
  }
}

///|
/// Visit KVPs spanning all of `view` without allocation. `trunc_code` selects the termination
/// code for truncation (e.g. `MALFORMED_MESSAGE` vs `MALFORMED_OBJECT`).
pub fn each_kvp(
  view : BytesView,
  trunc_code : UInt64,
  f : (UInt64, UInt64, BytesView) -> Unit raise WireError,
) -> Unit raise WireError {
  let c = Cursor::new(view, trunc_code)
  let mut prev = 0UL
  while c.remaining() > 0 {
    let delta = c.u64()
    if delta > 0xFFFF_FFFF_FFFF_FFFFUL - prev {
      raise WireError(
        err_delta_encoding_overflow, "Key-Value-Pair type overflow",
      )
    }
    let k = prev + delta
    prev = k
    if (k & 1UL) == 0UL {
      f(k, c.u64(), view[0:0])
    } else {
      let v = c.len_view(max_kvp_value_bytes, err_field_length_exceeded)
      f(k, 0UL, v)
    }
  }
}

///|
/// Decode KVPs spanning all of `view` into an owned array.
pub fn decode_kvps(
  view : BytesView,
  trunc_code : UInt64,
) -> Array[KeyValuePair] raise WireError {
  let out : Array[KeyValuePair] = []
  each_kvp(view, trunc_code, fn(k, iv, bv) {
    if (k & 1UL) == 0UL {
      out.push(IntPair(k, iv))
    } else {
      out.push(BytesPair(k, bv.to_owned()))
    }
  })
  out
}

// ---------------------------------------------------------------------------
// Message Parameters (§9.19)
// ---------------------------------------------------------------------------

///|
priv enum ParamKind {
  KVarInt
  KU8
  KLoc
  KLenBytes
  KNamespace
  KLocFilter
  KNested
}

///|
fn param_kind(t : UInt64) -> ParamKind? {
  match t {
    0x02UL | 0x04UL | 0x06UL | 0x08UL | 0x0AUL | 0x32UL | 0x36UL =>
      Some(KVarInt)
    0x11UL | 0x20UL | 0x22UL | 0x35UL => Some(KU8)
    0x09UL => Some(KLoc)
    0x03UL | 0x25UL | 0x26UL | 0x27UL | 0x28UL | 0x29UL => Some(KLenBytes)
    0x34UL => Some(KNamespace)
    0x21UL => Some(KLocFilter)
    0x23UL => Some(KNested)
    _ => None
  }
}

///|
/// Parameter types permitted in each message (§9.3-§9.17) and inside `FILL_PARAMETERS`
/// (§9.19.15). `msg_type == param_fill_parameters` selects the nested scope.
fn param_allowed(msg_type : UInt64, t : UInt64) -> Bool {
  if msg_type == msg_subscribe {
    t
    is (0x02UL
    | 0x03UL
    | 0x04UL
    | 0x06UL
    | 0x11UL
    | 0x20UL
    | 0x21UL
    | 0x22UL
    | 0x23UL
    | 0x25UL
    | 0x26UL
    | 0x27UL
    | 0x28UL
    | 0x32UL
    | 0x35UL)
  } else if msg_type == msg_subscribe_ok || msg_type == msg_request_ok {
    t is (0x08UL | 0x09UL)
  } else if msg_type == msg_publish {
    t
    is (0x02UL
    | 0x03UL
    | 0x06UL
    | 0x08UL
    | 0x09UL
    | 0x11UL
    | 0x20UL
    | 0x21UL
    | 0x22UL
    | 0x23UL
    | 0x36UL)
  } else if msg_type == msg_publish_state_notify {
    t is (0x09UL | 0x11UL | 0x21UL)
  } else if msg_type == msg_fetch {
    t
    is (0x03UL
    | 0x0AUL
    | 0x20UL
    | 0x21UL
    | 0x22UL
    | 0x25UL
    | 0x26UL
    | 0x27UL
    | 0x28UL
    | 0x35UL)
  } else if msg_type == msg_track_status {
    t is (0x03UL | 0x35UL)
  } else if msg_type == msg_publish_namespace ||
    msg_type == msg_subscribe_namespace {
    t == 0x03UL
  } else if msg_type == msg_subscribe_tracks {
    t
    is (0x02UL
    | 0x03UL
    | 0x06UL
    | 0x11UL
    | 0x20UL
    | 0x21UL
    | 0x22UL
    | 0x23UL
    | 0x25UL
    | 0x26UL
    | 0x27UL
    | 0x28UL
    | 0x29UL
    | 0x35UL)
  } else if msg_type == msg_request_update {
    t
    is (0x02UL
    | 0x03UL
    | 0x06UL
    | 0x11UL
    | 0x20UL
    | 0x21UL
    | 0x23UL
    | 0x25UL
    | 0x26UL
    | 0x27UL
    | 0x28UL
    | 0x29UL
    | 0x32UL
    | 0x34UL)
  } else if msg_type == param_fill_parameters {
    t is (0x0AUL | 0x20UL | 0x21UL | 0x22UL | 0x25UL | 0x26UL | 0x27UL | 0x28UL)
  } else if msg_type == msg_namespace {
    param_kind(t) is Some(_) && t != param_fill_parameters
  } else {
    false
  }
}

///|
fn loc_filter_field_count(ft : UInt64) -> Int32? {
  match ft {
    0UL => Some(0)
    1UL => Some(1)
    2UL => Some(2)
    3UL => Some(3)
    4UL => Some(4)
    5UL => Some(0)
    _ => None
  }
}

///|
fn write_param_value(
  buf : Buffer,
  scope : UInt64,
  p : MessageParam,
) -> Unit raise WireError {
  let kind = match param_kind(p.ptype) {
    Some(k) => k
    None => raise WireError(err_invalid_parameter, "unknown parameter type")
  }
  match (kind, p.value) {
    (KVarInt, VarInt(v)) => write_varint(buf, v)
    (KU8, U8(b)) => {
      if p.ptype == param_group_order && b != b'\x01' && b != b'\x02' {
        raise WireError(err_invalid_parameter, "GROUP_ORDER must be 1 or 2")
      }
      buf.write_byte(b)
    }
    (KLoc, Loc(l)) => {
      write_varint(buf, l.group)
      write_varint(buf, l.object)
    }
    (KLenBytes, LenBytes(b)) => {
      if b.length() > default_max_control_message_bytes {
        raise WireError(err_field_length_exceeded, "parameter value too long")
      }
      write_len_bytes(buf, b[:])
    }
    (KNamespace, Namespace(ns)) => write_namespace(buf, ns)
    (KLocFilter, LocFilter(lf)) => {
      let n = match loc_filter_field_count(lf.filter_type) {
        Some(n) => n
        None =>
          raise WireError(err_invalid_parameter, "unknown Location Filter Type")
      }
      write_varint(buf, lf.filter_type)
      if n >= 1 {
        write_varint(buf, lf.start_group)
      }
      if n >= 2 {
        write_varint(buf, lf.start_object)
      }
      if n >= 3 {
        write_varint(buf, lf.end_group_delta)
      }
      if n >= 4 {
        write_varint(buf, lf.end_object)
      }
    }
    (KNested, Nested(inner)) => {
      if scope == param_fill_parameters {
        raise WireError(err_invalid_parameter, "FILL_PARAMETERS cannot nest")
      }
      encode_params(buf, param_fill_parameters, inner)
    }
    _ =>
      raise WireError(
        err_invalid_parameter, "parameter value does not match its type",
      )
  }
}

///|
/// Encode `Number of Parameters + Parameters` for message `scope`, sorted ascending by type.
pub fn encode_params(
  buf : Buffer,
  scope : UInt64,
  params : Array[MessageParam],
) -> Unit raise WireError {
  let sorted : Array[MessageParam] = Array(capacity=params.length())
  for p in params {
    if !param_allowed(scope, p.ptype) {
      raise WireError(
        err_invalid_parameter, "parameter not allowed in this message",
      )
    }
    sorted.push(p)
  }
  for i = 1; i < sorted.length(); i = i + 1 {
    let item = sorted[i]
    let mut j = i - 1
    while j >= 0 && sorted[j].ptype > item.ptype {
      sorted[j + 1] = sorted[j]
      j -= 1
    }
    sorted[j + 1] = item
  }
  for i = 1; i < sorted.length(); i = i + 1 {
    if sorted[i].ptype == sorted[i - 1].ptype &&
      sorted[i].ptype != param_authorization_token {
      raise WireError(err_invalid_parameter, "duplicate parameter")
    }
  }
  write_varint(buf, sorted.length().to_uint64())
  let mut prev = 0UL
  for p in sorted {
    write_varint(buf, p.ptype - prev)
    prev = p.ptype
    write_param_value(buf, scope, p)
  }
}

///|
fn Cursor::params(
  self : Cursor,
  scope : UInt64,
) -> Array[MessageParam] raise WireError {
  let count = self.u64()
  // Each parameter occupies at least two bytes; reject counts that cannot fit.
  if count > (self.remaining() / 2).to_uint64() {
    raise WireError(
      err_malformed_message, "parameter count exceeds message body",
    )
  }
  let n = count.to_int()
  let out : Array[MessageParam] = Array(capacity=n)
  let mut prev = 0UL
  for i = 0; i < n; i = i + 1 {
    let delta = self.u64()
    if delta > 0xFFFF_FFFF_FFFF_FFFFUL - prev {
      raise WireError(err_delta_encoding_overflow, "parameter type overflow")
    }
    let t = prev + delta
    if i > 0 && t == prev && t != param_authorization_token {
      raise WireError(err_invalid_parameter, "duplicate parameter")
    }
    prev = t
    if !param_allowed(scope, t) {
      raise WireError(err_invalid_parameter, "parameter 0x\{t} not allowed")
    }
    let value = match param_kind(t) {
      Some(KVarInt) => VarInt(self.u64())
      Some(KU8) => {
        let b = self.byte()
        if t == param_group_order && b != b'\x01' && b != b'\x02' {
          raise WireError(err_invalid_parameter, "GROUP_ORDER must be 1 or 2")
        }
        U8(b)
      }
      Some(KLoc) => {
        let g = self.u64()
        Loc({ group: g, object: self.u64(), })
      }
      Some(KLenBytes) =>
        LenBytes(
          self
          .len_view(
            default_max_control_message_bytes, err_field_length_exceeded,
          )
          .to_owned(),
        )
      Some(KNamespace) => Namespace(self.track_ns())
      Some(KLocFilter) => {
        let ft = self.u64()
        let nf = match loc_filter_field_count(ft) {
          Some(nf) => nf
          None =>
            raise WireError(
              err_invalid_parameter, "unknown Location Filter Type",
            )
        }
        let f0 = if nf >= 1 { self.u64() } else { 0UL }
        let f1 = if nf >= 2 { self.u64() } else { 0UL }
        let f2 = if nf >= 3 { self.u64() } else { 0UL }
        let f3 = if nf >= 4 { self.u64() } else { 0UL }
        LocFilter({
          filter_type: ft,
          start_group: f0,
          start_object: f1,
          end_group_delta: f2,
          end_object: f3,
        })
      }
      Some(KNested) => {
        if scope == param_fill_parameters {
          raise WireError(err_invalid_parameter, "FILL_PARAMETERS cannot nest")
        }
        Nested(self.params(param_fill_parameters))
      }
      None => raise WireError(err_invalid_parameter, "unknown parameter")
    }
    out.push({ ptype: t, value, })
  }
  out
}

///|
/// Look up a parameter by type.
pub fn find_param(params : Array[MessageParam], t : UInt64) -> ParamValue? {
  for p in params {
    if p.ptype == t {
      return Some(p.value)
    }
  }
  None
}

// ---------------------------------------------------------------------------
// Control message encode / decode
// ---------------------------------------------------------------------------

///|
fn write_reason(buf : Buffer, reason : Bytes) -> Unit raise WireError {
  if reason.length() > max_reason_phrase_bytes {
    raise WireError(
      err_field_length_exceeded, "reason phrase exceeds 1024 bytes",
    )
  }
  write_len_bytes(buf, reason[:])
}

///|
fn write_control_body(buf : Buffer, msg : ControlMsg) -> Unit raise WireError {
  match msg {
    Setup(opts) => encode_kvps(buf, opts)
    Goaway(new_session_uri~, timeout_ms~) => {
      if new_session_uri.length() > max_goaway_uri_bytes {
        raise WireError(
          err_field_length_exceeded, "GOAWAY URI exceeds 8192 bytes",
        )
      }
      write_len_bytes(buf, new_session_uri[:])
      write_varint(buf, timeout_ms)
    }
    Subscribe(request_id~, track~, params~)
    | Fetch(request_id~, track~, params~)
    | TrackStatus(request_id~, track~, params~) => {
      write_varint(buf, request_id)
      write_full_track(buf, track)
      encode_params(buf, msg.msg_type(), params)
    }
    SubscribeOk(track_alias~, params~, track_properties~) => {
      write_varint(buf, track_alias)
      encode_params(buf, msg_subscribe_ok, params)
      encode_kvps(buf, track_properties)
    }
    PublishStateNotify(params~) =>
      encode_params(buf, msg_publish_state_notify, params)
    Publish(request_id~, track~, track_alias~, params~, track_properties~) => {
      write_varint(buf, request_id)
      write_full_track(buf, track)
      write_varint(buf, track_alias)
      encode_params(buf, msg_publish, params)
      encode_kvps(buf, track_properties)
    }
    PublishDone(status_code~, stream_count~, reason~) => {
      write_varint(buf, status_code)
      write_varint(buf, stream_count)
      write_reason(buf, reason)
    }
    PublishNamespace(request_id~, prefix~, params~)
    | SubscribeNamespace(request_id~, prefix~, params~)
    | SubscribeTracks(request_id~, prefix~, params~) => {
      write_varint(buf, request_id)
      write_namespace(buf, prefix)
      encode_params(buf, msg.msg_type(), params)
    }
    Namespace(suffix~, params~) => {
      write_namespace(buf, suffix)
      encode_params(buf, msg_namespace, params)
    }
    NamespaceDone(suffix~) => write_namespace(buf, suffix)
    PublishSkipped(suffix~, name~) =>
      write_full_track(buf, { track_ns: suffix, name, })
    RequestUpdate(request_id~, params~) => {
      write_varint(buf, request_id)
      encode_params(buf, msg_request_update, params)
    }
    RequestOk(params~, track_properties~) => {
      encode_params(buf, msg_request_ok, params)
      encode_kvps(buf, track_properties)
    }
    RequestError(error_code~, retry_interval_ms~, reason~, details~) => {
      write_varint(buf, error_code)
      write_varint(buf, retry_interval_ms)
      write_reason(buf, reason)
      encode_kvps(buf, details)
    }
  }
}

///|
/// Encode a framed control message. Raises `FIELD_LENGTH_EXCEEDED` when the body exceeds
/// `max_body` (the peer's `MAX_CONTROL_MESSAGE_SIZE`).
pub fn encode_control_msg(
  msg : ControlMsg,
  max_body~ : Int32 = default_max_control_message_bytes,
) -> Bytes raise WireError {
  let body = Buffer(capacity=64)
  write_control_body(body, msg)
  let blen = body.length()
  if blen > max_body {
    raise WireError(
      err_field_length_exceeded, "control message exceeds peer limit",
    )
  }
  let out = Buffer(capacity=blen + 12)
  write_varint(out, msg.msg_type())
  write_varint(out, blen.to_uint64())
  out.write_bytesview(body.to_bytes()[:])
  out.to_bytes()
}

///|
fn decode_control_body(
  t : UInt64,
  body : BytesView,
) -> ControlMsg raise WireError {
  let c = Cursor::new(body, err_malformed_message)
  let msg = if t == msg_setup {
    let opts = decode_kvps(body, err_malformed_message)
    c.off = body.length()
    Setup(opts)
  } else if t == msg_goaway {
    let uri = c
      .len_view(max_goaway_uri_bytes, err_field_length_exceeded)
      .to_owned()
    Goaway(new_session_uri=uri, timeout_ms=c.u64())
  } else if t == msg_subscribe || t == msg_fetch || t == msg_track_status {
    let request_id = c.u64()
    let track = c.full_track()
    let params = c.params(t)
    if t == msg_subscribe {
      Subscribe(request_id~, track~, params~)
    } else if t == msg_fetch {
      Fetch(request_id~, track~, params~)
    } else {
      TrackStatus(request_id~, track~, params~)
    }
  } else if t == msg_subscribe_ok {
    let track_alias = c.u64()
    let params = c.params(t)
    let props = decode_kvps(body[c.off:], err_malformed_message)
    c.off = body.length()
    SubscribeOk(track_alias~, params~, track_properties=props)
  } else if t == msg_publish_state_notify {
    PublishStateNotify(params=c.params(t))
  } else if t == msg_publish {
    let request_id = c.u64()
    let track = c.full_track()
    let track_alias = c.u64()
    let params = c.params(t)
    let props = decode_kvps(body[c.off:], err_malformed_message)
    c.off = body.length()
    Publish(request_id~, track~, track_alias~, params~, track_properties=props)
  } else if t == msg_publish_done {
    let status_code = c.u64()
    let stream_count = c.u64()
    let reason = c
      .len_view(max_reason_phrase_bytes, err_field_length_exceeded)
      .to_owned()
    PublishDone(status_code~, stream_count~, reason~)
  } else if t == msg_publish_namespace ||
    t == msg_subscribe_namespace ||
    t == msg_subscribe_tracks {
    let request_id = c.u64()
    let prefix = c.track_ns()
    let params = c.params(t)
    if t == msg_publish_namespace {
      PublishNamespace(request_id~, prefix~, params~)
    } else if t == msg_subscribe_namespace {
      SubscribeNamespace(request_id~, prefix~, params~)
    } else {
      SubscribeTracks(request_id~, prefix~, params~)
    }
  } else if t == msg_namespace {
    let suffix = c.track_ns()
    Namespace(suffix~, params=c.params(t))
  } else if t == msg_namespace_done {
    NamespaceDone(suffix=c.track_ns())
  } else if t == msg_publish_skipped {
    let (suffix, name) = c.suffix_and_name()
    PublishSkipped(suffix~, name~)
  } else if t == msg_request_update {
    let request_id = c.u64()
    RequestUpdate(request_id~, params=c.params(t))
  } else if t == msg_request_ok {
    let params = c.params(t)
    let props = decode_kvps(body[c.off:], err_malformed_message)
    c.off = body.length()
    RequestOk(params~, track_properties=props)
  } else if t == msg_request_error {
    let error_code = c.u64()
    let retry_interval_ms = c.u64()
    let reason = c
      .len_view(max_reason_phrase_bytes, err_field_length_exceeded)
      .to_owned()
    let details = decode_kvps(body[c.off:], err_malformed_message)
    c.off = body.length()
    if error_code == req_err_redirect &&
      !details.iter().any(fn(kv) { kv.key() == 0x01UL }) {
      raise WireError(err_malformed_message, "REDIRECT without REDIRECT detail")
    }
    RequestError(error_code~, retry_interval_ms~, reason~, details~)
  } else {
    raise WireError(
      err_unexpected_message,
      "unknown control message type 0x\{t}",
    )
  }
  c.finish()
  msg
}

///|
/// Decode one framed control message from the front of `view`.
/// Returns `None` when more bytes are needed, otherwise the message and bytes consumed.
pub fn decode_control_msg(
  view : BytesView,
  max_body~ : Int32 = default_max_control_message_bytes,
) -> (ControlMsg, Int32)? raise WireError {
  guard decode_varint(view) is Some((t, tlen)) else { return None }
  guard decode_varint(view[tlen:]) is Some((blen, llen)) else { return None }
  if blen > max_body.to_uint64() {
    raise WireError(
      err_field_length_exceeded, "control message exceeds MAX_CONTROL_MESSAGE_SIZE",
    )
  }
  let hlen = tlen + llen
  let bl = blen.to_int()
  if view.length() - hlen < bl {
    return None
  }
  Some((decode_control_body(t, view[hlen:hlen + bl]), hlen + bl))
}

///|
/// Incremental control/request stream reader. Bytes are buffered only while a message is
/// incomplete, and the buffer grows with received bytes rather than the declared length.
pub struct ControlReader {
  priv carry : Buffer
  priv max_body : Int32
}

///|
pub fn ControlReader::new(
  max_body~ : Int32 = default_max_control_message_bytes,
) -> ControlReader {
  { carry: Buffer(capacity=0), max_body, }
}

///|
/// Bytes currently held for an incomplete message.
pub fn ControlReader::buffered(self : ControlReader) -> Int32 {
  self.carry.length()
}

///|
/// Feed stream bytes; `on_msg` receives each complete message in order. A FIN inside a
/// message raises `MALFORMED_MESSAGE`.
pub fn ControlReader::feed(
  self : ControlReader,
  chunk : BytesView,
  fin : Bool,
  on_msg : (ControlMsg) -> Unit raise WireError,
) -> Unit raise WireError {
  if self.carry.length() == 0 {
    let mut off = 0
    while off < chunk.length() {
      match decode_control_msg(chunk[off:], max_body=self.max_body) {
        Some((msg, used)) => {
          off += used
          on_msg(msg)
        }
        None => break
      }
    }
    if off < chunk.length() {
      self.carry.write_bytesview(chunk[off:])
    }
  } else {
    self.carry.write_bytesview(chunk)
    let data = self.carry.to_bytes()
    self.carry.reset()
    let mut off = 0
    while off < data.length() {
      match decode_control_msg(data[off:], max_body=self.max_body) {
        Some((msg, used)) => {
          off += used
          on_msg(msg)
        }
        None => break
      }
    }
    if off < data.length() {
      self.carry.write_bytesview(data[off:])
    }
  }
  // Header (up to two 9-byte `vi64`s) + maximum body is the hard ceiling for buffered bytes.
  if self.carry.length() > self.max_body + 18 {
    raise WireError(
      err_field_length_exceeded, "control message exceeds MAX_CONTROL_MESSAGE_SIZE",
    )
  }
  if fin && self.carry.length() > 0 {
    raise WireError(
      err_malformed_message, "stream ended inside a control message",
    )
  }
}
