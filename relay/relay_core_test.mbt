///|
/// Unit tests for `SlotMap`, `ObjLocation`, `LocationFilter`, `NamespaceTrie`,
/// `GlobalCacheBudget` / `TrackCache` (O(1) ring + LRU + compliant FETCH),
/// and `PeerPacer` (zero-alloc ring, streaming chunks, §11.3.2 gap reset/reopen).

///|
fn mk_ns(parts : Array[Bytes]) -> @wire.TrackNamespace {
  { parts, }
}

///|
fn mk_track(parts : Array[Bytes], name : Bytes) -> @wire.FullTrackName {
  { track_ns: { parts, }, name, }
}

///|
fn mk_loc_video_props(
  ts : UInt64,
  independent : Bool,
  discardable : Bool,
  tid : Byte,
) -> Bytes {
  let b0 = @loc.frame_marking_byte0(
    start_of_frame=true,
    end_of_frame=true,
    independent~,
    discardable~,
    base_layer_sync=independent,
    temporal_id=tid,
  )
  let mark = Bytes::from_array([b0])
  let meta = try! @loc.LocFastMeta::build(
    timescale=90000UL,
    timestamp=ts,
    marking=mark[:],
  )
  let buf = Buffer(capacity=64)
  try! @loc.encode_loc_properties(buf, meta)
  buf.to_bytes()
}

///|
fn mk_loc_audio_props(ts : UInt64, vad : Bool, dbov : Byte) -> Bytes {
  let lvl = if vad {
    (0x80 | (dbov.to_int() & 0x7F)).to_byte()
  } else {
    (dbov.to_int() & 0x7F).to_byte()
  }
  let meta = try! @loc.LocFastMeta::build(
    timescale=48000UL,
    timestamp=ts,
    audio_level=lvl,
  )
  let buf = Buffer(capacity=64)
  try! @loc.encode_loc_properties(buf, meta)
  buf.to_bytes()
}

///|
fn mk_fast_obj(
  tid : @relay.TrackId,
  group_id : UInt64,
  subgroup_id : UInt64,
  object_id : UInt64,
  props : Bytes,
  payload : Bytes,
  arrival_ms : UInt64,
  delivery~ : @wire.Delivery = @wire.Subgroup,
  priority~ : Byte = b'\x80',
  status~ : UInt64 = @wire.obj_status_normal,
  first_obj~ : Bool = object_id == 0UL,
  eog~ : Bool = false,
) -> @relay.FastObjectRef {
  let meta = if props.length() > 0 {
    @loc.parse_loc_properties(props[:]) catch {
      _ => @loc.LocFastMeta::empty()
    }
  } else {
    @loc.LocFastMeta::empty()
  }
  {
    track_id: tid,
    delivery,
    group_id,
    subgroup_id,
    object_id,
    priority,
    default_priority: false,
    status,
    subgroup_first_object: first_obj,
    subgroup_end_of_group: eog,
    meta,
    raw_props: props[:],
    payload_len: payload.length(),
    offset: 0,
    payload: payload[:],
    arrival_ms,
  }
}

///|
fn make_payload(len : Int32, fill : Byte) -> Bytes {
  Bytes::make(len, fill)
}

///|
fn join_wire_piece(prefix : BytesView, payload : BytesView) -> Bytes {
  let buf = Buffer(capacity=prefix.length() + payload.length())
  buf.write_bytesview(prefix)
  buf.write_bytesview(payload)
  buf.to_bytes()
}

// ===========================================================================
// 1. SlotMap, Safe Arithmetic, Keyframe Detection & LocationFilter
// ===========================================================================

///|
test "slotmap insert_with get remove reuse" {
  let m : @relay.SlotMap[Int32] = @relay.SlotMap::new(capacity=4, max_slots=8)
  assert_true(m.is_empty())
  let k1 = m.insert_with(fn(k) { k.idx + 10 }).unwrap()
  let k2 = m.insert(20).unwrap()
  assert_eq(m.length(), 2)
  assert_eq(m.get(k1), Some(10))
  assert_eq(m.get(k2), Some(20))
  assert_eq(m.remove(k1), Some(10))
  assert_eq(m.length(), 1)
  assert_eq(m.get(k1), None)
  let k3 = m.insert(30).unwrap()
  assert_eq(k3.idx, k1.idx)
  assert_eq(m.get(k3), Some(30))
}

