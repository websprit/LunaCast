///|
/// A single archived subgroup object. Payload and properties stay shared until serialization.
pub(all) struct FetchObject {
  group_id : UInt64
  subgroup_id : UInt64
  object_id : UInt64
  properties : Bytes
  payload : Bytes
}

///|
/// The publisher may use request parameters to narrow its lookup. The client
/// checks the result against FETCH filters before it accepts the request.
pub fn MoqtClient::set_fetch_object_responder(
  self : MoqtClient,
  f : (@wire.FullTrackName, UInt64, Array[@wire.MessageParam]) -> Array[
    FetchObject,
  ],
) -> Unit {
  self.fetch_responder = Some(f)
}

///|
priv struct FetchSelection {
  location : @wire.LocationFilter?
  descending : Bool
  sets : Map[Byte, Array[@wire.RangeFilterSpec]]
}

///|
fn FetchSelection::parse(
  params : Array[@wire.MessageParam],
) -> FetchSelection raise @wire.WireError {
  let mut location = None
  let mut descending = false
  let sets : Map[Byte, Array[@wire.RangeFilterSpec]] = Map([])
  let mut remaining = 16
  for p in params {
    if p.ptype == @wire.param_location_filter {
      guard p.value is @wire.LocFilter(f) else {
        raise @wire.WireError(
          @wire.req_err_invalid_range, "missing FETCH location",
        )
      }
      if f.filter_type == @wire.loc_filter_absolute_group_end ||
        f.filter_type == @wire.loc_filter_absolute_range {
        if f.end_group_delta > 0xFFFF_FFFF_FFFF_FFFFUL - f.start_group ||
          (
            f.filter_type == @wire.loc_filter_absolute_range &&
            f.end_group_delta == 0UL &&
            f.end_object < f.start_object
          ) {
          raise @wire.WireError(
            @wire.req_err_invalid_range, "invalid FETCH end",
          )
        }
      } else if f.filter_type != @wire.loc_filter_absolute_start &&
        f.filter_type != @wire.loc_filter_none {
        raise @wire.WireError(
          @wire.req_err_invalid_range, "relative FETCH location",
        )
      }
      location = Some(f)
    } else if p.ptype == @wire.param_group_order {
      descending = p.value is @wire.U8(order) &&
        order == @wire.group_order_descending
    } else if @wire.is_range_filter_param(p.ptype) {
      guard p.ptype != @wire.param_track_property_filter &&
        p.value is @wire.LenBytes(b) else {
        raise @wire.WireError(
          @wire.req_err_invalid_filter, "invalid FETCH filter",
        )
      }
      let spec = @wire.decode_range_filter(p.ptype, b[:], max_ranges=remaining)
      let set = sets.get(spec.set_id).unwrap_or([])
      if spec.is_remove ||
        set.any(s => {
          s.param_type == spec.param_type &&
          s.property_type == spec.property_type
        }) ||
        (set.is_empty() && sets.length() >= 8) {
        raise @wire.WireError(
          @wire.req_err_invalid_filter, "invalid FETCH filter set",
        )
      }
      remaining -= spec.ranges.length()
      set.push(spec)
      sets[spec.set_id] = set
    }
  }
  { location, descending, sets, }
}

///|
fn FetchSelection::matches(self : FetchSelection, row : FetchObject) -> Bool {
  if self.location is Some(f) && f.filter_type != @wire.loc_filter_none {
    if row.group_id < f.start_group ||
      (row.group_id == f.start_group && row.object_id < f.start_object) {
      return false
    }
    if f.filter_type != @wire.loc_filter_absolute_start {
      let delta = row.group_id - f.start_group
      if delta > f.end_group_delta ||
        (
          delta == f.end_group_delta &&
          f.filter_type == @wire.loc_filter_absolute_range &&
          row.object_id > f.end_object
        ) {
        return false
      }
    }
  }
  if self.sets.is_empty() {
    return true
  }
  for _, set in self.sets {
    let mut matches = true
    for s in set {
      let ok = if s.param_type == @wire.param_subgroup_filter {
        @wire.ranges_contain(s.ranges, row.subgroup_id)
      } else if s.param_type == @wire.param_objectid_filter {
        @wire.ranges_contain(s.ranges, row.object_id)
      } else if s.param_type == @wire.param_priority_filter {
        @wire.ranges_contain(s.ranges, 128UL)
      } else if s.property_type is Some(prop) {
        @wire.property_in_ranges(row.properties[:], prop, s.ranges)
      } else {
        false
      }
      if !ok {
        matches = false
        break
      }
    }
    if matches {
      return true
    }
  }
  false
}

///|
fn encode_fetch_response(
  request_id : UInt64,
  params : Array[@wire.MessageParam],
  rows : Array[FetchObject],
) -> Bytes raise @wire.WireError {
  let selection = FetchSelection::parse(params)
  let objects = rows.filter(o => selection.matches(o))
  if objects.is_empty() {
    raise @wire.WireError(
      @wire.req_err_invalid_range, "no matching upstream objects",
    )
  }
  // GROUP_ORDER reverses groups only. Object IDs within a group still increase.
  objects.sort_by((a, b) => {
    if a.group_id == b.group_id {
      a.object_id.compare(b.object_id)
    } else if selection.descending {
      b.group_id.compare(a.group_id)
    } else {
      a.group_id.compare(b.group_id)
    }
  })
  let buf = Buffer(capacity=256)
  @wire.encode_fetch_header(buf, request_id)
  let w = @wire.FetchWriter::new(descending=selection.descending)
  for i, o in objects {
    if i > 0 &&
      objects[i - 1].group_id == o.group_id &&
      objects[i - 1].object_id == o.object_id {
      continue
    }
    w.write_object(
      buf,
      o.group_id,
      Some(o.subgroup_id),
      o.object_id,
      b'\x80',
      o.properties[:],
      o.payload[:],
    )
  }
  buf.to_bytes()
}

///|
fn MoqtClient::answer_fetch(
  self : MoqtClient,
  stream_id : UInt64,
  request_id : UInt64,
  track : @wire.FullTrackName,
  params : Array[@wire.MessageParam],
) -> Unit {
  // A cache miss can be forwarded to a live-only publisher. Close the
  // request promptly so the requester need not infer a miss from a timeout.
  guard self.fetch_responder is Some(respond) else {
    ignore(self.moqt.respond_error(stream_id, @wire.req_err_not_supported))
    return
  }
  let rows = respond(track, request_id, params)
  let data = encode_fetch_response(request_id, params, rows) catch {
    e => {
      let code = if e.code() == @wire.req_err_invalid_filter ||
        e.code() == @wire.req_err_invalid_range {
        e.code()
      } else {
        @wire.req_err_internal_error
      }
      ignore(self.moqt.respond_error(stream_id, code))
      return
    }
  }
  if self.moqt.respond_ok(stream_id, fin=true) {
    self.quic.write(self.quic.open_uni(), data, fin=true)
  }
}
