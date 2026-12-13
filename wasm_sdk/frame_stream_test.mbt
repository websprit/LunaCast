///|
test "independent frame streams let a delta finish before the fragmented keyframe in the same group" {
  let pub_cli = @wasm_sdk.LunaClient::new()
  let payload = Bytes::make(25_000, b'K')
  let idr = pub_cli.publish_loc_frame(
    7UL,
    12UL,
    0UL,
    payload[:],
    is_keyframe=true,
  )
  let delta = pub_cli.publish_loc_frame(7UL, 12UL, 1UL, b"P"[:])
  let header = pub_cli.encode_loc_frame_header(
    7UL,
    12UL,
    1UL,
    None,
    1,
    timestamp_us=0UL,
  )
  assert_eq(header + b"P", delta)
  guard @wire.parse_uni_stream_header(idr[:]) is Some((Subgroup(key), start)) else {
    fail("missing keyframe header")
  }
  guard @wire.parse_uni_stream_header(delta[:])
    is Some((Subgroup(pred), offset)) else {
    fail("missing delta header")
  }
  assert_true(key.first_object && pred.first_object)
  assert_eq(key.group_id, pred.group_id)
  assert_eq(key.subgroup_id_mode, Zero)
  assert_eq(pred.subgroup_id_mode, Explicit)
  assert_eq(pred.subgroup_id, 1UL)
  let key_stream = @wire.SubgroupReader::new(key)
  let delta_stream = @wire.SubgroupReader::new(pred)
  let chunks = []
  key_stream.feed(idr[start:1200], false, ch => chunks.push(ch))
  delta_stream.feed(delta[offset:], true, ch => chunks.push(ch))
  key_stream.feed(idr[1200:], true, ch => chunks.push(ch))
  assert_eq(chunks.length(), 3)
  assert_true(chunks[0].is_first() && !chunks[0].is_last())
  assert_eq(chunks[1].object_id, 1UL)
  assert_eq(chunks[1].subgroup_id, 1UL)
  assert_true(chunks[1].is_last())
  assert_eq(chunks[2].subgroup_id, 0UL)
  assert_true(!chunks[2].is_first() && chunks[2].is_last())
  assert_eq(chunks[0].data.length() + chunks[2].data.length(), 25_000)
}

///|
test "object IDs are absolute on new frame streams and relative only on continuations" {
  let pub_cli = @wasm_sdk.LunaClient::new()
  let frame = pub_cli.publish_loc_frame(7UL, 12UL, 3UL, b"P"[:])
  let header = pub_cli.encode_loc_frame_header(
    7UL,
    12UL,
    3UL,
    Some(1UL),
    1,
    timestamp_us=0UL,
  )
  assert_eq(header + b"P", frame)
  let next = pub_cli.encode_loc_frame_header(
    7UL,
    12UL,
    3UL,
    Some(1UL),
    1,
    timestamp_us=0UL,
    include_subgroup_header=false,
  )
  assert_eq(next[0], b'\x01')
}

///|
test "video headers carry temporal IDs on independently scheduled streams" {
  let cli = @wasm_sdk.LunaClient::new()
  for tid in [b'\x00', b'\x01', b'\x02'] {
    let frame = cli.encode_loc_frame_header(
        7UL,
        12UL,
        5UL,
        None,
        1,
        timestamp_us=123456UL,
        temporal_id=tid,
        reference_frame=tid < b'\x02',
      ) +
      b"P"
    guard @wire.parse_uni_stream_header(frame[:])
      is Some((Subgroup(header), offset)) else {
      fail("missing temporal frame header")
    }
    let reader = @wire.SubgroupReader::new(header)
    let chunks = []
    reader.feed(frame[offset:], true, chunk => chunks.push(chunk))
    assert_eq(chunks.length(), 1)
    let meta = @loc.parse_loc_properties(chunks[0].properties)
    assert_true(meta.has_video_marking())
    assert_eq(meta.temporal_id(), tid)
    assert_eq(meta.is_discardable(), tid == b'\x02')
    assert_eq(meta.timestamp_us(), Some(123456UL))
  }
}