///|
test "slotmap generation prevents ABA stale access" {
  let m : @relay.SlotMap[String] = @relay.SlotMap::new(capacity=2, max_slots=4)
  let old_key = m.insert("first").unwrap()
  ignore(m.remove(old_key))
  let new_key = m.insert("second").unwrap()
  assert_eq(old_key.idx, new_key.idx)
  assert_true(old_key.gen != new_key.gen)
  assert_false(m.contains(old_key))
  assert_eq(m.get(old_key), None)
  assert_eq(m.remove(old_key), None)
  assert_eq(m.get(new_key), Some("second"))
}

///|
test "slotmap enforces max_slots cap and each visits only live entries" {
  let m : @relay.SlotMap[Int32] = @relay.SlotMap::new(capacity=2, max_slots=3)
  let k1 = m.insert(1).unwrap()
  let k2 = m.insert(2).unwrap()
  let _ = m.insert(3).unwrap()
  assert_eq(m.insert(4), None)
  ignore(m.remove(k2))
  let mut sum = 0
  let mut count = 0
  let mut all_live = true
  m.each(fn(k, v) {
    if !m.contains(k) {
      all_live = false
    }
    sum += v
    count += 1
  })
  assert_true(all_live)
  assert_true(m.contains(k1))
  assert_eq(count, 2)
  assert_eq(sum, 4)
}

///|
test "checked_accounted_bytes prevents 32-bit signed overflow" {
  // Two 0x7FFF_FFFF lengths summed in Int32 would wrap negative; Int64 stays exact.
  let huge = @relay.checked_accounted_bytes(0x7FFF_FFFF, 0x7FFF_FFFF, 96)
  assert_eq(huge, 4_294_967_390L)
  assert_eq(@relay.checked_accounted_bytes(-10, -20, 16), 16L)
}

///|
test "is_keyframe_object trusts LOC Independent=0 even on Object 0 (anti-artifact)" {
  let p_dep_obj0 = mk_loc_video_props(1000UL, false, false, b'\x00')
  let meta_dep = try! @loc.parse_loc_properties(p_dep_obj0[:])
  // Object 0 with explicit LOC Independent=0 MUST NOT be treated as a keyframe!
  assert_false(@relay.is_keyframe_object(meta_dep, 0UL, 0UL))

  let p_ind_obj5 = mk_loc_video_props(2000UL, true, false, b'\x00')
  let meta_ind = try! @loc.parse_loc_properties(p_ind_obj5[:])
  assert_true(@relay.is_keyframe_object(meta_ind, 1UL, 5UL))

  // Without LOC video marking, fallback is (subgroup_id == 0 && object_id == 0).
  assert_true(@relay.is_keyframe_object(@loc.LocFastMeta::empty(), 0UL, 0UL))
  assert_false(@relay.is_keyframe_object(@loc.LocFastMeta::empty(), 1UL, 0UL))
  assert_false(@relay.is_keyframe_object(@loc.LocFastMeta::empty(), 0UL, 1UL))
}

///|
test "location filter resolves all draft-23 forms and rejects invalid" {
  let f_none : @wire.LocationFilter = {
    filter_type: @wire.loc_filter_none,
    start_group: 0UL,
    start_object: 0UL,
    end_group_delta: 0UL,
    end_object: 0UL,
  }
  let loc = @relay.ObjLocation::some(10UL, 5UL)
  let r_none = @relay.resolve_location_filter(f_none, loc).unwrap()
  assert_true(r_none.matches(0UL, 0UL))
  assert_true(r_none.matches(999UL, 999UL))

  let r_rel0 = @relay.resolve_location_filter(
    {
      ..f_none,
      filter_type: @wire.loc_filter_relative_start,
      start_group: 0UL,
    },
    loc,
  ).unwrap()
  assert_false(r_rel0.matches(10UL, 99UL))
  assert_true(r_rel0.matches(11UL, 0UL))

  let r_rel1 = @relay.resolve_location_filter(
    {
      ..f_none,
      filter_type: @wire.loc_filter_relative_start,
      start_group: 1UL,
    },
    loc,
  ).unwrap()
  assert_false(r_rel1.matches(9UL, 99UL))
  assert_true(r_rel1.matches(10UL, 0UL))

  let r_rng = @relay.resolve_location_filter(
    {
      filter_type: @wire.loc_filter_absolute_range,
      start_group: 3UL,
      start_object: 2UL,
      end_group_delta: 0UL,
      end_object: 5UL,
    },
    loc,
  ).unwrap()
  assert_false(r_rng.matches(3UL, 1UL))
  assert_true(r_rng.matches(3UL, 2UL))
  assert_true(r_rng.matches(3UL, 5UL))
  assert_false(r_rng.matches(3UL, 6UL))

  assert_eq(
    @relay.resolve_location_filter(
      {
        filter_type: @wire.loc_filter_absolute_range,
        start_group: 3UL,
        start_object: 5UL,
        end_group_delta: 0UL,
        end_object: 2UL,
      },
      loc,
    ),
    None,
  )
  assert_eq(
    @relay.resolve_location_filter(
      { ..f_none, filter_type: 0x99UL, },
      @relay.ObjLocation::none(),
    ),
    None,
  )
}

