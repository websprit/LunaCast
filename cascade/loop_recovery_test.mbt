///|
fn loop_test_header(flags : Byte, slot~ : UInt32 = 1U) -> @cascade.LoopHeader {
  {
    op: @cascade.loop_op_object_slice,
    flags,
    track_slot: slot,
    group_id: 2UL,
    subgroup_id: 3U,
    object_id: 4U,
    priority: b'\x20',
    status_byte: b'\x00',
    loc_flags16: 0,
    props_len: 0,
    payload_len: 0,
  }
}

///|
test "loopback invalid header or track length never consumes the next frame" {
  for
    track in [
      mk_track(Array::make(33, b"x"), b"cam"),
      mk_track([b""], b"cam"),
      mk_track([b"ns"], b""),
    ] {
    let rejected = try {
      ignore(@cascade.encode_track_name_body(track))
      false
    } catch {
      @cascade.InvalidHeader(_) => true
      e => raise e
    }
    assert_true(rejected)
  }
  for
    raw in [
      b"\x21\x00\x00", b"\x02\x00\x01a", b"\x01\x00\x04a", b"\x01\x00\x01a", b"\x00\x00\x01ab",
    ] {
    let rejected = try {
      ignore(@cascade.decode_track_name_body(raw[:]))
      false
    } catch {
      @cascade.InvalidHeader(_) => true
      e => raise e
    }
    assert_true(rejected)
  }
  for size in [31, 32, 33] {
    let rejected = try {
      ignore(@cascade.decode_loop_header(Bytes::make(size, b'\x00')[:]))
      false
    } catch {
      @cascade.InvalidHeader(_) => true
      e => raise e
    }
    assert_true(rejected)
  }
  let header = loop_test_header(b'\x03')
  let large = Bytes::make(65536, b'\x00')
  for (props, payload) in [(large, b""), (b"", large)] {
    let rejected = try {
      ignore(@cascade.encode_loop_frame(header, props[:], payload[:]))
      false
    } catch {
      @cascade.InvalidHeader(_) => true
      e => raise e
    }
    assert_true(rejected)
  }
}

///|
test "loopback detaches a failed worker without orphaning another worker's slots" {
  let video = mk_track([b"room"], b"video")
  let audio = mk_track([b"room"], b"audio")
  let single = @cascade.LoopPullTable::new(max_entries=0)
  assert_true(single.acquire(audio, b'\x00') is Some((_, true)))
  assert_eq(single.acquire(video, b'\x01'), None)
  let pulls = @cascade.LoopPullTable::new()
  let (a, _) = pulls.acquire(audio, b'\x01').unwrap()
  let (b, _) = pulls.acquire(video, b'\x02').unwrap()
  let (c, _) = pulls.acquire(video, b'\x01').unwrap()
  assert_eq(pulls.acquire(audio, b'\x01'), Some((a, false)))
  assert_eq(pulls.clear_worker(b'\x01'), [a, c])
  assert_eq(pulls.length(), 1)
  assert_eq(pulls.find_track_by_slot(a), None)
  assert_eq(pulls.find_track_by_slot(b), Some(video))
  assert_eq(pulls.clear_worker(b'\x01'), [])
  assert_eq(pulls.release(video, owner_worker=b'\x02'), Some((b'\x02', b)))
  assert_eq(pulls.length(), 0)
}

///|
fn rejected_loop_piece(
  rx : @cascade.LoopRxStreamTracker,
  header : @cascade.LoopHeader,
  props : Bytes,
  data : Bytes,
) -> String raise {
  try {
    ignore(
      rx.decode_to_fast_object(
        @relay.TrackId::invalid(),
        header,
        props,
        data,
        1UL,
      ),
    )
    fail("malformed loopback piece accepted")
  } catch {
    @cascade.InvalidHeader(reason) | @cascade.ProtocolError(reason) => reason
    e => raise e
  }
}

///|
test "loopback rejects invalid totals, evicts broken continuations and clears only targeted state" {
  let rx = @cascade.LoopRxStreamTracker::new()
  let tid : @relay.TrackId = { key: { idx: 1, gen: 1U, }, }
  let first = loop_test_header(b'\x41')
  let last = loop_test_header(b'\x02')
  let total = b"\x00\x00\x00\x04"
  for
    (count, reason) in [
      (b"\x00", "missing"),
      (b"\x01\x00\x00\x01", "exceeds"),
      (b"\x00\x00\x00\x01", "smaller"),
    ] {
    assert_true(rejected_loop_piece(rx, first, count, b"ab").contains(reason))
  }
  assert_true(
    rejected_loop_piece(rx, loop_test_header(b'\x43'), total, b"ab").contains(
      "mismatch",
    ),
  )
  for (payload, reason) in [(b"x", "does not reach"), (b"xyz", "overflows")] {
    ignore(rx.decode_to_fast_object(tid, first, total, b"ab", 1UL))
    assert_true(rejected_loop_piece(rx, last, b"", payload).contains(reason))
    assert_true(rejected_loop_piece(rx, last, b"", b"cd").contains("orphan"))
  }
  for slot in [1U, 2U, 3U] {
    ignore(
      rx.decode_to_fast_object(
        tid,
        { ..first, track_slot: slot, },
        total,
        b"ab",
        1UL,
      ),
    )
  }
  rx.clear_subgroup(2U, 2UL, 3U)
  rx.clear_track(1U)
  for slot in [1U, 2U] {
    assert_true(
      rejected_loop_piece(rx, { ..last, track_slot: slot, }, b"", b"cd").contains(
        "orphan",
      ),
    )
  }
  let replaced = { ..first, track_slot: 3U, object_id: 5U, }
  ignore(rx.decode_to_fast_object(tid, replaced, total, b"x", 1UL))
  let tail = rx.decode_to_fast_object(
    tid,
    { ..last, track_slot: 3U, object_id: 5U, },
    b"",
    b"yzw",
    2UL,
  )
  assert_eq(tail.offset, 1)
  assert_true(tail.is_last_piece())
}

///|
test "loopback audio datagram preserves voice activity and default priority through compact metadata" {
  for level in [b'\x00', b'\x45', b'\x80', b'\xff'] {
    let meta = @loc.LocFastMeta::build(audio_level=level)
    let flags = @cascade.pack_loc_flags16(meta)
    let header = { ..loop_test_header(b'\x27'), loc_flags16: flags, }
    let obj = @cascade.LoopRxStreamTracker::new().decode_to_fast_object(
      @relay.TrackId::invalid(),
      header,
      b"\xff",
      b"audio",
      1UL,
    )
    assert_true(obj.delivery is Datagram)
    assert_true(obj.default_priority)
    assert_true(obj.meta.has_audio_level())
    assert_eq(obj.meta.audio_level_dbov(), meta.audio_level_dbov())
    assert_eq(obj.meta.voice_activity(), meta.voice_activity())
    let frames = []
    @cascade.encode_object_to_loop_frames(1U, obj, frames)
    assert_eq(frames.length(), 1)
    let encoded = @cascade.decode_loop_header(frames[0][:32])
    assert_eq(encoded.loc_flags16, flags)
    assert_eq(encoded.flags.to_int() & 0x24, 0x24)
  }
}
