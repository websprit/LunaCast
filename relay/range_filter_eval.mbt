///|
/// MOQT `draft-23` §3.4 & §8 Range Filter compiler & zero-allocation evaluator.
///
/// Semantics:
/// - Within one `SetID`: logical **AND** across all active filter predicates.
/// - Across distinct `SetID`s: logical **OR** (any matching set accepts the object/track).
/// - Budget limits prevent DoS: total ranges `<= max_filter_ranges` (default 16),
///   distinct active `SetID`s `<= max_active_filter_sets` (8).

///|
let max_active_filter_sets : Int32 = 8

///|
priv struct PropRangeFilter {
  property_type : UInt64
  ranges : Array[@wire.FilterRange]
}

///|
priv struct FilterSetGroup {
  set_id : Byte
  mut subgroup : Array[@wire.FilterRange]?
  mut object_id : Array[@wire.FilterRange]?
  mut priority : Array[@wire.FilterRange]?
  object_props : Array[PropRangeFilter]
  track_props : Array[PropRangeFilter]
}

///|
fn FilterSetGroup::new(set_id : Byte) -> FilterSetGroup {
  {
    set_id,
    subgroup: None,
    object_id: None,
    priority: None,
    object_props: [],
    track_props: [],
  }
}

///|
fn FilterSetGroup::clone(self : FilterSetGroup) -> FilterSetGroup {
  let obj_props : Array[PropRangeFilter] = Array(
    capacity=self.object_props.length(),
  )
  for p in self.object_props {
    obj_props.push({ property_type: p.property_type, ranges: p.ranges.copy(), })
  }
  let trk_props : Array[PropRangeFilter] = Array(
    capacity=self.track_props.length(),
  )
  for p in self.track_props {
    trk_props.push({ property_type: p.property_type, ranges: p.ranges.copy(), })
  }
  {
    set_id: self.set_id,
    subgroup: match self.subgroup {
      Some(r) => Some(r.copy())
      None => None
    },
    object_id: match self.object_id {
      Some(r) => Some(r.copy())
      None => None
    },
    priority: match self.priority {
      Some(r) => Some(r.copy())
      None => None
    },
    object_props: obj_props,
    track_props: trk_props,
  }
}

///|
fn FilterSetGroup::is_empty(self : FilterSetGroup) -> Bool {
  self.subgroup is None &&
  self.object_id is None &&
  self.priority is None &&
  self.object_props.is_empty() &&
  self.track_props.is_empty()
}

///|
fn FilterSetGroup::has_object_predicates(self : FilterSetGroup) -> Bool {
  self.subgroup is Some(_) ||
  self.object_id is Some(_) ||
  self.priority is Some(_) ||
  !self.object_props.is_empty()
}

///|
fn FilterSetGroup::range_count(self : FilterSetGroup) -> Int32 {
  let mut n = 0
  if self.subgroup is Some(r) {
    n += r.length()
  }
  if self.object_id is Some(r) {
    n += r.length()
  }
  if self.priority is Some(r) {
    n += r.length()
  }
  for p in self.object_props {
    n += p.ranges.length()
  }
  for p in self.track_props {
    n += p.ranges.length()
  }
  n
}

///|
/// Compiled per-subscription Range Filter set.
/// Stored as `CompiledFilterSet?` on `SubBinding` (`None` when unused -> 0 hot-path cost).
priv struct CompiledFilterSet {
  sets : Array[FilterSetGroup]
  has_object_filters : Bool
  has_track_prop_filters : Bool
}

///|
fn CompiledFilterSet::clone_sets(
  self : CompiledFilterSet,
) -> Array[FilterSetGroup] {
  let out : Array[FilterSetGroup] = Array(capacity=self.sets.length())
  for s in self.sets {
    out.push(s.clone())
  }
  out
}