// ===========================================================================
// 2. NamespaceTrie (bounded + reserved '.' rejection)
// ===========================================================================

///|
fn mk_peer_id(idx : Int32) -> @relay.PeerId {
  { key: { idx, gen: 1U, }, }
}

///|
test "trie longest-prefix matching, reserved '.' rejection, and max_entries cap" {
  let trie = @relay.NamespaceTrie::new(max_entries=4)
  let p_root = mk_peer_id(1)
  let p_org = mk_peer_id(2)
  let p_room = mk_peer_id(3)
  // §2.4.3: reserved `[b"."]` rejected!
  assert_false(trie.register_publisher(mk_ns([b"."]), p_root))
  assert_false(trie.register_publisher(mk_ns([b".", b"sub"]), p_root))
  assert_false(trie.register_subscriber(mk_ns([b"."]), p_root, 0UL))

  // Note: `[b".ext"]` starts with '.' but is NOT exact `b"."` -> allowed by §2.4.3!
  assert_true(trie.register_publisher(mk_ns([b".ext"]), p_root))
  assert_true(trie.register_publisher(mk_ns([]), p_root))
  assert_true(trie.register_publisher(mk_ns([b"lunacast"]), p_org))
  assert_true(
    trie.register_publisher(mk_ns([b"lunacast", b"room", b"42"]), p_room),
  )
  // 5th entry exceeds max_entries=4!
  assert_false(trie.register_publisher(mk_ns([b"extra"]), p_room))

  let matched = trie.match_publishers(
    mk_ns([b"lunacast", b"room", b"42", b"alice"]),
  )
  assert_eq(matched, [p_room, p_org, p_root])
}

///|
test "trie match_subscribers, each_published_under, and remove_peer pruning" {
  let trie = @relay.NamespaceTrie::new()
  let s_root = mk_peer_id(10)
  let s_mid = mk_peer_id(11)
  assert_true(trie.register_subscriber(mk_ns([]), s_root, 1UL))
  assert_true(trie.register_subscriber(mk_ns([b"lunacast", b"v1"]), s_mid, 2UL))
  assert_true(
    trie.register_publisher(mk_ns([b"lunacast", b"v1", b"r7"]), mk_peer_id(1)),
  )

  let hits : Array[(@relay.PeerId, UInt64, @wire.TrackNamespace)] = []
  trie.match_subscribers(mk_ns([b"lunacast", b"v1", b"r7"]), fn(sub, suffix) {
    hits.push((sub.peer, sub.request_id, suffix))
  })
  assert_eq(hits, [
    (s_root, 1UL, mk_ns([b"lunacast", b"v1", b"r7"])),
    (s_mid, 2UL, mk_ns([b"r7"])),
  ])

  let sub_pubs : Array[@wire.TrackNamespace] = []
  trie.each_published_under(mk_ns([b"lunacast"]), fn(suf, _) {
    sub_pubs.push(suf)
  })
  assert_eq(sub_pubs, [mk_ns([b"v1", b"r7"])])

  let withdrawn : Array[@wire.TrackNamespace] = []
  trie.remove_peer(mk_peer_id(1), fn(ns) { withdrawn.push(ns) })
  assert_eq(withdrawn, [mk_ns([b"lunacast", b"v1", b"r7"])])
  assert_eq(trie.publisher_count(), 0)
}

// ===========================================================================
// 3. GroupCache & GlobalCacheBudget (O(1) ring + O(1) LRU + draft-23 FETCH)
// ===========================================================================

