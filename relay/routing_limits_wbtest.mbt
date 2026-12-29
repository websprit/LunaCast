///|
fn relay_test_peer(idx : Int32) -> PeerId {
  { key: { idx, gen: 1U, }, }
}

///|
fn relay_test_track(idx : Int32) -> TrackId {
  { key: { idx, gen: 1U, }, }
}

///|
test "slot limits, vacant generations and invalid indexes cannot address a reused peer" {
  let slots = SlotMap::new(max_slots=1)
  let key = slots.insert(42).unwrap()
  let peer : PeerId = { key, }
  let track : TrackId = { key, }
  assert_eq(peer.index(), 0)
  assert_eq(track.index(), 0)
  assert_eq(slots.insert(7), None)
  assert_eq(slots.capacity_used(), 1)
  for invalid in [SlotKey::invalid(), { idx: 1, gen: 1U, }] {
    assert_false(slots.contains(invalid))
    assert_eq(slots.get(invalid), None)
    assert_eq(slots.remove(invalid), None)
  }
  assert_eq(slots.remove(key), Some(42))
  let next = { ..key, gen: key.gen + 1U, }
  assert_eq(slots.remove(next), None)
  assert_eq(slots.insert(9), Some(next))
  assert_eq(slots.get(key), None)
  assert_eq(slots.get(next), Some(9))
  assert_eq(slots.capacity_used(), 1)
}

///|
test "namespace caps and duplicate registrations cannot grow the trie or leak reserved entries" {
  let t = NamespaceTrie::new(max_entries=2)
  let p = relay_test_peer(1)
  let ns : @wire.TrackNamespace = { parts: [b"room"], }
  let deep : @wire.TrackNamespace = {
    parts: Array::make(@wire.max_namespace_fields + 1, b"a"),
  }
  let reserved : @wire.TrackNamespace = { parts: [b".", b"room"], }
  assert_false(namespace_has_prefix(ns, deep))
  assert_false(t.register_subscriber(deep, p, 0UL))
  assert_false(t.register_subscriber(reserved, p, 0UL))
  assert_false(t.unregister_subscriber(ns, p, 0UL))
  assert_false(t.unregister_publisher(ns, p))
  assert_true(t.register_subscriber(ns, p, 1UL))
  assert_false(t.register_subscriber(ns, p, 1UL))
  assert_true(t.unregister_subscriber(ns, p, 1UL))
  assert_true(t.register_publisher(ns, p))
  assert_false(t.register_publisher(ns, p))
  assert_true(t.register_subscriber(ns, p, 2UL))
  assert_false(t.register_subscriber(ns, p, 3UL))
  assert_eq(t.subscriber_count(), 1)
  assert_eq(t.match_publishers(reserved), [])
  let mut hits = 0
  t.match_subscribers(reserved, (_, _) => hits += 1)
  t.each_published_under(reserved, (_, _) => hits += 1)
  assert_eq(hits, 0)
}

///|
fn bounded_filter(
  kind : UInt64,
  group : UInt64,
  delta : UInt64,
) -> @wire.LocationFilter {
  {
    filter_type: kind,
    start_group: group,
    start_object: 0UL,
    end_group_delta: delta,
    end_object: 1UL,
  }
}

///|
test "location ranges at empty, carry and last representable object boundaries" {
  let end = 0xffffffffffffffffUL
  let empty : ObjLocation = { present: false, group: 0UL, object: 0UL, }
  let last : ObjLocation = { present: true, group: end, object: end, }
  let mid : ObjLocation = { present: true, group: 3UL, object: end, }
  assert_eq(GroupOrder::from_byte(0xff), None)
  let relative = bounded_filter(@wire.loc_filter_relative_start, 0UL, 0UL)
  assert_eq(resolve_location_filter(relative, empty).unwrap().start_group, 0UL)
  assert_eq(resolve_location_filter(relative, last).unwrap().start_group, end)
  assert_eq(
    resolve_location_filter({ ..relative, start_group: 7UL, }, mid).unwrap().start_group,
    0UL,
  )
  let next = bounded_filter(@wire.loc_filter_next_object, 0UL, 0UL)
  for (largest, g, o) in [(empty, 0UL, 0UL), (last, end, end), (mid, 4UL, 0UL)] {
    let r = resolve_location_filter(next, largest).unwrap()
    assert_eq((r.start_group, r.start_object), (g, o))
  }
  let full = bounded_filter(@wire.loc_filter_absolute_group_end, 1UL, 2UL)
  let r = resolve_location_filter(full, mid).unwrap()
  assert_true(r.matches(3UL, end))
  assert_false(r.matches(4UL, 0UL))
  assert_eq(
    resolve_location_filter(
      bounded_filter(@wire.loc_filter_absolute_range, end, 1UL),
      last,
    ),
    None,
  )
}