///|
fn ranges_contain(ranges : Array[@wire.FilterRange], value : UInt64) -> Bool {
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
fn find_or_add_set(
  sets : Array[FilterSetGroup],
  set_id : Byte,
) -> FilterSetGroup {
  for i = 0; i < sets.length(); i = i + 1 {
    if sets[i].set_id == set_id {
      return sets[i]
    }
  }
  let g = FilterSetGroup::new(set_id)
  sets.push(g)
  g
}

///|
fn upsert_prop_filter(
  list : Array[PropRangeFilter],
  property_type : UInt64,
  ranges : Array[@wire.FilterRange],
) -> Unit {
  for i = 0; i < list.length(); i = i + 1 {
    if list[i].property_type == property_type {
      list[i] = { property_type, ranges, }
      return
    }
  }
  list.push({ property_type, ranges, })
}

///|
fn remove_param_type_from_sets(
  sets : Array[FilterSetGroup],
  ptype : UInt64,
) -> Unit {
  let mut i = 0
  while i < sets.length() {
    let g = sets[i]
    if ptype == @wire.param_subgroup_filter {
      g.subgroup = None
    } else if ptype == @wire.param_objectid_filter {
      g.object_id = None
    } else if ptype == @wire.param_priority_filter {
      g.priority = None
    } else if ptype == @wire.param_object_property_filter {
      g.object_props.clear()
    } else if ptype == @wire.param_track_property_filter {
      g.track_props.clear()
    }
    if g.is_empty() {
      ignore(sets.remove(i))
    } else {
      i += 1
    }
  }
}

///|
/// Compile or incrementally update Range Filter parameters (`0x25..0x29`) against `base`.
/// - `allow_track_prop`: only true for `SUBSCRIBE_TRACKS` (and its `REQUEST_UPDATE`).
/// - `allow_remove`: true for `REQUEST_UPDATE`, where `Length == 0` removes that filter type.
fn compile_or_update_range_filters(
  params : Array[@wire.MessageParam],
  base : CompiledFilterSet?,
  max_filter_ranges : Int32,
  allow_track_prop~ : Bool = false,
  allow_remove~ : Bool = false,
) -> Result[(CompiledFilterSet?, Bool), UInt64] {
  let mut saw_any = false
  for p in params {
    if @wire.is_range_filter_param(p.ptype) {
      saw_any = true
      break
    }
  }
  if !saw_any {
    return Ok((base, false))
  }
  if max_filter_ranges <= 0 {
    return Err(@wire.req_err_invalid_filter)
  }

  let sets : Array[FilterSetGroup] = match base {
    Some(existing) => existing.clone_sets()
    None => []
  }

  // Track duplicates within this single message: `(ptype, set_id, has_prop, prop_type)`.
  let seen_keys : Array[(UInt64, Byte, Bool, UInt64)] = []
  let seen_removes : Array[UInt64] = []
  // draft-23 §3.4: In REQUEST_UPDATE (or FILL_PARAMETERS override), a non-zero filter parameter
  // replaces that filter parameter type ENTIRELY across all prior SetIDs.
  let replaced_ptypes : Array[UInt64] = []

  for p in params {
    if !@wire.is_range_filter_param(p.ptype) {
      continue
    }
    if p.ptype == @wire.param_track_property_filter && !allow_track_prop {
      return Err(@wire.req_err_invalid_filter)
    }
    let raw = match p.value {
      @wire.LenBytes(b) => b
      _ => return Err(@wire.req_err_invalid_filter)
    }
    let spec = @wire.decode_range_filter(
      p.ptype,
      raw[:],
      max_ranges=max_filter_ranges,
    ) catch {
      _ => return Err(@wire.req_err_invalid_filter)
    }
    if spec.is_remove {
      if !allow_remove {
        return Err(@wire.req_err_invalid_filter)
      }
      if seen_removes.contains(p.ptype) {
        return Err(@wire.req_err_invalid_filter)
      }
      for k in seen_keys {
        if k.0 == p.ptype {
          return Err(@wire.req_err_invalid_filter)
        }
      }
      seen_removes.push(p.ptype)
      remove_param_type_from_sets(sets, p.ptype)
      continue
    }
    // Mixing remove and add for the same param type in one message is ambiguous -> reject.
    if seen_removes.contains(p.ptype) {
      return Err(@wire.req_err_invalid_filter)
    }
    let (has_prop, prop_t) = match spec.property_type {
      Some(pt) => (true, pt)
      None => (false, 0UL)
    }
    let key = (p.ptype, spec.set_id, has_prop, prop_t)
    if seen_keys.contains(key) {
      return Err(@wire.req_err_invalid_filter)
    }
    seen_keys.push(key)

    if base is Some(_) && !replaced_ptypes.contains(p.ptype) {
      replaced_ptypes.push(p.ptype)
      remove_param_type_from_sets(sets, p.ptype)
    }

    let g = find_or_add_set(sets, spec.set_id)
    if p.ptype == @wire.param_subgroup_filter {
      g.subgroup = Some(spec.ranges)
    } else if p.ptype == @wire.param_objectid_filter {
      g.object_id = Some(spec.ranges)
    } else if p.ptype == @wire.param_priority_filter {
      g.priority = Some(spec.ranges)
    } else if p.ptype == @wire.param_object_property_filter {
      upsert_prop_filter(g.object_props, prop_t, spec.ranges)
    } else if p.ptype == @wire.param_track_property_filter {
      upsert_prop_filter(g.track_props, prop_t, spec.ranges)
    }
  }

  if sets.is_empty() {
    return Ok((None, true))
  }
  if sets.length() > max_active_filter_sets {
    return Err(@wire.req_err_invalid_filter)
  }

  let mut total_ranges = 0
  let mut has_obj = false
  let mut has_trk_prop = false
  for s in sets {
    total_ranges += s.range_count()
    if s.has_object_predicates() {
      has_obj = true
    }
    if !s.track_props.is_empty() {
      has_trk_prop = true
    }
  }
  if total_ranges > max_filter_ranges {
    return Err(@wire.req_err_invalid_filter)
  }
  Ok(
    (
      Some({
        sets,
        has_object_filters: has_obj,
        has_track_prop_filters: has_trk_prop,
      }),
      true,
    ),
  )
}

///|
/// Validate any nested `FILL_PARAMETERS (0x23)` Range Filters merged against the subscription's
/// compiled `base` Range Filters (`draft-23` §3.4 Fill Semantics).
fn validate_fill_range_filters(
  params : Array[@wire.MessageParam],
  base : CompiledFilterSet?,
  max_filter_ranges : Int32,
) -> Result[Unit, UInt64] {
  for p in params {
    if p.ptype == @wire.param_fill_parameters && p.value is @wire.Nested(inner) {
      match
        compile_or_update_range_filters(
          inner,
          base,
          max_filter_ranges,
          allow_track_prop=false,
          allow_remove=false,
        ) {
        Ok(_) => ()
        Err(code) => return Err(code)
      }
    }
  }
  Ok(())
}

///|
/// Zero-allocation check whether `raw_props` carries even property `target_prop` (either in
/// top-level mutable properties or inside `IMMUTABLE_PROPERTIES 0x0B` per `draft-23` §10.7)
/// whose integer value lies inside `ranges`.
fn raw_props_match_one(
  raw_props : BytesView,
  target_prop : UInt64,
  ranges : Array[@wire.FilterRange],
) -> Bool {
  if raw_props.length() == 0 {
    return false
  }
  let mut matched = false
  let mut ok = true
  @wire.each_kvp(raw_props, @wire.err_malformed_message, fn(
    k,
    v,
    bv,
  ) raise @wire.WireError {
    if k == target_prop && ranges_contain(ranges, v) {
      matched = true
    } else if k == @wire.prop_immutable_properties {
      @wire.each_kvp(bv, @wire.err_malformed_message, fn(ik, iv, _) {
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

///|
/// Evaluate compiled Range Filters (`0x25..0x28`) against an object (`OR` across sets, `AND` inside set).
fn CompiledFilterSet::matches_object(
  self : CompiledFilterSet,
  subgroup_id : UInt64,
  object_id : UInt64,
  eff_pub_prio : Byte,
  raw_props : BytesView,
) -> Bool {
  if !self.has_object_filters {
    return true
  }
  let prio_u64 = eff_pub_prio.to_int().to_uint64()
  for i = 0; i < self.sets.length(); i = i + 1 {
    let g = self.sets[i]
    if !g.has_object_predicates() {
      // An active set with zero object predicates imposes no object constraints -> TRUE.
      return true
    }
    if g.subgroup is Some(sr) && !ranges_contain(sr, subgroup_id) {
      continue
    }
    if g.object_id is Some(or) && !ranges_contain(or, object_id) {
      continue
    }
    if g.priority is Some(pr) && !ranges_contain(pr, prio_u64) {
      continue
    }
    let mut props_ok = true
    for j = 0; j < g.object_props.length(); j = j + 1 {
      let pf = g.object_props[j]
      if !raw_props_match_one(raw_props, pf.property_type, pf.ranges) {
        props_ok = false
        break
      }
    }
    if props_ok {
      return true
    }
  }
  false
}

///|
fn track_props_match_one(
  track_props : Array[@wire.KeyValuePair],
  target_prop : UInt64,
  ranges : Array[@wire.FilterRange],
) -> Bool {
  for k = 0; k < track_props.length(); k = k + 1 {
    match track_props[k] {
      IntPair(pk, pv) if pk == target_prop && ranges_contain(ranges, pv) =>
        return true
      BytesPair(pk, raw) if pk == @wire.prop_immutable_properties => {
        let mut hit = false
        let mut ok = true
        @wire.each_kvp(raw[:], @wire.err_malformed_message, fn(ik, iv, _) {
          if ik == target_prop && ranges_contain(ranges, iv) {
            hit = true
          }
        }) catch {
          _ => ok = false
        }
        if ok && hit {
          return true
        }
      }
      _ => ()
    }
  }
  false
}

///|
fn FilterSetGroup::matches_track(
  self : FilterSetGroup,
  track_props : Array[@wire.KeyValuePair],
) -> Bool {
  for j = 0; j < self.track_props.length(); j = j + 1 {
    let pf = self.track_props[j]
    if !track_props_match_one(track_props, pf.property_type, pf.ranges) {
      return false
    }
  }
  true
}

///|
/// Evaluate `TRACK_PROPERTY_FILTER (0x29)` against a track's published Track Properties.
/// Under `draft-23` §3.4: `Pass(T) = OR_g TrackPred_g(T)` (where empty `g.track_props` => `true`).
fn CompiledFilterSet::matches_track_properties(
  self : CompiledFilterSet,
  track_props : Array[@wire.KeyValuePair],
) -> Bool {
  if !self.has_track_prop_filters || self.sets.is_empty() {
    return true
  }
  for i = 0; i < self.sets.length(); i = i + 1 {
    if self.sets[i].matches_track(track_props) {
      return true
    }
  }
  false
}

///|
/// Project `SUBSCRIBE_TRACKS` parameters onto a specific matched track's `track_props`, keeping
/// only object Range Filters belonging to `SetID`s whose `TRACK_PROPERTY_FILTER` matched `track_props`
/// (or omitting object Range Filters altogether if any matched `SetID` has no object constraints).
fn project_subscribe_tracks_params_for_track(
  base_fwd_params : Array[@wire.MessageParam],
  track_filter : CompiledFilterSet?,
  track_props : Array[@wire.KeyValuePair],
) -> Array[@wire.MessageParam] {
  guard track_filter is Some(rf) && rf.has_track_prop_filters else {
    return base_fwd_params
  }
  let matched_sets : Array[Byte] = []
  for i = 0; i < rf.sets.length(); i = i + 1 {
    let g = rf.sets[i]
    if g.matches_track(track_props) {
      if !g.has_object_predicates() {
        // `TrackPred_g(T) && true == true` -> all objects of this track pass!
        let stripped : Array[@wire.MessageParam] = []
        for p in base_fwd_params {
          if !@wire.is_range_filter_param(p.ptype) {
            stripped.push(p)
          }
        }
        return stripped
      }
      matched_sets.push(g.set_id)
    }
  }
  let out : Array[@wire.MessageParam] = []
  for p in base_fwd_params {
    if @wire.is_range_filter_param(p.ptype) {
      if p.value is @wire.LenBytes(raw) &&
        raw.length() > 0 &&
        matched_sets.contains(raw[0]) {
        out.push(p)
      }
    } else {
      out.push(p)
    }
  }
  out
}