///|
test "audio cache disabled keeps 0 bytes and skips budget registration" {
  let budget = @relay.GlobalCacheBudget::new(1024L * 1024L)
  let tid : @relay.TrackId = { key: { idx: 0, gen: 1U, }, }
  let cache = @relay.TrackCache::new(tid, Disabled, 0, 128, budget)
  assert_eq(budget.registered_tracks(), 0)
  let props = mk_loc_audio_props(1000UL, true, b'\x10')
  assert_false(
    cache.insert(
      mk_fast_obj(tid, 1UL, 0UL, 0UL, props, make_payload(160, b'\xAA'), 10UL),
    ),
  )
  assert_eq(cache.bytes_used(), 0L)
  assert_eq(budget.total_bytes(), 0L)
  assert_eq(cache.largest_location(), Some((1UL, 0UL)))
}

///|
test "video keyframe-only cache evicts older groups and preserves object 0" {
  let budget = @relay.GlobalCacheBudget::new(1024L * 1024L)
  let tid : @relay.TrackId = { key: { idx: 1, gen: 1U, }, }
  let cache = @relay.TrackCache::new(tid, KeyframeOnly, 2400, 64, budget)
  let p_kf = mk_loc_video_props(1000UL, true, false, b'\x00')
  let p_dl = mk_loc_video_props(1033UL, false, true, b'\x01')
  assert_true(
    cache.insert(
      mk_fast_obj(tid, 1UL, 0UL, 0UL, p_kf, make_payload(1000, b'\x01'), 10UL),
    ),
  )
  assert_true(
    cache.insert(
      mk_fast_obj(tid, 1UL, 0UL, 1UL, p_dl, make_payload(1000, b'\x02'), 43UL),
    ),
  )
  assert_false(
    cache.insert(
      mk_fast_obj(tid, 1UL, 0UL, 2UL, p_dl, make_payload(1000, b'\x03'), 76UL),
    ),
  )
  let oids : Array[UInt64] = []
  ignore(cache.each_latest_keyframe_group(fn(o) { oids.push(o.object_id) }))
  assert_eq(oids, [0UL, 1UL])

  assert_true(
    cache.insert(
      mk_fast_obj(tid, 2UL, 0UL, 0UL, p_kf, make_payload(1000, b'\x04'), 100UL),
    ),
  )
  assert_eq(cache.group_count(), 1)
  assert_eq(cache.latest_keyframe_group(), Some(2UL))
}

///|
test "intrusive O(1) LRU evicts least-recently-used track and swap-remove keeps links valid" {
  let budget = @relay.GlobalCacheBudget::new(2300L)
  let t1 : @relay.TrackId = { key: { idx: 1, gen: 1U, }, }
  let t2 : @relay.TrackId = { key: { idx: 2, gen: 1U, }, }
  let t3 : @relay.TrackId = { key: { idx: 3, gen: 1U, }, }
  let c1 = @relay.TrackCache::new(t1, KeyframeOnly, 4096, 64, budget)
  let c2 = @relay.TrackCache::new(t2, KeyframeOnly, 4096, 64, budget)
  let c3 = @relay.TrackCache::new(t3, KeyframeOnly, 4096, 64, budget)

  assert_true(
    c1.insert(
      mk_fast_obj(t1, 1UL, 0UL, 0UL, b"", make_payload(1000, b'\x01'), 1UL),
    ),
  )
  assert_true(
    c2.insert(
      mk_fast_obj(t2, 1UL, 0UL, 0UL, b"", make_payload(1000, b'\x02'), 2UL),
    ),
  )
  // Read-touch c1 -> c2 is now LRU head!
  ignore(c1.each_latest_keyframe_group(fn(_) { () }))
  assert_true(
    c3.insert(
      mk_fast_obj(t3, 1UL, 0UL, 0UL, b"", make_payload(1000, b'\x03'), 3UL),
    ),
  )
  assert_eq(c2.bytes_used(), 0L)
  assert_true(c1.bytes_used() > 0L)
  assert_true(c3.bytes_used() > 0L)
  assert_true(budget.total_bytes() <= 2300L)

  // Unregister middle/first slot and verify remaining LRU links stay intact.
  c1.clear_and_unregister()
  c2.clear_and_unregister()
  c3.clear_and_unregister()
  assert_eq(budget.total_bytes(), 0L)
  assert_eq(budget.registered_tracks(), 0)
}

