///|
pub fn ranges_contain(ranges : Array[FilterRange], value : UInt64) -> Bool {
  for i = 0; i < ranges.length(); i = i + 1 {
    let r = ranges[i]
    if value >= r.start && value <= r.end_inclusive {
      return true
    }
    if value < r.start {
      return false
    }
  }
  false
}

///|
/// Zero-allocation check whether `raw_props` carries even property `target_prop` (either in
/// top-level mutable properties or inside `IMMUTABLE_PROPERTIES 0x0B` per `draft-23` §10.7)
/// whose integer value lies inside `ranges`.
pub fn property_in_ranges(
  raw_props : BytesView,
  target_prop : UInt64,
  ranges : Array[FilterRange],
) -> Bool {
  if raw_props.length() == 0 {
    return false
  }
  let mut matched = false
  let mut ok = true
  each_kvp(raw_props, err_malformed_message, fn(k, v, bv) raise WireError {
    if k == target_prop && ranges_contain(ranges, v) {
      matched = true
    } else if k == prop_immutable_properties {
      each_kvp(bv, err_malformed_message, fn(ik, iv, _) {
        if ik == target_prop && ranges_contain(ranges, iv) {
          matched = true
        }
      })
    }
  }) catch {
    _ => ok = false
  }
  ok && matched
}
