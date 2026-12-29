///|
fn msf_properties(props : Array[@wire.KeyValuePair]) -> Bytes raise {
  let b = Buffer()
  @wire.encode_kvps(b, props)
  b.to_bytes()
}

///|
test "compression properties reject conflicting representations and nested immutable lists" {
  let key = msf_prop_compression
  let imm = @wire.prop_immutable_properties
  let compressed = encode_compression_property(msf_compression_gzip)
  let inner = msf_properties([BytesPair(imm, compressed)])
  for
    (raw, detail) in [
      (
        msf_properties([IntPair(key, 0UL), BytesPair(imm, compressed)]),
        "duplicate MSF",
      ),
      (
        msf_properties([BytesPair(imm, b""), BytesPair(imm, b"")]),
        "duplicate IMMUTABLE",
      ),
      (msf_properties([BytesPair(imm, inner)]), "nested"),
      (msf_properties([IntPair(key, 42UL)]), "unsupported"),
    ] {
    expect_msf_error(detail, () => ignore(compression_from_properties(raw[:])))
  }
  expect_msf_error("unsupported", () => {
    ignore(encode_compression_property(42UL))
  })
  let bad = @wire.BytesPair(imm, b"\xff")
  assert_eq(extract_event_timeline_header([bad]), None)
  assert_eq(
    extract_event_timeline_header([
      bad,
      encode_event_timeline_header_prop(b"v"[:]),
    ]),
    Some(b"v"),
  )
}

///|
test "payload size and compression checks happen before parsing catalog or timeline JSON" {
  let over = Bytes::make(65, 32)
  expect_msf_error("maximum size", () => {
    ignore(decode_catalog_bytes(over[:], max_decompressed_bytes=1))
  })
  expect_msf_error("maximum size", () => {
    ignore(decode_event_timeline_bytes(over[:], max_decompressed_bytes=0))
  })
  expect_msf_error("unsupported", () => {
    ignore(decode_catalog_bytes(b"[]"[:], compression=9UL))
  })
  expect_msf_error("unsupported", () => {
    ignore(decode_media_timeline_bytes(b"[]"[:], compression=9UL))
  })
  expect_msf_error("GZIP", () => {
    ignore(
      decode_event_timeline_bytes(b"[]"[:], compression=msf_compression_gzip),
    )
  })
  assert_eq(
    decode_event_timeline_bytes(b"[]"[:], max_decompressed_bytes=0).length(),
    0,
  )
}

///|
test "timeline shape, count and safe integer constraints" {
  expect_msf_error("JSON", () => ignore(decode_event_timeline("{")))
  expect_msf_error("array", () => ignore(decode_event_timeline("{}")))
  expect_msf_error("count", () => {
    ignore(decode_event_timeline("[{}]", max_records=0))
  })
  expect_msf_error("object", () => ignore(decode_event_timeline("[1]")))
  expect_msf_error("count", () => {
    ignore(decode_media_timeline("[[0,[1,2],3]]", max_records=0))
  })
  for
    (raw, detail) in [
      ("{", "JSON"),
      ("{}", "array"),
      ("[1,2]", "6 elements"),
      ("[1,2,[0,0],[0,0],10,1]", "non-zero"),
      ("[[0,1]]", "3-element"),
      ("[[0,[1],2]]", "pair"),
      ("[[0,[1,2],9007199254740992]]", "safe integer"),
    ] {
    expect_msf_error(detail, () => ignore(decode_media_timeline(raw)))
  }
}

///|
test "template seeks saturate timestamp and location independently and reject merging" {
  let timeline = decode_media_timeline("[10,3,[1,7],[4,0],100,0]")
  assert_eq(timeline.seek_by_media_time_ms(9L), None)
  assert_eq(timeline.seek_by_wallclock_ms(100L), None)
  guard timeline is Template(t) else { fail("missing template") }
  let at = t.entry_at(0UL)
  assert_eq(timeline.seek_by_media_time_ms(10L), Some(at))
  let last = t.entry_at(0x7fffffffffffffffUL)
  assert_eq(last.media_pts_ms, 0x7fffffffffffffffL)
  assert_eq(last.group_id, 0xffffffffffffffffUL)
  assert_eq(last.object_id, 7UL)
  assert_eq(last.wallclock_ms, 100L)
  expect_msf_error("template", () => ignore(timeline.merge_incremental([at])))
  let blank = decode_media_timeline("[]")
  let appended = blank.merge_incremental([at, t.entry_at(1UL)])
  expect_msf_error("order", () => ignore(appended.merge_incremental([at])))
  assert_eq(blank, Explicit([]))
  assert_eq(appended.seek_by_media_time_ms(13L), Some(t.entry_at(1UL)))
}

///|
test "uncompressed delta, media and event payloads round-trip without a property" {
  let algo = compression_from_properties(b""[:])
  assert_eq(algo, msf_compression_none)
  assert_eq(
    extract_event_timeline_header([IntPair(msf_prop_compression, algo)]),
    None,
  )
  let doc = decode_catalog(
    "{\"generatedAt\":1,\"deltaUpdate\":[{\"op\":\"remove\",\"tracks\":[{\"name\":\"old\"}]}]}",
  )
  assert_eq(decode_catalog_bytes(encode_catalog_bytes(doc)[:]), doc)
  let records = decode_event_timeline("[{\"T\":1,\"data\":\"hello\"}]")
  assert_eq(
    decode_event_timeline_bytes(encode_event_timeline_bytes(records)[:]),
    records,
  )
  let media = decode_media_timeline("[[0,[1,1],5]]")
  assert_eq(
    decode_media_timeline_bytes(encode_media_timeline_bytes(media)[:]),
    media,
  )
}