///|
test "cache FETCH enforces draft-23 §3.2: invalid_range, empty header, clipped EOG, EndOfTrack, and Unknown gap" {
  let budget = @relay.GlobalCacheBudget::new(1024L * 1024L)
  let tid : @relay.TrackId = { key: { idx: 0, gen: 1U, }, }
  let c = @relay.TrackCache::new(tid, Windowed, 1200, 64, budget)

  // 1. Empty track -> INVALID_RANGE (0x11)
  let f_all : @wire.LocationFilter = {
    filter_type: @wire.loc_filter_none,
    start_group: 0UL,
    start_object: 0UL,
    end_group_delta: 0UL,
    end_object: 0UL,
  }
  let b0 = Buffer(capacity=32)
  let r_empty : Result[Int32, @wire.WireError] = Ok(
    c.encode_fetch_stream(1UL, f_all, false, b0),
  ) catch {
    e => Err(e)
  }
  guard r_empty is Err(e0) else { fail("expected empty track INVALID_RANGE") }
  assert_eq(e0.code(), @wire.req_err_invalid_range)

  // Populate Groups 0, 1, 2 (cap=1200B evicts Group 0 -> Unknown gap on Group 0!).
  assert_true(
    c.insert(
      mk_fast_obj(tid, 0UL, 0UL, 0UL, b"", make_payload(450, b'\x00'), 1UL),
    ),
  )
  assert_true(
    c.insert(
      mk_fast_obj(tid, 1UL, 0UL, 0UL, b"", make_payload(200, b'\x10'), 2UL),
    ),
  )
  assert_true(
    c.insert(
      mk_fast_obj(tid, 1UL, 0UL, 1UL, b"", make_payload(200, b'\x11'), 3UL),
    ),
  )
  assert_true(
    c.insert(
      mk_fast_obj(tid, 1UL, 0UL, 2UL, b"", make_payload(200, b'\x12'), 4UL),
    ),
  )
  // Mark Group 1 complete via EndOfGroup status marker (0x3) -> must NOT become a fake 4th object!
  assert_false(
    c.insert(
      mk_fast_obj(
        tid,
        1UL,
        0UL,
        3UL,
        b"",
        b"",
        5UL,
        status=@wire.obj_status_end_of_group,
      ),
    ),
  )
  // Actually mark Group 1 complete at max_known_oid=2 using subgroup FIN semantics too:
  let c2 = @relay.TrackCache::new(tid, Windowed, 8192, 64, budget)
  assert_true(c2.insert(mk_fast_obj(tid, 10UL, 0UL, 0UL, b"", b"o0", 1UL)))
  assert_true(c2.insert(mk_fast_obj(tid, 10UL, 0UL, 1UL, b"", b"o1", 2UL)))
  assert_true(c2.insert(mk_fast_obj(tid, 10UL, 0UL, 2UL, b"", b"o2", 3UL)))
  c2.mark_group_complete(10UL)

  // 2. Relative filter in FETCH -> INVALID_RANGE (0x11)
  let b_rel = Buffer(capacity=32)
  let r_rel : Result[Int32, @wire.WireError] = Ok(
    c2.encode_fetch_stream(
      2UL,
      {
        ..f_all,
        filter_type: @wire.loc_filter_relative_start,
        start_group: 1UL,
      },
      false,
      b_rel,
    ),
  ) catch {
    e => Err(e)
  }
  guard r_rel is Err(er) else { fail("expected relative filter error") }
  assert_eq(er.code(), @wire.req_err_invalid_range)

  // 3. Clipped partial FETCH [G10:O0..O1] on completed Group 10 (has O0..O2) MUST NOT emit EndOfGroup!
  let b_clip = Buffer(capacity=128)
  let n_clip = try! c2.encode_fetch_stream(
    3UL,
    {
      filter_type: @wire.loc_filter_absolute_range,
      start_group: 10UL,
      start_object: 0UL,
      end_group_delta: 0UL,
      end_object: 1UL,
    },
    false,
    b_clip,
  )
  assert_eq(n_clip, 2)
  let w_clip = b_clip.to_bytes()
  let (_, hlen_clip) = (try! @wire.parse_uni_stream_header(w_clip[:])).unwrap()
  let rdr_clip = @wire.FetchReader::new(3UL)
  let mut clip_saw_eog = false
  try! rdr_clip.feed(w_clip[hlen_clip:], true, fn(ch) {
    if ch.status == @wire.fetch_end_of_group {
      clip_saw_eog = true
    }
  })
  assert_false(clip_saw_eog)

  // 4. Full FETCH [G10:O0..O2] with ended_track=true emits EndOfTrack (0x81)!
  c2.mark_group_complete(10UL, ended_track=true)
  let b_eot = Buffer(capacity=128)
  let n_eot = try! c2.encode_fetch_stream(4UL, f_all, false, b_eot)
  assert_eq(n_eot, 3)
  let w_eot = b_eot.to_bytes()
  let (_, hlen_eot) = (try! @wire.parse_uni_stream_header(w_eot[:])).unwrap()
  let rdr_eot = @wire.FetchReader::new(4UL)
  let mut saw_eot = false
  try! rdr_eot.feed(w_eot[hlen_eot:], true, fn(ch) {
    if ch.status == @wire.fetch_end_of_track {
      saw_eot = true
    }
  })
  assert_true(saw_eot)

  // 5. Valid range matching 0 objects still writes FETCH_HEADER (§3.2.1)!
  assert_true(c2.insert(mk_fast_obj(tid, 12UL, 0UL, 0UL, b"", b"g12", 10UL)))
  let b_zero = Buffer(capacity=32)
  let n_zero = try! c2.encode_fetch_stream(
    5UL,
    {
      filter_type: @wire.loc_filter_absolute_range,
      start_group: 11UL,
      start_object: 0UL,
      end_group_delta: 0UL,
      end_object: 5UL,
    },
    false,
    b_zero,
  )
  assert_eq(n_zero, 0)
  let w_zero = b_zero.to_bytes()
  let (zhdr, zlen) = (try! @wire.parse_uni_stream_header(w_zero[:])).unwrap()
  assert_eq(zhdr, @wire.FetchStream(5UL))
  assert_eq(zlen, w_zero.length())

  // 6. Evicted prefix on `c` emits EndOfUnknownRange (0x10C)!
  assert_true(
    c.insert(
      mk_fast_obj(tid, 2UL, 0UL, 0UL, b"", make_payload(450, b'\x20'), 6UL),
    ),
  )
  let b_unk = Buffer(capacity=256)
  let _ = try! c.encode_fetch_stream(6UL, f_all, false, b_unk)
  let w_unk = b_unk.to_bytes()
  let (_, hlen_unk) = (try! @wire.parse_uni_stream_header(w_unk[:])).unwrap()
  let rdr_unk = @wire.FetchReader::new(6UL)
  let mut saw_unknown = false
  try! rdr_unk.feed(w_unk[hlen_unk:], true, fn(ch) {
    if ch.status == @wire.fetch_end_of_unknown_range {
      saw_unknown = true
    }
  })
  assert_true(saw_unknown)
}

