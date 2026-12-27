///|
fn fresh_sibling_candidates() -> SiblingCandidates {
  {
    selected: None,
    error: @wire.req_err_does_not_exist,
    local_ready: false,
    authoritative: false,
  }
}

///|
async fn accept_candidate_request(
  rt : WorkerRuntime,
  tcp : @socket.Tcp,
  slot : Byte,
) -> @cascade.LoopHeader {
  let peer = @cascade.perform_loop_server_handshake(
    tcp,
    slot,
    effective_l2_secret(rt.cfg)[:],
  )
  assert_eq(peer, rt.cfg.worker_slot)
  let (request, _, body) = @cascade.read_loop_frame(tcp)
  assert_eq(request.op, @cascade.loop_op_sub_track)
  assert_eq(request.track_slot, 51U)
  assert_eq(body, @cascade.encode_track_name_body(repair_test_track))
  request
}

///|
async test "a restarted sibling can grant the pending track on its new loopback address" {
  check_restarted_sibling(snapshot=false)
}

///|
async test "a full owner snapshot repairs a missed announcement during source selection" {
  check_restarted_sibling(snapshot=true)
}

///|
async fn check_restarted_sibling(snapshot~ : Bool) -> Unit {
  let rt = fetch_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  let tr = repair_test_track
  let slot = b'\x01'
  let old = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  let fresh = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  let choices = fresh_sibling_candidates()
  defer (if choices.selected is Some((tcp, _)) { tcp.close() })
  rt.register_sibling_loop(slot, old.addr.to_string())
  rt.record_sibling_ns(tr.track_ns, slot)
  let mut requests = 0
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      old.run_forever(
        (tcp, _) => {
          let hdr = accept_candidate_request(rt, tcp, slot)
          rt.register_sibling_loop(slot, fresh.addr.to_string())
          if snapshot {
            let chunk = owner_chunks([tr.track_ns], [])[0]
            rt.receive_owner_snapshot(ctx, slot, 0x80000000U, chunk[:], 10UL)
          } else {
            rt.record_sibling_ns(tr.track_ns, slot)
            rt.new_subscription_source(tr.track_ns)
          }
          // A valid grant from the retired socket must not win the selection.
          let ack = { ..hdr, flags: b'\x01', }
          tcp.write(@cascade.encode_loop_frame(ack, b"\x04\x00"[:], b""[:]))
        },
        allow_failure=false,
      )
    })
    group.spawn_bg(no_wait=true, () => {
      fresh.run_forever(
        (tcp, _) => {
          let hdr = accept_candidate_request(rt, tcp, slot)
          requests += 1
          rt.new_subscription_source(tr.track_ns)
          rt.new_subscription_source(tr.track_ns)
          let ack = { ..hdr, flags: b'\x01', }
          tcp.write(@cascade.encode_loop_frame(ack, b"\x04\x2a"[:], b""[:]))
        },
        allow_failure=false,
      )
    })
    rt.select_sibling_source(
      ctx,
      choices,
      slot,
      51U,
      tr,
      rt.alloc_loop_sub_req(),
    )
    assert_true(rt.selecting_sources.is_empty())
    guard choices.selected is Some((_, props)) else {
      fail("re-announced slot was skipped")
    }
    assert_eq(props, [IntPair(@wire.prop_max_cache_duration, 42UL)])
    assert_eq(requests, 1)
  })
}

///|
async test "only an explicit refusal from the authenticated slot ends a missing-track wait" {
  let missing = @wire.req_err_does_not_exist
  let internal = @wire.req_err_internal_error
  let rt = fetch_test_worker(b'\x00')
  let slot = b'\x01'
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  let addr = listener.addr.to_string()
  rt.register_sibling_loop(slot, addr)
  let request = sibling_request_frame(repair_test_track, 51U, true)
  for
    (flags, code, props, body, expected, confirmed) in [
      (b'\x00', 0UL, b"", b"", missing, false),
      (b'\x00', missing, b"", b"", missing, true),
      (
        b'\x00', @wire.req_err_unauthorized, b"", b"", @wire.req_err_unauthorized,
        false,
      ),
      (b'\x02', missing, b"", b"", internal, false),
      (b'\x00', missing, b"\x04\x00", b"", internal, false),
      (b'\x01', missing, b"", b"", internal, false),
      (b'\x01', 0UL, b"", b"unexpected", internal, false),
    ] {
    let choices = fresh_sibling_candidates()
    defer (if choices.selected is Some((tcp, _)) { tcp.close() })
    @async.with_task_group(group => {
      group.spawn_bg(() => {
        let (tcp, _) = listener.accept()
        defer tcp.close()
        let hdr = accept_candidate_request(rt, tcp, slot)
        assert_eq(hdr.flags, loop_flag_data_history)
        let ack = { ..hdr, flags, group_id: code, }
        tcp.write(@cascade.encode_loop_frame(ack, props[:], body[:]))
      })
      assert_false(rt.probe_sibling_track(choices, slot, addr, 51U, request))
      assert_true(choices.selected is None)
      assert_eq(choices.error, expected)
      assert_eq(choices.authoritative, confirmed)
    })
  }
}

