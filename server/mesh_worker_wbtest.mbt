///|
async test "mTLS ingress preserves object order, FIN and RESET on an authenticated sibling stream" {
  let rt = WorkerRuntime::new(
    loopback_worker_config().with_overrides(workers=2),
  )
  with_loopback_worker(rt, (ready, _) => {
    let source = WorkerTestLink::new(rt, ready, mesh=true)
    defer source.udp.close()
    source.setup()
    let track = repair_test_track
    source.send(
      0UL,
      Publish(request_id=0UL, track~, track_alias=3UL, params=[], track_properties=[]),
    )
    assert_true(source.control(0UL) is RequestOk(..))
    let tcp = open_loop_viewer(rt, ready.loop_addr, slot=b'\x01')
    defer tcp.close()
    tcp.write(sibling_request_frame(track, 13U, false))
    let (ack, _, _) = @cascade.read_loop_frame(tcp)
    assert_eq(ack.op, @cascade.loop_op_sub_track)
    assert_eq(ack.flags, b'\x01')
    // A reset must retire only its own subgroup. The next group must still
    // be delivered on this very same L2 subscription.
    for (gid, reset) in [(17UL, false), (18UL, true), (19UL, false)] {
      let frame = worker_test_subgroup(gid, end_of_group=!reset)
      let sid = source.client.open_uni()
      source.client.write(sid, frame, fin=!reset)
      source.flush()
      let (obj, _, body) = @cascade.read_loop_frame(tcp)
      assert_eq(obj.op, @cascade.loop_op_object_slice)
      assert_eq((obj.track_slot, obj.group_id, obj.subgroup_id), (13U, gid, 5U))
      assert_eq(body, b"frame")
      if reset {
        // Wait for the sibling to observe the object before abandoning its
        // stream. Otherwise QUIC can discard the unsent header legitimately.
        source.client.sender.abandon(sid, @wire.reset_too_far_behind)
        source.flush()
      }
      let (ctl, props, payload) = @cascade.read_loop_frame(tcp)
      assert_eq((ctl.track_slot, ctl.group_id, ctl.subgroup_id), (13U, gid, 5U))
      assert_true(props.is_empty() && payload.is_empty())
      if reset {
        assert_eq(ctl.op, @cascade.loop_op_subgroup_reset)
        assert_eq(ctl.object_id, @wire.reset_too_far_behind.to_uint())
        assert_eq(ctl.flags, b'\x00')
      } else {
        assert_eq(ctl.op, @cascade.loop_op_subgroup_fin)
        assert_eq(ctl.flags, @cascade.loop_flag_sg_eog)
      }
    }
    tcp.write(
      encode_l2_ctrl_frame(@cascade.loop_op_unsub_track, 13U, b""[:]).unwrap(),
    )
    assert_true(tcp.read_some() is None)
    assert_eq(rt.sibling_sink_count, 0)
    assert_true(rt.sibling_sinks.is_empty())
  })
}