// ===========================================================================
// 4. PeerPacer (zero-alloc poll_next, §11.3.2 gap reset+reopen, watermarks)
// ===========================================================================

///|
test "pacer schedules audio before video and honors group order descending" {
  let pacer = @relay.PeerPacer::new()
  let t_vid : @relay.TrackId = { key: { idx: 0, gen: 1U, }, }
  let t_aud : @relay.TrackId = { key: { idx: 1, gen: 1U, }, }
  assert_eq(
    pacer.enqueue(
      mk_fast_obj(t_vid, 1UL, 0UL, 0UL, b"", b"vid-g1", 10UL),
      0UL,
      Video,
      b'\x80',
      b'\x80',
      Descending,
      10UL,
    ),
    Enqueued,
  )
  assert_eq(
    pacer.enqueue(
      mk_fast_obj(t_vid, 2UL, 0UL, 0UL, b"", b"vid-g2", 20UL),
      0UL,
      Video,
      b'\x80',
      b'\x80',
      Descending,
      20UL,
    ),
    Enqueued,
  )
  assert_eq(
    pacer.enqueue(
      mk_fast_obj(t_aud, 1UL, 0UL, 0UL, b"", b"aud-g1", 30UL),
      1UL,
      Audio,
      b'\x20',
      b'\x80',
      Ascending,
      30UL,
    ),
    Enqueued,
  )

  let order : Array[Bytes] = []
  while true {
    match pacer.poll_next(30UL) {
      Idle => break
      SendSubgroupObject(payload~, ..) => order.push(payload.to_owned())
      _ => ()
    }
  }
  assert_eq(order, [b"aud-g1", b"vid-g2", b"vid-g1"])
}

