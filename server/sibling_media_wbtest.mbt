///|
fn RepairTestPeer::attach_worker(
  self : RepairTestPeer,
  rt : WorkerRuntime,
) -> Unit {
  let cid = self.sess.cid
  if self.pc.is_mesh {
    rt.mesh_peer_to_cid[self.pc.peer_id] = cid
    rt.mesh_conns[cid] = self.pc
    rt.mesh_sess_refs[cid] = self.sess
  } else {
    rt.peer_to_cid[self.pc.peer_id] = cid
    rt.conns[cid] = self.pc
    rt.sess_refs[cid] = self.sess
  }
}

///|
/// A real authenticated sibling stream with a scripted publisher. Wait for
/// the local binding before attaching a viewer or injecting the first slice.
async fn with_sibling_media(
  rt : WorkerRuntime,
  ctx : WorkerRunCtx,
  props : Bytes,
  serve : async (@socket.Tcp, @cascade.LoopHeader) -> Unit,
) -> Unit {
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  let slot = b'\x01'
  rt.register_sibling_loop(slot, listener.addr.to_string())
  @async.with_timeout(5000, () => {
    @async.with_task_group(group => {
      group.spawn_bg(() => {
        let (tcp, _) = listener.accept()
        defer tcp.close()
        let hdr = accept_candidate_request(rt, tcp, slot)
        let ack = { ..hdr, flags: b'\x01', }
        tcp.write(@cascade.encode_loop_frame(ack, props[:], b""[:]))
        while rt.active_l2_pulls.is_empty() {
          @async.sleep(1)
        }
        serve(tcp, { ..hdr, flags: b'\x00', })
      })
      rt.pull_track_from_sibling(ctx, slot, 51U, repair_test_track)
    })
  })
  assert_true(rt.active_l2_pulls.is_empty())
  assert_false(rt.relay.is_publisher_bound(repair_test_track))
}

///|
async test "L2 translates authenticated completion, transport EOF and malformed terminal records to QUIC PUBLISH_DONE" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for
    (ending, expected) in [
      ("lost", @wire.pub_done_going_away),
      ("normal", @wire.pub_done_track_ended),
      ("wrong-slot", @wire.pub_done_internal_error),
      ("trailing", @wire.pub_done_internal_error),
      ("no-limit", @wire.pub_done_internal_error),
      ("duplicate-origin", @wire.pub_done_internal_error),
    ] {
    let rt = fetch_test_worker(b'\x00')
    let ctx = new_mirror_ctx()
    let viewer = RepairTestPeer::new(rt.relay, cert)
    viewer.attach_worker(rt)
    let props = if ending == "duplicate-origin" { b"\x04\x2a" } else { b"" }
    with_sibling_media(rt, ctx, props, (tcp, hdr) => {
      let sub = viewer.exchange_control(
        rt.relay,
        0UL,
        Subscribe(request_id=0UL, track=repair_test_track, params=[]),
        50000L,
      )
      assert_true(sub is [SubscribeOk(..)])
      let done = { ..hdr, op: loop_op_publish_done, }
      match ending {
        "lost" => ()
        "wrong-slot" =>
          tcp.write(
            @cascade.encode_loop_frame(
              { ..done, track_slot: 52U, },
              b""[:],
              b"\x02"[:],
            ),
          )
        "trailing" =>
          tcp.write(@cascade.encode_loop_frame(done, b""[:], b"\x02\x00"[:]))
        "normal" =>
          tcp.write(@cascade.encode_loop_frame(done, b""[:], b"\x02"[:]))
        _ => {
          let origin = @cascade.encode_loop_frame(
            { ..hdr, op: loop_op_replay_origin, group_id: 1UL, },
            b""[:],
            b""[:],
          )
          tcp.write(origin)
          if ending == "duplicate-origin" {
            tcp.write(origin)
          }
        }
      }
    })
    let reply = viewer.control_replies(0UL, 150000L)
    guard reply is [PublishDone(status_code~, stream_count~, ..)] else {
      fail("missing completion for \{ending}")
    }
    assert_eq(status_code, expected, msg=ending)
    assert_eq(stream_count, 0UL)
    assert_true(rt.relay.subscription_track(viewer.pc.peer_id, 0UL) is None)
  }
}

///|
async test "L2 subgroup reset removes a partial cache entry and rejects its late continuation" {
  let rt = fetch_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  let tr = repair_test_track
  let viewer = rt.relay.add_peer().unwrap()
  with_sibling_media(rt, ctx, b"", (tcp, hdr) => {
    assert_true(rt.relay.subscribe(viewer, 7UL, tr) is Ok(..))
    let tid = rt.relay.find_track(tr).unwrap()
    let fragments = []
    @cascade.encode_object_to_loop_frames(
      51U,
      sibling_object(6UL, 65537),
      fragments,
    )
    assert_eq(fragments.length(), 3)
    tcp.write(fragments[0])
    while rt.cascade_bytes_total == 0UL {
      @async.sleep(1)
    }
    assert_eq(rt.cascade_bytes_total, 32768UL)
    assert_true(rt.relay.track_cache_bytes(tid).unwrap() > 0L)
    guard rt.relay.poll_peer_next(viewer, 0UL)
      is SendSubgroupObject(stream_id~, payload~, ..) else {
      fail("missing first slice")
    }
    assert_eq(payload.length(), 32768)
    let reset = {
      ..hdr,
      op: @cascade.loop_op_subgroup_reset,
      group_id: 6UL,
      subgroup_id: 1U,
      object_id: @wire.reset_malformed_track.to_uint(),
    }
    tcp.write(@cascade.encode_loop_frame(reset, b""[:], b""[:]))
    tcp.write(fragments[1])
    tcp.write(fragments[2])
    while rt.cascade_bytes_total < 65537UL {
      @async.sleep(1)
    }
    assert_eq(rt.relay.track_cache_bytes(tid), Some(0L))
    assert_eq(
      rt.relay.poll_peer_next(viewer, 1UL),
      ResetStream(stream_id~, code=@wire.reset_malformed_track),
    )
    assert_eq(rt.relay.poll_peer_next(viewer, 2UL), Idle)
    tcp.write(
      encode_l2_ctrl_frame(loop_op_publish_done, 51U, b"\x02"[:]).unwrap(),
    )
  })
}

///|
async test "an expired multi-slice replay does not hide or age the next live object" {
  let rt = fetch_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  with_sibling_media(rt, ctx, b"\x04\x2a", (tcp, hdr) => {
    let old = { ..hdr, op: loop_op_replay_origin, group_id: 1UL, }
    tcp.write(@cascade.encode_loop_frame(old, b""[:], b""[:]))
    let fragments = []
    @cascade.encode_object_to_loop_frames(
      51U,
      sibling_object(6UL, 32769),
      fragments,
    )
    @cascade.encode_object_to_loop_frames(
      51U,
      sibling_object(7UL, 12),
      fragments,
    )
    for frame in fragments {
      tcp.write(frame)
    }
    while rt.cascade_bytes_total == 0UL {
      @async.sleep(1)
    }
    assert_eq(rt.cascade_bytes_total, 12UL)
    assert_eq(
      rt.relay.query_track_status(repair_test_track),
      Some(Some((7UL, 0UL))),
    )
    tcp.write(
      encode_l2_ctrl_frame(loop_op_publish_done, 51U, b"\x02"[:]).unwrap(),
    )
  })
}