///|
async test "a missing L3 track fails the QMUX waiter and a fresh subscription reuses the mesh connection" {
  let cfg = loopback_worker_config()
  let origin = WorkerRuntime::new(cfg.with_overrides(node_id=2))
  let edge = WorkerRuntime::new(cfg)
  let ctx = new_mirror_ctx()
  let track = repair_test_track
  with_loopback_worker(origin, (ready, group) => {
    publish_lifecycle_origin(
      ctx.dir,
      track.track_ns,
      mesh_addr=ready.mesh_addr.unwrap().to_string(),
    )
    group.spawn_bg(no_wait=true, () => {
      edge.run_l3_mesh_puller(ctx, group, [origin.mesh_ca_cert_der])
    })
    defer edge.stop()
    let viewer = QmuxTestSocket::new()
    let peer = viewer.open(edge, ctx, group)
    viewer.request(Subscribe(request_id=0UL, track~, params=[]))
    guard viewer.response() is RequestError(error_code~, ..) else {
      fail("missing tracks must never receive a premature SUBSCRIBE_OK")
    }
    assert_eq(error_code, @wire.req_err_does_not_exist)
    assert_true(peer.pending_rendezvous.is_empty())
    assert_true(edge.relay.subscription_track(peer.peer_id, 0UL) is None)
    assert_true(edge.active_l3_pulls.is_empty())
    assert_true(edge.l3_origin_penalty_until_ms.contains(2))
    assert_eq(edge.upstream_setup_hist.count, 0UL)
    assert_eq(origin.mesh_conns.length(), 1)
    let cid = origin.mesh_conns.keys().to_array()[0]

    let publisher = origin.relay.add_peer().unwrap()
    let id = origin.relay
      .register_publisher(publisher, track, 3UL, kind=Video)
      .unwrap()
    viewer.request(Subscribe(request_id=4UL, track~, params=[]), sid=4UL)
    assert_true(viewer.response(sid=4UL) is SubscribeOk(..))
    assert_eq(origin.mesh_conns.length(), 1)
    assert_true(origin.mesh_conns.contains(cid))
    assert_eq(origin.relay.track_subscriber_count(id), 1)
    assert_eq(edge.upstream_setup_hist.count, 1UL)
    assert_eq(edge.relay.subscription_track(peer.peer_id, 4UL), Some(track))
    assert_eq(edge.active_cascade_pull_count(), 1)
    viewer.finish()
    edge.reap_idle_cascade_pulls(
      edge.active_l3_pulls[@relay.encode_track_key(track)].opened_ms + 1000UL,
    )
    while origin.relay.has_active_subs(track) {
      @async.sleep(2)
    }
    assert_true(edge.active_l3_pulls.is_empty())
    assert_false(edge.relay.is_publisher_bound(track))
  })
}

///|
async test "one live mTLS origin shares two pulls, retires both and serves a new request on the same connection" {
  let ctx = new_mirror_ctx()
  let cfg = lifecycle_config().with_overrides(
    server_mode=Relay,
    auto_room_catalog=false,
    cert_seed=Bytes::make(32, b'\x46'),
  )
  let edge = WorkerRuntime::new(cfg)
  let origin = WorkerRuntime::new(
    cfg.with_overrides(node_id=2, mesh_listen_udp="127.0.0.1:0"),
  )
  let video = repair_test_track
  let audio = { ..video, name: b"audio", }
  let peer = origin.relay.add_peer().unwrap()
  let v = origin.relay.register_publisher(peer, video, 3UL, kind=Video).unwrap()
  let a = origin.relay.register_publisher(peer, audio, 4UL, kind=Audio).unwrap()
  @async.with_timeout(15000, () => {
    @async.with_task_group(group => {
      let mut ready : WorkerReadyInfo? = None
      group.spawn_bg(no_wait=true, () => {
        origin.run(on_ready=i => ready = Some(i))
      })
      defer origin.stop()
      while ready is None {
        @async.sleep(2)
      }
      let info = ready.unwrap()
      guard info.mesh_addr is Some(addr) else {
        fail("mesh server was not bound")
      }
      publish_lifecycle_origin(
        ctx.dir,
        video.track_ns,
        mesh_addr=addr.to_string(),
      )
      group.spawn_bg(no_wait=true, () => {
        edge.run_l3_mesh_puller(ctx, group, [origin.mesh_ca_cert_der])
      })
      defer edge.stop()
      for tr in [video, audio] {
        assert_true(edge.handle_sub_miss(ctx, tr))
        assert_true(edge.handle_sub_miss(ctx, tr))
      }
      for tr in [video, audio] {
        while !edge.relay.is_publisher_bound(tr) {
          assert_true(
            edge.active_l3_pulls.contains(@relay.encode_track_key(tr)),
            msg="mesh request failed before setup",
          )
          @async.sleep(2)
        }
      }
      assert_eq(origin.mesh_conns.length(), 1)
      assert_eq(origin.relay.track_subscriber_count(v), 1)
      assert_eq(origin.relay.track_subscriber_count(a), 1)
      assert_eq(edge.active_cascade_pull_count(), 2)
      let cid = origin.mesh_conns.keys().to_array()[0]
      let video_key = @relay.encode_track_key(video)
      let first = edge.active_l3_pulls[video_key]
      ignore(origin.relay.on_object_chunk(peer, repair_test_chunk(), 13UL))
      origin.relay.on_subgroup_finished(peer, 3UL, 17UL, true, subgroup_id=5UL)
      while !first.saw_frame {
        @async.sleep(2)
      }
      assert_eq(edge.cascade_bytes_total, 10UL)
      edge.reap_idle_cascade_pulls(first.opened_ms + 1000UL)
      assert_eq(edge.active_cascade_pull_count(), 0)
      while origin.relay.has_active_subs(video) ||
            origin.relay.has_active_subs(audio) {
        @async.sleep(2)
      }
      assert_false(edge.relay.is_publisher_bound(video))
      assert_false(edge.relay.is_publisher_bound(audio))
      assert_true(edge.handle_sub_miss(ctx, video))
      let next = edge.active_l3_pulls[video_key]
      assert_false(physical_equal(first, next))
      assert_false(next.saw_frame)
      while !edge.relay.is_publisher_bound(video) {
        @async.sleep(2)
      }
      assert_eq(origin.mesh_conns.length(), 1)
      assert_true(origin.mesh_conns.contains(cid))
      assert_eq(origin.relay.track_subscriber_count(v), 1)
      // A delayed cancellation for the first attempt cannot tear down the replacement.
      assert_true(edge.mesh_commands.try_put(StopPull(first)))
      let missing = { ..video, name: b"nonexistent", }
      assert_true(edge.handle_sub_miss(ctx, missing))
      while edge.active_l3_pulls.contains(@relay.encode_track_key(missing)) {
        @async.sleep(2)
      }
      assert_true(edge.is_current_mesh_pull(next))
      assert_true(edge.relay.is_publisher_bound(video))
      assert_true(edge.l3_origin_penalty_until_ms.contains(2))
      origin.mesh_conns[cid].closed = true
      while !origin.mesh_conns.is_empty() || !edge.active_l3_pulls.is_empty() {
        @async.sleep(2)
      }
      assert_true(origin.mesh_peer_to_cid.is_empty())
      assert_true(origin.mesh_sess_refs.is_empty())
      assert_false(origin.relay.has_active_subs(video))
      assert_false(edge.relay.is_publisher_bound(video))
    })
  })
}

