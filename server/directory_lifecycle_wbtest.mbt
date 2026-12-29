///|
fn lifecycle_config() -> LunaCastConfig raise {
  LunaCastConfig::default().with_overrides(
    node_id=1,
    listen_udp="127.0.0.1:0",
    admin_http="127.0.0.1:0",
    admin_token=route_admin_token,
    admin_rate_limit_rpm=0,
    auth_jwt_secret=route_jwt_key,
    cluster_secret=Bytes::make(32, b'\x5a'),
    server_mode=Sfu,
    auto_room_catalog=true,
  )
}

///|
async test "directory defaults select the configured adapter without contacting a service" {
  let base = lifecycle_config()
  for kind in [EtcdDir, RedisDir, StandaloneDir] {
    let (d, gossip) = build_directory(base.with_overrides(cluster_kind=kind))
    assert_true(gossip is None)
    assert_true(d.healthy_nodes(now_ms=0UL).is_empty())
    assert_eq(d.full_resync_count(), 0UL)
  }
  let (gossip_dir, gossip) = build_directory(
    base.with_overrides(cluster_kind=GossipDir, gossip_listen_udp=""),
  )
  guard gossip is Some(g) else { fail("missing gossip socket") }
  defer g.close()
  assert_true(gossip_dir.healthy_nodes(now_ms=0UL).is_empty())
}

///|
async fn publish_lifecycle_origin(
  dir : &@cluster.ClusterDirectory,
  ns : @wire.TrackNamespace,
  node~ : UInt16 = 2,
  cost~ : UInt32 = 100U,
  mesh_addr~ : String = "127.0.0.1:4434",
) -> Unit {
  dir.register_or_renew_node(
    {
      node_id: node,
      public_uri: "moqt://localhost:4433",
      mesh_addr,
      worker_count: b'\x01',
      status: Healthy,
      revision: 1UL,
      lease_until_ms: 0UL,
      node_epoch: 7UL,
    },
    ttl_ms=60000UL,
    now_ms=0UL,
  )
  assert_true(
    dir.publish_route(
      {
        namespace_prefix: ns,
        origin_node: node,
        hop_count: b'\x00',
        revision: 1UL,
        lease_until_ms: 0UL,
        hop_path: [node],
        route_cost: cost,
        origin_epoch: 7UL,
      },
      ttl_ms=60000UL,
      now_ms=0UL,
    ),
  )
}

///|
async test "directory sync mirrors external leases, mute and revocations, then withdraws from the sibling" {
  let cfg = lifecycle_config().with_overrides(
    workers=2,
    public_uri="moqt://local:4443",
    mesh_advertise="127.0.0.1:4444",
  )
  let owner = WorkerRuntime::new(cfg)
  defer owner.close_l2_ctrl_conns()
  let sibling = WorkerRuntime::new(cfg.with_overrides(worker_slot=b'\x01'))
  let source = new_mirror_ctx()
  source.bound_quic_addr = Some(@socket.Addr::parse("127.0.0.1:12345"))
  let target = new_mirror_ctx()
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  owner.register_sibling_loop(b'\x01', listener.addr.to_string())
  let audio : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"team", b"ben"], },
    name: b"audio",
  }
  publish_lifecycle_origin(source.dir, audio.track_ns)
  assert_true(
    source.dir.publish_track_mute(
      { track: audio, muted: true, revision: 1UL, lease_until_ms: 0UL, },
      ttl_ms=60000UL,
      now_ms=0UL,
    ),
  )
  for rt in [owner, sibling] {
    for
      (room, uid, gen) in [
        ("team", "alice", 1L),
        ("other", "alice", 1L),
        ("team", "zed", 1L),
        ("other", "zed", 3L),
      ] {
      assert_true(
        rt.rooms.auto_register_published_track(
          room,
          uid,
          "audio",
          @sfu.ParticipantCapabilities::standard(),
          0UL,
          token_generation=gen,
        )
        is Some(_),
      )
    }
  }
  for subject in [encode_room_revocation_key("team", "alice"), "zed"] {
    assert_true(
      source.dir.publish_revocation(
        { subject, revoke_below_gen: 3L, revision: 1UL, lease_until_ms: 0UL, },
        ttl_ms=60000UL,
        now_ms=0UL,
      ),
    )
  }
  @async.with_timeout(6000, () => {
    @async.with_task_group(group => {
      group.spawn_bg(no_wait=true, () => {
        sibling.run_l2_loop_server(target, listener, _ => ())
      })
      group.spawn_bg(no_wait=true, () => {
        owner.run_directory_sync_loop(source, None)
      })
      while !owner.directory_ready ||
            !sibling.auth.is_subject_revoked("zed", 2L) ||
            !sibling.relay.is_track_muted(audio) ||
            target.dir.healthy_routes(exclude_node=1, now_ms=0UL).is_empty() {
        @async.sleep(2)
      }
      let registered = source.dir.get_node(1, now_ms=0UL).unwrap()
      assert_eq(registered.public_uri, cfg.public_uri)
      assert_eq(registered.mesh_addr, cfg.mesh_advertise)
      assert_true(target.dir.get_node(2, now_ms=0UL) is Some(_))
      source.dir.withdraw_route(audio.track_ns, 2)
      source.dir.remove_node(2)
      while target.dir.get_node(2, now_ms=0UL) is Some(_) ||
            !target.dir.healthy_routes(exclude_node=1, now_ms=0UL).is_empty() {
        @async.sleep(2)
      }
      for rt in [owner, sibling] {
        assert_true(rt.relay.is_track_muted(audio))
        assert_true(rt.auth.is_subject_revoked("alice", 2L, room_id="team"))
        assert_false(rt.auth.is_subject_revoked("alice", 2L, room_id="other"))
        assert_false(rt.rooms.has_participant("team", "alice"))
        assert_true(rt.rooms.has_participant("other", "alice"))
        assert_false(rt.rooms.has_participant("team", "zed"))
        // A delayed policy snapshot must leave a rejoined generation intact.
        assert_true(rt.rooms.has_participant("other", "zed"))
      }
    })
  })
}

