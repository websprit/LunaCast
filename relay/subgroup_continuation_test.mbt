///|
test "a continuation belongs to the admitted object and stream even at full QMUX concurrency" {
  let relay = @relay.RelayEngine::new()
  let src = relay.add_peer().unwrap()
  let track = mk_track([b"room", b"viewer"], b"video")
  ignore(relay.register_publisher(src, track, 3UL).unwrap())
  let header : @wire.SubgroupHeader = {
    has_properties: false,
    subgroup_id_mode: Explicit,
    end_of_group: false,
    default_priority: false,
    first_object: true,
    track_alias: 3UL,
    group_id: 0UL,
    subgroup_id: 0UL,
    priority: b'\x40',
  }
  let first = { ..mk_chunk(3UL, 0UL, 0UL, 0UL, b"", b"abc"), payload_len: 6, }
  let second = { ..first, offset: 3, data: b"def"[:], }
  let ingested : Array[(UInt64, Int32)] = []
  let receive = fn(stream, chunk) {
    ignore(
      relay.on_object_chunk(src, chunk, 1UL, stream_id=stream, on_ingested=(
        _,
        obj,
      ) => ingested.push((obj.object_id, obj.offset))),
    )
  }
  receive(6UL, second)
  relay.on_subgroup_header(src, header, stream_id=6UL)
  receive(6UL, second)
  assert_true(ingested.is_empty())
  receive(6UL, first)
  receive(10UL, second)
  receive(6UL, { ..second, object_id: 1UL, })
  assert_eq(ingested, [(0UL, 0)])
  for i in 1..<256 {
    let id = i.to_uint64()
    relay.on_subgroup_header(
      src,
      { ..header, subgroup_id: id, },
      stream_id=6UL + 4UL * id,
    )
  }
  receive(6UL, second)
  assert_eq(ingested, [(0UL, 0), (0UL, 3)])
  assert_eq(relay.stats().total_bytes_in, 6UL)
  relay.on_subgroup_finished(
    src,
    3UL,
    0UL,
    false,
    subgroup_id=0UL,
    stream_id=6UL,
  )
  receive(6UL, second)
  assert_eq(ingested.length(), 2)
}
