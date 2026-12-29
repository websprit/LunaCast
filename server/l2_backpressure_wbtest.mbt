///|
fn add_test_sink(rt : WorkerRuntime) -> SiblingSubSink {
  let sink = SiblingSubSink::new(b'\x02', 13U)
  rt.sibling_sinks[@relay.encode_track_key(repair_test_track)] = [sink]
  rt.sibling_sink_count = 1
  sink
}

///|
fn sibling_object(
  group_id : UInt64,
  size : Int32,
  priority~ : Byte = b'\x80',
) -> @relay.FastObjectRef {
  let data = Bytes::make(size, b'\x6d')
  {
    track_id: @relay.TrackId::invalid(),
    delivery: Subgroup,
    group_id,
    subgroup_id: 1UL,
    object_id: 0UL,
    priority,
    default_priority: false,
    status: 0UL,
    subgroup_first_object: true,
    subgroup_end_of_group: false,
    meta: @loc.LocFastMeta::empty(),
    raw_props: b""[:],
    payload_len: size,
    offset: 0,
    payload: data[:],
    arrival_ms: 1UL,
  }
}

///|
test "a vital object never evicts only the first slice of an older L2 object" {
  let rt = fetch_test_worker(b'\x01')
  let sink = add_test_sink(rt)
  let track = repair_test_track
  let budget = internal_queue_cap - 4
  rt.push_to_sibling_sinks(track, sibling_object(1UL, 32769))
  assert_eq(sink.queued_frames, 2)
  for i in 0..<(budget - 2) {
    rt.push_to_sibling_sinks(track, sibling_object(2UL + i.to_uint64(), 1))
  }
  assert_eq(sink.queued_frames, budget)
  rt.push_to_sibling_sinks(track, sibling_object(900UL, 1, priority=b'\x20'))
  // Discard both frames. Leaving the second one would produce an orphan
  // continuation and could cause a receiver to stall mid-object.
  assert_eq(sink.queued_frames, budget - 1)
  for i in 0..<(budget - 2) {
    let frames = pop_sink_frames(sink)
    assert_eq(frames.length(), 1)
    let header = @cascade.decode_loop_header(
      frames[0][:@cascade.loop_header_bytes],
    )
    assert_eq(header.group_id, 2UL + i.to_uint64())
  }
  assert_eq(
    @cascade.decode_loop_header(
      pop_sink_frames(sink)[0][:@cascade.loop_header_bytes],
    ).group_id,
    900UL,
  )
  assert_eq(sink.queued_frames, 0)
}

///|
fn pop_sink_frames(sink : SiblingSubSink) -> Array[Bytes] raise {
  guard sink.pop_batch() is Some(batch) else { fail("expected queued frames") }
  batch
}

///|
test "L2 admission refuses an entire split object and reserves room for RESET, FIN and EOF" {
  let rt = fetch_test_worker(b'\x01')
  let sink = add_test_sink(rt)
  let tr = repair_test_track
  let budget = internal_queue_cap - 4
  for i in 0..<(budget - 1) {
    rt.push_to_sibling_sinks(tr, sibling_object(i.to_uint64(), 5))
  }
  rt.push_to_sibling_sinks(tr, sibling_object(700UL, 32769))
  assert_eq(sink.queued_frames, budget)
  rt.broadcast_subgroup_ctl_to_sinks(
    tr, @cascade.loop_op_subgroup_fin, 701UL, 0x1_0000_0000UL, true,
  )
  assert_eq(sink.queued_frames, budget)
  rt.broadcast_subgroup_ctl_to_sinks(
    tr, @cascade.loop_op_subgroup_fin, 702UL, 2UL, true,
  )
  rt.close_sibling_sinks_for_track(tr)
  assert_eq(sink.queued_frames, budget + 2)
  for i in 0..<(budget - 1) {
    let batch = pop_sink_frames(sink)
    assert_eq(batch.length(), 1)
    let header = @cascade.decode_loop_header(
      batch[0][:@cascade.loop_header_bytes],
    )
    assert_eq(header.group_id, i.to_uint64())
    assert_eq(header.op, @cascade.loop_op_object_slice)
  }
  let reset = @cascade.decode_loop_header(pop_sink_frames(sink)[0][:])
  assert_eq(reset.op, @cascade.loop_op_subgroup_reset)
  assert_eq(reset.group_id, 700UL)
  assert_eq(reset.track_slot, sink.track_slot)
  assert_eq(reset.object_id, @wire.reset_delivery_timeout.to_uint())
  let fin = @cascade.decode_loop_header(pop_sink_frames(sink)[0][:])
  assert_eq(fin.op, @cascade.loop_op_subgroup_fin)
  assert_eq(fin.group_id, 702UL)
  assert_eq(fin.flags, @cascade.loop_flag_sg_eog)
  assert_eq(pop_sink_frames(sink), [b""])
  assert_eq(sink.queued_frames, 0)
  assert_eq(sink.final_status, Some(@wire.pub_done_track_ended))
  rt.push_to_sibling_sinks(tr, sibling_object(900UL, 5))
  assert_eq(rt.sibling_sink_count, 0)
  assert_true(rt.sibling_sinks.is_empty())
}

