///|
test "msf eventtimeline: T/L/M round-trip, GZIP, 0x7B header property, and strict validation" {
  let header_json = b"{\"crs\":\"WGS84\",\"fields\":[\"lat\",\"lon\"]}"
  let hdr_prop = @msf.encode_event_timeline_header_prop(header_json[:])
  assert_eq(@msf.extract_event_timeline_header([hdr_prop]), Some(header_json))
  // Also discoverable when placed inside IMMUTABLE_PROPERTIES (0x0B)!
  let imm_buf = Buffer()
  @wire.encode_kvps(imm_buf, [hdr_prop])
  assert_eq(
    @msf.extract_event_timeline_header([
      BytesPair(@wire.prop_immutable_properties, imm_buf.to_bytes()),
    ]),
    Some(header_json),
  )
  assert_eq(@msf.extract_event_timeline_header([]), None)

  let records : Array[@msf.EventRecord] = [
    {
      index: Wallclock(1756885678361L),
      data: Json::object(Map([("speaker", Json::string("alice"))])),
    },
    {
      index: Location(12UL, 0UL),
      data: Json::array([Json::number(47.1812), Json::number(8.4592)]),
    },
    { index: MediaPts(4004L), data: Json::string("chapter-2"), },
  ]
  let encoded = @msf.encode_event_timeline(records)
  let decoded = @msf.decode_event_timeline(encoded)
  assert_eq(decoded, records)

  // GZIP compressed round-trip.
  let gz = @msf.encode_event_timeline_bytes(records, gzip=true)
  let dec_gz = @msf.decode_event_timeline_bytes(
    gz[:],
    compression=@msf.msf_compression_gzip,
  )
  assert_eq(dec_gz, records)

  // Reject record with both T and L, or missing index, or missing data.
  let both_idx : Result[Array[@msf.EventRecord], @msf.MsfError] = Ok(
    @msf.decode_event_timeline("[{\"T\":1,\"L\":[0,0],\"data\":1}]"),
  ) catch {
    e => Err(e)
  }
  assert_true(both_idx is Err(_))
  let no_idx : Result[Array[@msf.EventRecord], @msf.MsfError] = Ok(
    @msf.decode_event_timeline("[{\"data\":1}]"),
  ) catch {
    e => Err(e)
  }
  assert_true(no_idx is Err(_))
  let no_data : Result[Array[@msf.EventRecord], @msf.MsfError] = Ok(
    @msf.decode_event_timeline("[{\"M\":100}]"),
  ) catch {
    e => Err(e)
  }
  assert_true(no_data is Err(_))
}

///|
test "msf mediatimeline: explicit & 6-tuple template round-trip, DVR seek, incremental merge" {
  // Explicit timeline from draft-ietf-moq-msf-02 example.
  let explicit_json = "[[0,[0,0],1759924158381],[2002,[1,0],1759924160383],[4004,[2,0],1759924162385],[6006,[3,0],1759924164387]]"
  let tl = @msf.decode_media_timeline(explicit_json)
  assert_eq(@msf.decode_media_timeline(@msf.encode_media_timeline(tl)), tl)

  // O(log N) seek by media time.
  assert_eq(tl.seek_by_media_time_ms(-1L), None)
  assert_eq(
    tl.seek_by_media_time_ms(0L),
    Some({
      media_pts_ms: 0L,
      group_id: 0UL,
      object_id: 0UL,
      wallclock_ms: 1759924158381L,
    }),
  )
  assert_eq(
    tl.seek_by_media_time_ms(3500L),
    Some({
      media_pts_ms: 2002L,
      group_id: 1UL,
      object_id: 0UL,
      wallclock_ms: 1759924160383L,
    }),
  )
  assert_eq(
    tl.seek_by_media_time_ms(99999L),
    Some({
      media_pts_ms: 6006L,
      group_id: 3UL,
      object_id: 0UL,
      wallclock_ms: 1759924164387L,
    }),
  )

  // Incremental merge & wallclock seek.
  let merged = tl.merge_incremental([
    {
      media_pts_ms: 8008L,
      group_id: 4UL,
      object_id: 0UL,
      wallclock_ms: 1759924166389L,
    },
  ])
  assert_eq(
    merged.seek_by_wallclock_ms(1759924166500L),
    Some({
      media_pts_ms: 8008L,
      group_id: 4UL,
      object_id: 0UL,
      wallclock_ms: 1759924166389L,
    }),
  )

  // 6-tuple template from draft-ietf-moq-msf-02 example.
  let tpl_json = "[0, 2002, [0, 0], [1, 0], 1759924158381, 2002]"
  let tpl = @msf.decode_media_timeline(tpl_json)
  assert_eq(@msf.decode_media_timeline(@msf.encode_media_timeline(tpl)), tpl)
  assert_eq(
    tpl.seek_by_media_time_ms(6500L),
    Some({
      media_pts_ms: 6006L,
      group_id: 3UL,
      object_id: 0UL,
      wallclock_ms: 1759924164387L,
    }),
  )
  assert_eq(
    tpl.seek_by_wallclock_ms(1759924162400L),
    Some({
      media_pts_ms: 4004L,
      group_id: 2UL,
      object_id: 0UL,
      wallclock_ms: 1759924162385L,
    }),
  )

  // GZIP round-trip on template.
  let gz = @msf.encode_media_timeline_bytes(tpl, gzip=true)
  assert_eq(
    @msf.decode_media_timeline_bytes(
      gz[:],
      compression=@msf.msf_compression_gzip,
    ),
    tpl,
  )

  // Reject unsorted explicit records and zero deltaMediaTime template.
  let unsorted : Result[@msf.MediaTimeline, @msf.MsfError] = Ok(
    @msf.decode_media_timeline("[[4000,[1,0],0],[2000,[0,0],0]]"),
  ) catch {
    e => Err(e)
  }
  assert_true(unsorted is Err(_))
  let bad_tpl : Result[@msf.MediaTimeline, @msf.MsfError] = Ok(
    @msf.decode_media_timeline("[0, 0, [0, 0], [1, 0], 0, 0]"),
  ) catch {
    e => Err(e)
  }
  assert_true(bad_tpl is Err(_))
  // Overflow guard on MediaTimelineTemplate::entry_at with huge index saturates safely (never wraps negative).
  if tpl is Template(t) {
    let huge = t.entry_at(0xFFFF_FFFF_FFFF_FFFFUL)
    assert_true(huge.media_pts_ms > 0L)
  }
}