///|
async test "a mesh setup in progress frees a cancelled slot and rejects excess work without leaking the link" {
  let silent = @socket.UdpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer silent.close()
  let addr = silent.addr.to_string()
  let ctx = new_mirror_ctx()
  let edge = WorkerRuntime::new(lifecycle_config())
  let commands : @async.Queue[MeshCommand] = @async.Queue(
    kind=Blocking(internal_queue_cap),
  )
  let node : UInt16 = 2
  let links = Map([(node, commands)])
  let push = fn(i : Int32) raise {
    let tr = {
      ..repair_test_track,
      name: @cluster.string_to_utf8_bytes("mesh-\{i}"),
    }
    let pull : ActiveL3Pull = {
      track: tr,
      origin_node: node,
      opened_ms: 0UL,
      candidates: [(node, addr, b'\x01')],
      next_cand_idx: 1,
      saw_frame: false,
    }
    edge.active_l3_pulls[@relay.encode_track_key(tr)] = pull
    assert_true(commands.try_put(StartPull(pull, addr, b'\x01')))
    pull
  }
  let first = push(0)
  for i in 1..<internal_queue_cap {
    ignore(push(i))
  }
  @async.with_timeout(5000, () => {
    @async.with_task_group(group => {
      let job = group.spawn(() => {
        edge.run_l3_mesh_origin_worker(
          ctx,
          node,
          addr,
          b'\x01',
          commands,
          links,
          [edge.mesh_ca_cert_der],
        )
      })
      // Seeing the first Initial means the queued commands have been processed.
      let (n, _) = silent.recvfrom(FixedArray::make(65536, b'\x00'))
      assert_true(n > 0)
      assert_eq(edge.active_cascade_pull_count(), internal_queue_cap)
      edge.active_l3_pulls.remove(@relay.encode_track_key(first.track))
      assert_true(commands.try_put(StopPull(first)))
      let replacement = push(0)
      let overflow = push(internal_queue_cap)
      while edge.is_current_mesh_pull(overflow) {
        @async.sleep(1)
      }
      assert_true(edge.is_current_mesh_pull(replacement))
      assert_eq(edge.active_cascade_pull_count(), internal_queue_cap)
      assert_true(edge.l3_origin_penalty_until_ms.contains(node))
      edge.stop()
      job.wait()
      assert_true(links.is_empty())
      assert_true(edge.active_l3_pulls.is_empty())
      assert_false(commands.try_put(StopPull(replacement)) catch { _ => false })
    })
  })
}