///|
test "pacer level 1 drop resets open Subgroup stream and reopens continuation with FIRST_OBJECT=0 (§11.3.2)" {
  let pacer = @relay.PeerPacer::new()
  let t_vid : @relay.TrackId = { key: { idx: 0, gen: 1U, }, }
  let p_kf = mk_loc_video_props(1000UL, true, false, b'\x00')
  let p_disc = mk_loc_video_props(1033UL, false, true, b'\x01')
  let p_base = mk_loc_video_props(1066UL, false, false, b'\x00')

  // Object 0 opens first Subgroup stream (sid1 = 7) and hits 20 KiB low watermark.
  assert_eq(
    pacer.enqueue(
      mk_fast_obj(
        t_vid,
        1UL,
        0UL,
        0UL,
        p_kf,
        make_payload(21_000, b'\x01'),
        100UL,
      ),
      0UL,
      Video,
      b'\x80',
      b'\x80',
      Descending,
      100UL,
    ),
    Enqueued,
  )
  let mut sid1 = 0UL
  let mut s1_bytes = b""
  if pacer.poll_next(100UL)
    is SendSubgroupObject(stream_id~, prefix~, payload~, ..) {
    sid1 = stream_id
    s1_bytes = join_wire_piece(prefix, payload)
  }
  // Object 1 (Discardable=1) dropped at Level 1 while sid1 is clogged -> marks §11.3.2 gap!
  assert_eq(
    pacer.enqueue(
      mk_fast_obj(
        t_vid,
        1UL,
        0UL,
        1UL,
        p_disc,
        make_payload(2000, b'\x02'),
        133UL,
      ),
      0UL,
      Video,
      b'\x80',
      b'\x80',
      Descending,
      133UL,
    ),
    DroppedLevel1,
  )
  // Object 2 (Base non-discardable) enqueued behind the gap.
  assert_eq(
    pacer.enqueue(
      mk_fast_obj(
        t_vid,
        1UL,
        0UL,
        2UL,
        p_base,
        make_payload(2000, b'\x03'),
        166UL,
      ),
      0UL,
      Video,
      b'\x80',
      b'\x80',
      Descending,
      166UL,
    ),
    Enqueued,
  )
  pacer.on_stream_acked(sid1, s1_bytes.length())

  // Next poll MUST first ResetStream(sid1, DELIVERY_TIMEOUT), then emit Object 2 on NEW sid2 with FIRST_OBJECT=0!
  let op_rst = pacer.poll_next(170UL)
  assert_eq(
    op_rst,
    @relay.PacerOp::ResetStream(
      stream_id=sid1,
      code=@wire.reset_delivery_timeout,
    ),
  )
  let mut sid2 = 0UL
  let mut s2_bytes = b""
  if pacer.poll_next(170UL)
    is SendSubgroupObject(stream_id~, prefix~, payload~, ..) {
    sid2 = stream_id
    s2_bytes = join_wire_piece(prefix, payload)
  }
  assert_true(sid2 != sid1)
  let (hdr2, hlen2) = (try! @wire.parse_uni_stream_header(s2_bytes[:])).unwrap()
  guard hdr2 is @wire.Subgroup(sh2) else { fail("expected subgroup header") }
  assert_false(sh2.first_object)
  let rdr2 = @wire.SubgroupReader::new(sh2)
  let mut got_oid = 0UL
  try! rdr2.feed(s2_bytes[hlen2:], true, fn(ch) { got_oid = ch.object_id })
  assert_eq(got_oid, 2UL)
}

///|
test "pacer handles 8,192 zero-byte objects under max_queued_chunks cap without O(Q^2) stall" {
  let pacer = @relay.PeerPacer::new()
  let tid : @relay.TrackId = { key: { idx: 0, gen: 1U, }, }
  for i = 0UL; i < 8_192UL; i = i + 1UL {
    ignore(
      pacer.enqueue(
        mk_fast_obj(tid, 0UL, 0UL, i, b"", b"", 10UL),
        0UL,
        Video,
        b'\x80',
        b'\x80',
        Descending,
        10UL,
      ),
    )
    assert_true(pacer.queued_objects() <= 1024)
    assert_true(pacer.queued_bytes() <= 131_072)
  }
  assert_eq(pacer.queued_objects(), 1024)
  let mut drained = 0
  ignore(pacer.drain(10UL, 64, fn(_) { drained += 1 }))
  assert_eq(drained, 64)
}