///|
async test "a different sibling slot or a disconnect before ACK leaves the source unavailable" {
  let rt = fetch_test_worker(b'\x00')
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  let addr = listener.addr.to_string()
  let expected = b'\x01'
  rt.register_sibling_loop(expected, addr)
  let request = sibling_request_frame(repair_test_track, 51U, false)
  for slot in [expected, b'\x02'] {
    let choices = fresh_sibling_candidates()
    @async.with_task_group(group => {
      group.spawn_bg(() => {
        let (tcp, _) = listener.accept()
        defer tcp.close()
        if slot == expected {
          ignore(accept_candidate_request(rt, tcp, slot))
        } else {
          let peer = @cascade.perform_loop_server_handshake(
            tcp,
            slot,
            effective_l2_secret(rt.cfg)[:],
          )
          assert_eq(peer, rt.cfg.worker_slot)
          assert_true(tcp.read_some() is None)
        }
      })
      assert_false(
        rt.probe_sibling_track(choices, expected, addr, 51U, request),
      )
      assert_true(choices.selected is None)
      assert_false(choices.authoritative)
      assert_eq(choices.error, @wire.req_err_unavailable)
    })
  }
}

///|
test "only new matching snapshot prefixes wake selectors once per batch" {
  let rt = fetch_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  let tr = repair_test_track
  let unrelated = { ..tr, track_ns: { parts: [b"room", b"testing"], }, }
  let matching : @async.Queue[Unit] = @async.Queue(kind=Blocking(4))
  let other : @async.Queue[Unit] = @async.Queue(kind=Blocking(4))
  rt.selecting_sources[@relay.encode_track_key(tr)] = (tr, matching)
  rt.selecting_sources[@relay.encode_track_key(unrelated)] = (unrelated, other)
  let prefix : @wire.TrackNamespace = { parts: [b"room", b"test"], }
  let slot = b'\x01'
  let first = owner_chunks([prefix, tr.track_ns], [])[0]
  rt.receive_owner_snapshot(ctx, slot, 0U, first[:], 111UL)
  assert_true(matching.try_get() is None)
  rt.receive_owner_snapshot(ctx, slot, 0x80000001U, b""[:], 112UL)
  assert_true(matching.try_get() is Some(_))
  assert_true(matching.try_get() is None)
  assert_true(other.try_get() is None)
  // Repeating a full snapshot must not extend any waiter's deadline.
  rt.receive_owner_snapshot(ctx, slot, 0x80000000U, first[:], 113UL)
  assert_true(matching.try_get() is None)
  assert_true(other.try_get() is None)
  // A different worker may still provide this same prefix.
  let next = owner_chunks([prefix], [])[0]
  rt.receive_owner_snapshot(ctx, b'\x02', 0x80000000U, next[:], 114UL)
  assert_true(matching.try_get() is Some(_))
  assert_true(other.try_get() is None)
}

///|
async test "a malformed authenticated grant leaves the next namespace owner eligible" {
  let rt = fetch_test_worker(b'\x00')
  let tr = repair_test_track
  let first = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  let next = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  let choices = fresh_sibling_candidates()
  defer (if choices.selected is Some((tcp, _)) { tcp.close() })
  rt.register_sibling_loop(b'\x01', first.addr.to_string())
  rt.register_sibling_loop(b'\x02', next.addr.to_string())
  rt.record_sibling_ns(tr.track_ns, b'\x01')
  rt.record_sibling_ns({ parts: [b"room", b"test"], }, b'\x02')
  @async.with_task_group(group => {
    let rejected : @async.Queue[Unit] = @async.Queue(kind=Blocking(1))
    group.spawn_bg(no_wait=true, () => {
      first.run_forever(
        (tcp, _) => {
          let hdr = accept_candidate_request(rt, tcp, b'\x01')
          let ack = { ..hdr, flags: b'\x01', }
          // A duplicate MAX_CACHE_DURATION is not an empty property list.
          tcp.write(
            @cascade.encode_loop_frame(ack, b"\x04\x01\x00\x02"[:], b""[:]),
          )
          assert_true(tcp.read_some() is None)
          rejected.put(())
        },
        allow_failure=false,
      )
    })
    group.spawn_bg(no_wait=true, () => {
      next.run_forever(
        (tcp, _) => {
          let hdr = accept_candidate_request(rt, tcp, b'\x02')
          rejected.get()
          let ack = { ..hdr, flags: b'\x01', }
          tcp.write(@cascade.encode_loop_frame(ack, b"\x04\x0c"[:], b""[:]))
        },
        allow_failure=false,
      )
    })
    rt.select_sibling_source(
      new_mirror_ctx(),
      choices,
      b'\x01',
      51U,
      tr,
      rt.alloc_loop_sub_req(),
    )
    assert_true(rt.selecting_sources.is_empty())
    guard choices.selected is Some((_, props)) else {
      fail("parent namespace owner was skipped")
    }
    assert_eq(props, [IntPair(@wire.prop_max_cache_duration, 12UL)])
  })
}
