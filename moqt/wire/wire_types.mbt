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
/// Return `true` when `ns` uses the reserved session-local namespace `[b".session", ..]` (§6.5).
pub fn is_reserved_session_namespace(ns : TrackNamespace) -> Bool {
  if ns.parts.is_empty() {
    return false
  }
  ns.parts[0] == b".session"
}

///|
/// Track & Object Property identifiers (`draft-23` §10).
pub let prop_object_delivery_timeout : UInt64 = 0x02UL

///|
pub let prop_max_cache_duration : UInt64 = 0x04UL

///|
/// Optional LunaCast audio hint in the draft-23 application-specific range
/// (0x3800..0x3FFF). Match both type and value to avoid other applications'
/// uses of the same key. Carry MAX_CACHE_DURATION=0 independently for peers
/// that do not understand the hint.
pub let lunacast_audio_track : KeyValuePair = BytesPair(
  0x3C01UL, b"lunacast/audio",
)

///|
pub let prop_subgroup_delivery_timeout : UInt64 = 0x06UL

///|
pub let prop_immutable_properties : UInt64 = 0x0BUL

///|
pub let prop_default_pub_priority : UInt64 = 0x0EUL

///|
pub let prop_default_pub_group_order : UInt64 = 0x22UL

///|
pub let prop_dynamic_groups : UInt64 = 0x30UL

///|
pub let prop_prior_group_id_gap : UInt64 = 0x3CUL

///|
pub let prop_prior_object_id_gap : UInt64 = 0x3EUL

///|
/// Error Detail types (`draft-23` §9.4.2).
pub let err_detail_redirect : UInt64 = 0x01UL

///|
pub let err_detail_unsupported_property : UInt64 = 0x02UL

///|
/// Return `true` if property type `k` is a GREASE value `0x7F * N + 0x9D` (§13).
pub fn is_grease_property(k : UInt64) -> Bool {
  k >= 0x9DUL && (k - 0x9DUL) % 0x7FUL == 0UL
}

///|
/// Return the first unknown Mandatory-to-Understand Track Property (`0x4000..0x7FFF`, excluding
/// GREASE) in `props` (`draft-23` §3.6), or `None` if all properties are permitted.
pub fn find_unsupported_mandatory_track_property(
  props : ArrayView[KeyValuePair],
) -> UInt64? {
  for p in props {
    let k = p.key()
    if k >= 0x4000UL && k <= 0x7FFFUL && !is_grease_property(k) {
      return Some(k)
    }
  }
  None
}

///|
/// Encode an `UNSUPPORTED_PROPERTY (0x02)` Error Detail carrying the unsupported property ID.
pub fn encode_unsupported_property_detail(prop_type : UInt64) -> KeyValuePair {
  let buf = Buffer(capacity=10)
  write_varint(buf, prop_type)
  BytesPair(err_detail_unsupported_property, buf.to_bytes())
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