///|
test "control queue pressure drops complete wire batches and keeps the terminal sentinel" {
  let rt = fetch_test_worker(b'\x01')
  let sink = add_test_sink(rt)
  let tr = repair_test_track
  rt.push_to_sibling_sinks(tr, sibling_object(1UL, 65537))
  assert_eq(sink.queued_frames, 3)
  for i in 3..<internal_queue_cap {
    rt.broadcast_subgroup_ctl_to_sinks(
      tr,
      @cascade.loop_op_subgroup_fin,
      i.to_uint64(),
      1UL,
      false,
    )
  }
  assert_eq(sink.queued_frames, internal_queue_cap)
  sink.finish(@wire.pub_done_going_away)
  sink.finish(@wire.pub_done_track_ended)
  assert_eq(sink.final_status, Some(@wire.pub_done_going_away))
  assert_eq(sink.queued_frames, internal_queue_cap - 2)
  for i in 3..<internal_queue_cap {
    let fin = @cascade.decode_loop_header(pop_sink_frames(sink)[0][:])
    assert_eq(fin.op, @cascade.loop_op_subgroup_fin)
    assert_eq(fin.group_id, i.to_uint64())
  }
  assert_eq(pop_sink_frames(sink), [b""])
  assert_eq(sink.queued_frames, 0)
  assert_true(sink.pop_batch() is None)
}

///|
test "L2 protects in-progress chunks across callbacks when a keyframe needs capacity" {
  let rt = fetch_test_worker(b'\x01')
  let sink = add_test_sink(rt)
  let track = repair_test_track
  let piece = { ..sibling_object(5UL, 7), payload_len: 14, }
  rt.push_to_sibling_sinks(track, piece)
  rt.push_to_sibling_sinks(track, { ..piece, offset: 7, })
  for i in 2..<(internal_queue_cap - 4) {
    rt.push_to_sibling_sinks(track, sibling_object(10UL + i.to_uint64(), 1))
  }
  rt.push_to_sibling_sinks(track, sibling_object(999UL, 1, priority=b'\x20'))
  let first = @cascade.decode_loop_header(
    pop_sink_frames(sink)[0][:@cascade.loop_header_bytes],
  )
  let last = @cascade.decode_loop_header(
    pop_sink_frames(sink)[0][:@cascade.loop_header_bytes],
  )
  assert_eq(first.group_id, 5UL)
  assert_eq(last.group_id, 5UL)
  assert_true((first.flags & @cascade.loop_flag_first_piece) != b'\x00')
  assert_true((last.flags & @cascade.loop_flag_last_piece) != b'\x00')
  let next = @cascade.decode_loop_header(
    pop_sink_frames(sink)[0][:@cascade.loop_header_bytes],
  )
  assert_eq(next.group_id, 13UL)
}

///|
test "L2 ignores continuations after a rejected chunk and resumes at the next object" {
  let rt = fetch_test_worker(b'\x01')
  let sink = add_test_sink(rt)
  let track = repair_test_track
  let piece = { ..sibling_object(5UL, 7), payload_len: 21, }
  rt.push_to_sibling_sinks(track, piece)
  ignore(pop_sink_frames(sink))
  for i in 0..<(internal_queue_cap - 4) {
    rt.push_to_sibling_sinks(track, sibling_object(10UL + i.to_uint64(), 1))
  }
  rt.push_to_sibling_sinks(track, { ..piece, offset: 7, })
  for _ in 0..<(internal_queue_cap - 4) {
    ignore(pop_sink_frames(sink))
  }
  let reset = @cascade.decode_loop_header(pop_sink_frames(sink)[0][:])
  assert_eq(reset.op, @cascade.loop_op_subgroup_reset)
  assert_eq(reset.group_id, 5UL)
  rt.push_to_sibling_sinks(track, { ..piece, offset: 14, })
  assert_eq(sink.queued_frames, 0)
  rt.push_to_sibling_sinks(track, sibling_object(999UL, 1))
  assert_eq(sink.queued_frames, 1)
}

///|
test "a refused priority batch preserves older data and a saturated control queue closes just that pull" {
  let sink = SiblingSubSink::new(b'\x02', 1U)
  assert_true(sink.enqueue_batch([b"keep"], 4, evict=false, evictable=true))
  assert_true(sink.enqueue_batch([b"first", b"more"], 4, evict=false))
  assert_false(sink.enqueue_batch([b"new", b"next", b"last"], 4, evict=true))
  assert_eq(sink.queued_frames, 3)
  assert_eq(pop_sink_frames(sink), [b"keep"])
  assert_eq(pop_sink_frames(sink), [b"first", b"more"])
  for _ in 0..<internal_queue_cap {
    enqueue_sink_ctrl_frame(sink, b"control")
  }
  assert_eq(sink.queued_frames, internal_queue_cap)
  enqueue_sink_ctrl_frame(sink, b"reset")
  assert_false(sink.active)
  assert_eq(sink.final_status, Some(@wire.pub_done_too_far_behind))
  assert_eq(pop_sink_frames(sink), [b""])
  assert_true(sink.pending.is_empty() && sink.inflight.is_empty())
  assert_eq(sink.queued_frames, 0)
}

///|
test "L2 discards a gapped continuation and reset releases the per-subgroup state" {
  let rt = fetch_test_worker(b'\x01')
  let sink = add_test_sink(rt)
  let track = repair_test_track
  let piece = { ..sibling_object(1UL, 5), payload_len: 20, }
  rt.push_to_sibling_sinks(track, piece)
  assert_eq(sink.inflight.length(), 1)
  rt.push_to_sibling_sinks(track, { ..piece, offset: 10, })
  assert_eq(sink.inflight.length(), 0)
  ignore(pop_sink_frames(sink))
  assert_eq(
    @cascade.decode_loop_header(pop_sink_frames(sink)[0][:]).op,
    @cascade.loop_op_subgroup_reset,
  )
  rt.push_to_sibling_sinks(track, { ..piece, group_id: 2UL, })
  assert_eq(sink.inflight.length(), 1)
  rt.broadcast_subgroup_ctl_to_sinks(
    track, @cascade.loop_op_subgroup_reset, 2UL, 1UL, false,
  )
  assert_true(sink.inflight.is_empty())
}