///|
async test "directory outage suspends grants and reports local-only moderation to the administrator" {
  let store = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer store.close()
  let cfg = lifecycle_config().with_overrides(cluster_kind=RedisDir, cluster_endpoints=[
    store.addr.to_string(),
  ])
  let worker = WorkerRuntime::new(cfg)
  let (dir, _) = build_directory(cfg)
  let ctx = { ..new_mirror_ctx(), dir, }
  ctx.bound_quic_addr = Some(@socket.Addr::parse("127.0.0.1:12345"))
  let http = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  defer http.close()
  let fixture : AdminFixture = { base: "http://\{http.addr}", worker, }
  @async.with_timeout(8000, () => {
    @async.with_task_group(group => {
      group.spawn_bg(no_wait=true, () => {
        while !@async.is_being_cancelled() {
          let (conn, _) = store.accept()
          defer conn.close()
          if conn.read_some() is Some(_) {
            conn.write(b"-ERR directory offline\r\n")
          }
        }
      })
      group.spawn_bg(no_wait=true, () => {
        http.run_forever((req, body, conn) => {
          handle_admin_request(worker, ctx, req, body, conn, _ => ())
        })
      })
      worker.set_directory_ready(true)
      group.spawn_bg(no_wait=true, () => {
        worker.run_directory_sync_loop(ctx, None)
      })
      while worker.directory_ready {
        @async.sleep(2)
      }
      assert_true(worker.auth.policy_unavailable)
      let path = "/rooms/team/participants"
      ignore(fixture.request(Post, path, 200, body=b"{\"uid\":\"alice\"}"))
      for who in ["alice", "bob"] {
        let url = path + "/" + who
        for action in ["/mute", "/kick"] {
          let body = if who == "bob" && action == "/mute" {
            b"{\"track\":\"audio\"}"
          } else {
            b"{}"
          }
          let response = fixture.request(Post, url + action, 503, body~)
          guard @json.parse(response[:]) is Object(obj) &&
            obj["sync_state"] is Object(sync) else {
            fail(response)
          }
          assert_eq(obj["ok"], false)
          assert_eq(obj["cluster_synced"], false)
          assert_eq(sync["local_applied"], true)
          assert_eq(sync["directory_persisted"], false)
          if action == "/kick" {
            assert_eq(obj["kicked_locally"], true)
            assert_true(worker.auth.is_subject_revoked(who, 1L, room_id="team"))
            assert_false(worker.rooms.has_participant("team", who))
          } else {
            assert_eq(obj["muted"], true)
            assert_true(
              worker.is_track_role_muted({
                track_ns: {
                  parts: [b"room", b"team", @cluster.string_to_utf8_bytes(who)],
                },
                name: b"audio",
              }),
            )
          }
        }
      }
    })
  })
}