///|
test "pacer datagram in-place view round-trips through wire parse_object_datagram" {
  let pacer = @relay.PeerPacer::new()
  let t_aud : @relay.TrackId = { key: { idx: 1, gen: 1U, }, }
  let props = mk_loc_audio_props(48000UL, true, b'\x0C')
  assert_eq(
    pacer.enqueue(
      mk_fast_obj(
        t_aud,
        5UL,
        0UL,
        7UL,
        props,
        b"opus-frame",
        50UL,
        delivery=@wire.Datagram,
        priority=b'\x20',
      ),
      3UL,
      Audio,
      b'\x20',
      b'\x20',
      Ascending,
      50UL,
    ),
    Enqueued,
  )
  guard pacer.poll_next(50UL) is SendDatagram(dg_view) else {
    fail("expected datagram")
  }
  let parsed = (try! @wire.parse_object_datagram(dg_view)).unwrap()
  assert_eq(parsed.track_alias, 3UL)
  assert_eq(parsed.group_id, 5UL)
  assert_eq(parsed.object_id, 7UL)
  assert_eq(parsed.properties.to_owned(), props)
  assert_eq(parsed.data.to_owned(), b"opus-frame")
}

///|
test "TrackCache preserves has_keyframe with MAX_CACHE_DURATION and reconciles on eviction" {
  let budget = @relay.GlobalCacheBudget::new(65536L)
  let tid : @relay.TrackId = { key: { idx: 7, gen: 1U, }, }
  let c_kf = @relay.TrackCache::new(tid, KeyframeOnly, 512, 64, budget)
  c_kf.set_max_cache_duration_ms(60_000UL)

  // Oversized keyframe rejected by reserve_room MUST NOT set has_keyframe = true.
  assert_false(
    c_kf.insert(
      mk_fast_obj(tid, 1UL, 0UL, 0UL, b"", make_payload(600, b'\x41'), 500UL),
    ),
  )
  assert_false(c_kf.has_keyframe())
  assert_eq(c_kf.latest_keyframe_group(), None)

  // First valid keyframe on empty cache with MAX_CACHE_DURATION > 0 and arrival_ms > 0
  // MUST retain has_keyframe = true (regression for pre-insert purge_expired_groups reset).
  assert_true(
    c_kf.insert(mk_fast_obj(tid, 2UL, 0UL, 0UL, b"", b"msf-catalog-v1", 550UL)),
  )
  assert_true(c_kf.has_keyframe())
  assert_eq(c_kf.latest_keyframe_group(), Some(2UL))
  let replayed : Array[Bytes] = []
  assert_eq(
    c_kf.each_latest_keyframe_group(
      fn(o) { replayed.push(o.payload) },
      now_ms=560UL,
    ),
    1,
  )
  assert_eq(replayed, [b"msf-catalog-v1"])

  // Half-expired group where oid=0 keyframe expired past MAX_CACHE_DURATION while trailing delta
  // oid=1 has NOT yet expired MUST NOT emit orphan delta frames without a live keyframe!
  let c_half = @relay.TrackCache::new(tid, KeyframeOnly, 512, 64, budget)
  c_half.set_max_cache_duration_ms(1_000UL)
  assert_true(
    c_half.insert(mk_fast_obj(tid, 5UL, 0UL, 0UL, b"", b"idr", 100UL)),
  )
  assert_true(
    c_half.insert(mk_fast_obj(tid, 5UL, 0UL, 1UL, b"", b"delta", 900UL)),
  )
  let orphan_out : Array[Bytes] = []
  assert_eq(
    c_half.each_latest_keyframe_group(
      fn(o) { orphan_out.push(o.payload) },
      now_ms=1_200UL,
    ),
    0,
  )
  assert_eq(orphan_out, [])

  // Windowed cache evicting its sole keyframe group behind a delta-only group clears has_keyframe.
  let c_win = @relay.TrackCache::new(tid, Windowed, 280, 64, budget)
  assert_true(
    c_win.insert(
      mk_fast_obj(tid, 10UL, 0UL, 0UL, b"", make_payload(120, b'\x11'), 100UL),
    ),
  )
  assert_true(c_win.has_keyframe())
  assert_eq(c_win.latest_keyframe_group(), Some(10UL))
  assert_true(
    c_win.insert(
      mk_fast_obj(tid, 11UL, 0UL, 1UL, b"", make_payload(120, b'\x22'), 110UL),
    ),
  )
  assert_false(c_win.has_keyframe())
  assert_eq(c_win.latest_keyframe_group(), None)
}
