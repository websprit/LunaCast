///|
/// Parsed subscription parameter bundle shared by `SUBSCRIBE`, `SUBSCRIBE_TRACKS`, and `REQUEST_UPDATE`.
priv struct ParsedSubParams {
  sub_priority : Byte
  group_order : GroupOrder
  raw_filter : @wire.LocationFilter
  range : ResolvedRange
  range_filter : CompiledFilterSet?
  paused : Bool
  delivery_timeout_ms : UInt64
  filter_updated : Bool
  has_fill_params : Bool
  new_group_request : UInt64?
}

///|
/// Strict `draft-23` §9.19 parameter parser: `SUBSCRIBER_PRIORITY`, `GROUP_ORDER`, and `PAUSED`
/// MUST carry `U8` values (rejecting wire-illegal `VarInt` encodings).
fn validate_and_parse_params(
  params : Array[@wire.MessageParam],
  init_priority : Byte,
  init_order : GroupOrder,
  largest : ObjLocation,
  init_paused~ : Bool = false,
  init_timeout_ms~ : UInt64 = 0UL,
  init_raw_filter~ : @wire.LocationFilter = {
    filter_type: @wire.loc_filter_none,
    start_group: 0UL,
    start_object: 0UL,
    end_group_delta: 0UL,
    end_object: 0UL,
  },
  init_range~ : ResolvedRange = ResolvedRange::all(),
  init_range_filter~ : CompiledFilterSet? = None,
  max_filter_ranges~ : Int32 = 0,
  allow_group_order~ : Bool = true,
  allow_track_prop~ : Bool = false,
  allow_range_remove~ : Bool = false,
) -> Result[ParsedSubParams, UInt64] {
  let mut sub_priority = init_priority
  let mut group_order = init_order
  let mut paused = init_paused
  let mut obj_timeout = 0UL
  let mut sg_timeout = 0UL
  let mut has_timeout_param = false
  let mut raw_filter = init_raw_filter
  let mut range = init_range
  let mut filter_updated = false
  let mut has_fill_params = false
  let mut new_group_request : UInt64? = None

  for i = 0; i < params.length(); i = i + 1 {
    let p = params[i]
    if p.ptype == @wire.param_subscriber_priority {
      match p.value {
        @wire.U8(v) => sub_priority = v
        _ => return Err(@wire.err_invalid_parameter)
      }
    } else if p.ptype == @wire.param_group_order {
      if !allow_group_order {
        // §5.1: group order of an existing subscription cannot be changed.
        return Err(@wire.err_invalid_parameter)
      }
      match p.value {
        @wire.U8(v) =>
          match GroupOrder::from_byte(v) {
            Some(ord) => group_order = ord
            None => return Err(@wire.err_invalid_parameter)
          }
        _ => return Err(@wire.err_invalid_parameter)
      }
    } else if p.ptype == @wire.param_paused {
      match p.value {
        @wire.U8(v) =>
          if v == b'\x00' {
            paused = false
          } else if v == b'\x01' {
            paused = true
          } else {
            return Err(@wire.err_invalid_parameter)
          }
        _ => return Err(@wire.err_invalid_parameter)
      }
    } else if p.ptype == @wire.param_location_filter {
      match p.value {
        @wire.LocFilter(lf) =>
          match resolve_location_filter(lf, largest) {
            Some(r) => {
              raw_filter = lf
              range = r
              filter_updated = true
            }
            None =>
              return Err(
                if lf.filter_type > @wire.loc_filter_next_object {
                  @wire.err_invalid_parameter
                } else {
                  @wire.req_err_invalid_range
                },
              )
          }
        _ => return Err(@wire.err_invalid_parameter)
      }
    } else if p.ptype == @wire.param_object_delivery_timeout {
      match p.value {
        @wire.VarInt(ms) => {
          obj_timeout = ms
          has_timeout_param = true
        }
        _ => return Err(@wire.err_invalid_parameter)
      }
    } else if p.ptype == @wire.param_subgroup_delivery_timeout {
      match p.value {
        @wire.VarInt(ms) => {
          sg_timeout = ms
          has_timeout_param = true
        }
        _ => return Err(@wire.err_invalid_parameter)
      }
    } else if p.ptype == @wire.param_include_properties {
      match p.value {
        @wire.U8(b'\x00') | @wire.U8(b'\x01') => ()
        _ => return Err(@wire.err_invalid_parameter)
      }
    } else if p.ptype == @wire.param_fill_parameters {
      match p.value {
        @wire.Nested(_) => has_fill_params = true
        _ => return Err(@wire.err_invalid_parameter)
      }
    } else if p.ptype == @wire.param_new_group_request {
      match p.value {
        @wire.VarInt(v) => new_group_request = Some(v)
        _ => return Err(@wire.err_invalid_parameter)
      }
    } else if @wire.is_range_filter_param(p.ptype) {
      // Validated and compiled below via `compile_or_update_range_filters`.
      ()
    }
  }

  let (range_filter, rf_updated) = match
    compile_or_update_range_filters(
      params,
      init_range_filter,
      max_filter_ranges,
      allow_track_prop~,
      allow_remove=allow_range_remove,
    ) {
    Ok(v) => v
    Err(code) => return Err(code)
  }
  if has_fill_params {
    if validate_fill_range_filters(params, range_filter, max_filter_ranges)
      is Err(code) {
      return Err(code)
    }
  }
  if rf_updated {
    filter_updated = true
  }

  let delivery_timeout_ms = if has_timeout_param {
    if obj_timeout > 0UL && sg_timeout > 0UL {
      if obj_timeout < sg_timeout {
        obj_timeout
      } else {
        sg_timeout
      }
    } else if obj_timeout > 0UL {
      obj_timeout
    } else {
      sg_timeout
    }
  } else {
    init_timeout_ms
  }

  Ok({
    sub_priority,
    group_order,
    raw_filter,
    range,
    range_filter,
    paused,
    delivery_timeout_ms,
    filter_updated,
    has_fill_params,
    new_group_request,
  })
}
