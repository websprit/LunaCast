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
