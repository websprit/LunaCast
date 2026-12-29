///|
/// Serve a `FETCH` request (`draft-23` §3.2) from local `GroupCache`, or report `CacheMiss`.
pub fn RelayEngine::handle_fetch(
  self : RelayEngine,
  peer : PeerId,
  req_id : UInt64,
  track : @wire.FullTrackName,
  filter : @wire.LocationFilter,
  descending~ : Bool = false,
  now_ms~ : UInt64 = 0UL,
  params~ : Array[@wire.MessageParam] = [],
  inherit_sub_req_id~ : UInt64? = None,
  buf : Buffer,
) -> FetchResult {
  if is_forbidden_relay_namespace(track.track_ns) {
    return Error(
      code=@wire.req_err_does_not_exist,
      reason="reserved namespace is forbidden",
    )
  }
  if !self.peers.contains(peer.key) {
    return Error(code=@wire.req_err_internal_error, reason="unknown peer")
  }
  // §3.4: a fill on REQUEST_UPDATE inherits the subscription as it
  // stands after this update. Absence and an explicit None differ.
  let mut effective = filter
  let mut desc = descending
  let mut base_rf : CompiledFilterSet? = None
  if inherit_sub_req_id is Some(srid) {
    guard self.find_track(track) is Some(stid) &&
      self.tracks.get(stid.key) is Some(shub) &&
      shub.subs.search_by(b => b.peer_id == peer && b.req_id == srid)
      is Some(index) else {
      return Error(
        code=@wire.req_err_does_not_exist,
        reason="unknown fill subscription",
      )
    }
    let sub = shub.subs[index]
    if sub.paused {
      return ServedFromCache(track_id=stid, objects_written=0)
    }
    base_rf = sub.range_filter
    if @wire.find_param(params, @wire.param_group_order) is None {
      desc = descending || sub.fill_descending
    }
    if filter.filter_type == @wire.loc_filter_none &&
      @wire.find_param(params, @wire.param_location_filter) is None {
      effective = sub.raw_filter
    }
    let largest = shub.cache.largest_obj()
    if !largest.present || effective.filter_type == @wire.loc_filter_next_object {
      return ServedFromCache(track_id=stid, objects_written=0)
    }
    if effective.filter_type == @wire.loc_filter_relative_start {
      let range = resolve_location_filter(effective, largest).unwrap()
      if range.start_group > largest.group {
        return ServedFromCache(track_id=stid, objects_written=0)
      }
      effective = {
        ..effective,
        filter_type: @wire.loc_filter_absolute_start,
        start_group: range.start_group,
        start_object: 0UL,
      }
    }
  } else if filter.filter_type == @wire.loc_filter_relative_start ||
    filter.filter_type == @wire.loc_filter_next_object {
    return Error(
      code=@wire.req_err_invalid_range,
      reason="FETCH forbids relative LOCATION_FILTER",
    )
  }
  let fetch_rf = match
    compile_or_update_range_filters(
      params,
      base_rf,
      self.config.max_filter_ranges,
      allow_track_prop=false,
      allow_remove=false,
    ) {
    Ok((rf, _)) => rf
    Err(code) =>
      return Error(code~, reason="invalid FETCH Range Filter parameter")
  }
  guard self.find_track(track) is Some(tid) else {
    let upstream = self.find_upstream_publisher(track.track_ns, peer)
    if upstream.is_valid() {
      self.telemetry.cache_misses += 1UL
      return CacheMiss(track_id=TrackId::invalid(), upstream_peer=upstream)
    }
    return Error(
      code=@wire.req_err_does_not_exist,
      reason="unknown track for FETCH",
    )
  }
  guard self.tracks.get(tid.key) is Some(hub) else {
    return Error(code=@wire.req_err_internal_error, reason="missing track hub")
  }
  if hub.muted {
    return Error(code=@wire.req_err_unauthorized, reason="track is muted")
  }
  let has_upstream = hub.publisher_peer.is_valid() && hub.publisher_peer != peer
  if hub.cache.mode() == Disabled && hub.kind == Audio {
    return Error(
      code=@wire.req_err_not_supported,
      reason="live audio cannot be fetched",
    )
  }
  if hub.cache.mode() == Disabled && has_upstream {
    self.telemetry.cache_misses += 1UL
    return CacheMiss(track_id=tid, upstream_peer=hub.publisher_peer)
  }
  // Validate syntactic range legality before deciding between local cache and upstream FETCH proxy.
  let local_largest = hub.cache.largest_obj()
  guard resolve_location_filter(effective, local_largest)
    is Some(resolved_range) else {
    return Error(
      code=@wire.req_err_invalid_range,
      reason="FETCH range/filter error",
    )
  }
  if !local_largest.present {
    if has_upstream {
      self.telemetry.cache_misses += 1UL
      return CacheMiss(track_id=tid, upstream_peer=hub.publisher_peer)
    }
    return Error(
      code=@wire.req_err_invalid_range,
      reason="FETCH on track with no published objects",
    )
  }
  if resolved_range.has_start &&
    compare_location(
      resolved_range.start_group,
      resolved_range.start_object,
      local_largest.group,
      local_largest.object,
    ) >
    0 {
    if has_upstream {
      self.telemetry.cache_misses += 1UL
      return CacheMiss(track_id=tid, upstream_peer=hub.publisher_peer)
    }
    return Error(
      code=@wire.req_err_invalid_range,
      reason="FETCH Start Location exceeds Largest Object",
    )
  }
  // A cached suffix alone cannot satisfy an explicit earlier start. Proxy
  // the whole request so response order and bounds are applied exactly once.
  if has_upstream && hub.cache.starts_before_window(resolved_range, now_ms) {
    self.telemetry.cache_misses += 1UL
    return CacheMiss(track_id=tid, upstream_peer=hub.publisher_peer)
  }
  let predicate = fn(o : CachedObject) -> Bool {
    match fetch_rf {
      None => true
      Some(rf) =>
        rf.matches_object(
          o.subgroup_id,
          o.object_id,
          o.priority,
          o.raw_props[:],
        )
    }
  }
  let res : Result[Int32, @wire.WireError] = Ok(
    hub.cache.encode_fetch_stream(
      req_id,
      effective,
      desc,
      buf,
      now_ms~,
      predicate~,
    ),
  ) catch {
    e => Err(e)
  }
  match res {
    Ok(n) =>
      if n > 0 {
        self.telemetry.cache_hits += 1UL
        ServedFromCache(track_id=tid, objects_written=n)
      } else if now_ms > 0UL &&
        hub.cache.max_cache_duration_ms() > 0UL &&
        (
          hub.cache.has_evicted_in_range(resolved_range) ||
          hub.cache.query_range(resolved_range, desc, _ => (), now_ms=0UL) > 0
        ) {
        // Matched cached objects existed locally but expired past MAX_CACHE_DURATION (§10.3).
        self.telemetry.cache_hits += 1UL
        ServedFromCache(track_id=tid, objects_written=0)
      } else if has_upstream {
        buf.reset()
        self.telemetry.cache_misses += 1UL
        CacheMiss(track_id=tid, upstream_peer=hub.publisher_peer)
      } else {
        self.telemetry.cache_hits += 1UL
        ServedFromCache(track_id=tid, objects_written=n)
      }
    Err(e) => {
      let req_code = if e.code() == @wire.req_err_invalid_range {
        @wire.req_err_invalid_range
      } else {
        @wire.req_err_internal_error
      }
      Error(code=req_code, reason="FETCH range/filter error")
    }
  }
}
