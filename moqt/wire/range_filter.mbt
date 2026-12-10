///|
/// MOQT `draft-ietf-moq-transport-23` §3.4 & §8 Range Filter parameter codecs (`0x25..0x29`):
/// - `SUBGROUP_FILTER (0x25)`, `OBJECTID_FILTER (0x26)`, `PRIORITY_FILTER (0x27)`
/// - `OBJECT_PROPERTY_FILTER (0x28)`, `TRACK_PROPERTY_FILTER (0x29)`
///
/// Encoding:
/// - Empty payload (`len == 0`): removes filter in `REQUEST_UPDATE` (`is_remove == true`).
/// - Non-empty: `SetID (u8) || [PropertyType (vi64) for 0x28/0x29] || Range*`
/// - Each `Range` is delta-encoded `Start (vi64)` from previous `End` (or 0 for first), followed by
///   optional `End (vi64)` delta from `Start` (omitted on final range => open-ended `u64::MAX`).

///|
pub fn is_range_filter_param(ptype : UInt64) -> Bool {
  ptype == param_subgroup_filter ||
  ptype == param_objectid_filter ||
  ptype == param_priority_filter ||
  ptype == param_object_property_filter ||
  ptype == param_track_property_filter
}

///|
/// Inclusive numeric range `[start, end_inclusive]` (`end_inclusive == u64::MAX` when open-ended).
#derive(Eq, Debug)
pub(all) struct FilterRange {
  start : UInt64
  end_inclusive : UInt64
}

///|
/// Decoded Range Filter parameter (`0x25..0x29`).
/// `ranges.is_empty()` with `is_remove == true` denotes `Length == 0` removal in `REQUEST_UPDATE`.
#derive(Eq, Debug)
pub(all) struct RangeFilterSpec {
  param_type : UInt64
  set_id : Byte
  property_type : UInt64?
  ranges : Array[FilterRange]
  is_remove : Bool
}

///|
/// Encode a `RangeFilterSpec` value bytes (to be placed inside `MessageParam::LenBytes`).
pub fn encode_range_filter(spec : RangeFilterSpec) -> Bytes raise WireError {
  if !is_range_filter_param(spec.param_type) {
    raise WireError(req_err_invalid_filter, "not a Range Filter parameter type")
  }
  if spec.is_remove {
    return b""
  }
  let needs_prop = spec.param_type == param_object_property_filter ||
    spec.param_type == param_track_property_filter
  let buf = Buffer(capacity=16 + spec.ranges.length() * 4)
  buf.write_byte(spec.set_id)
  if needs_prop {
    guard spec.property_type is Some(pt) else {
      raise WireError(
        req_err_invalid_filter, "property Range Filter requires property_type",
      )
    }
    if (pt & 1UL) != 0UL {
      raise WireError(
        req_err_invalid_filter, "property Range Filter requires even integer property_type",
      )
    }
    write_varint(buf, pt)
  } else if spec.property_type is Some(_) {
    raise WireError(
      req_err_invalid_filter, "property_type only valid for 0x28/0x29",
    )
  }
  if spec.ranges.is_empty() {
    raise WireError(
      req_err_invalid_filter, "non-remove Range Filter requires at least one range",
    )
  }
  let mut prev_end = 0UL
  let max_u64 = 0xFFFF_FFFF_FFFF_FFFFUL
  for i = 0; i < spec.ranges.length(); i = i + 1 {
    let r = spec.ranges[i]
    if r.start < prev_end || r.end_inclusive < r.start {
      raise WireError(
        req_err_invalid_filter, "Range Filter ranges must be sorted and non-inverted",
      )
    }
    if spec.param_type == param_priority_filter &&
      (
        r.start > 255UL ||
        (r.end_inclusive != max_u64 && r.end_inclusive > 255UL)
      ) {
      raise WireError(
        req_err_invalid_filter, "PRIORITY_FILTER value exceeds 255",
      )
    }
    let start_delta = r.start - prev_end
    write_varint(buf, start_delta)
    let is_last = i + 1 == spec.ranges.length()
    if r.end_inclusive == max_u64 {
      if !is_last {
        raise WireError(
          req_err_invalid_filter, "open-ended Range Filter entry must be last",
        )
      }
    } else {
      write_varint(buf, r.end_inclusive - r.start)
      prev_end = r.end_inclusive
    }
  }
  buf.to_bytes()
}

///|
/// Decode a Range Filter parameter's `LenBytes` body per `draft-23` §3.4 & §8.
/// Enforces `max_ranges` during decoding to prevent O(N) allocation DoS on large payloads.
pub fn decode_range_filter(
  param_type : UInt64,
  raw : BytesView,
  max_ranges~ : Int32 = 256,
) -> RangeFilterSpec raise WireError {
  if !is_range_filter_param(param_type) {
    raise WireError(req_err_invalid_filter, "not a Range Filter parameter type")
  }
  if raw.length() == 0 {
    return {
      param_type,
      set_id: b'\x00',
      property_type: None,
      ranges: [],
      is_remove: true,
    }
  }
  if max_ranges <= 0 {
    raise WireError(
      req_err_invalid_filter, "Range Filter range count exceeds limit",
    )
  }
  let c = Cursor::new(raw, req_err_invalid_filter)
  let set_id = c.byte()
  let needs_prop = param_type == param_object_property_filter ||
    param_type == param_track_property_filter
  let property_type : UInt64? = if needs_prop {
    if c.remaining() == 0 {
      raise WireError(
        req_err_invalid_filter, "property Range Filter missing Property Type",
      )
    }
    let pt = c.u64() catch {
      _ =>
        raise WireError(
          req_err_invalid_filter, "truncated Property Type varint",
        )
    }
    if (pt & 1UL) != 0UL {
      raise WireError(
        req_err_invalid_filter, "property Range Filter Property Type must be even",
      )
    }
    Some(pt)
  } else {
    None
  }
  if c.remaining() == 0 {
    raise WireError(
      req_err_invalid_filter, "Range Filter must contain at least one Range",
    )
  }
  let ranges : Array[FilterRange] = []
  let max_u64 = 0xFFFF_FFFF_FFFF_FFFFUL
  let mut prev_end = 0UL
  while c.remaining() > 0 {
    if ranges.length() >= max_ranges {
      raise WireError(
        req_err_invalid_filter, "Range Filter range count exceeds limit",
      )
    }
    let start_delta = c.u64() catch {
      _ => raise WireError(req_err_invalid_filter, "truncated Range Start")
    }
    if start_delta > max_u64 - prev_end {
      raise WireError(req_err_invalid_filter, "Range Start delta overflow")
    }
    let start = prev_end + start_delta
    if param_type == param_priority_filter && start > 255UL {
      raise WireError(req_err_invalid_filter, "PRIORITY_FILTER exceeds 255")
    }
    if c.remaining() == 0 {
      // Open-ended final range (`End` omitted).
      let end_val = if param_type == param_priority_filter {
        255UL
      } else {
        max_u64
      }
      ranges.push({ start, end_inclusive: end_val, })
      break
    }
    let end_delta = c.u64() catch {
      _ => raise WireError(req_err_invalid_filter, "truncated Range End")
    }
    if end_delta > max_u64 - start {
      raise WireError(req_err_invalid_filter, "Range End delta overflow")
    }
    let end_val = start + end_delta
    if param_type == param_priority_filter && end_val > 255UL {
      raise WireError(req_err_invalid_filter, "PRIORITY_FILTER exceeds 255")
    }
    ranges.push({ start, end_inclusive: end_val, })
    prev_end = end_val
  }
  { param_type, set_id, property_type, ranges, is_remove: false, }
}
