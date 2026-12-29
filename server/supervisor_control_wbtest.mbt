///|
test "child bootstrap keeps listeners on slot zero and round-trips origins and public settings" {
  let public_key = Bytes::make(32, b'\x42')
  let cfg = config_with_env(
    {
      "LUNACAST_ADMIN_TOKEN": "test-only-admin-token",
      "LUNACAST_REDIS_PASSWORD": "test-only-redis-password",
      "LUNACAST_AUTH_JWT_ED25519_PUB": encode_hex_bytes(public_key[:]),
      "LUNACAST_ETCD_TOKEN": "test-etcd",
      "LUNACAST_AUTH_REQUIRED_ROOT": "room/meeting",
      "LUNACAST_REVOCATION_FILE": "revoked.list",
    },
    args=[
      "--public-uri=moqt://relay.example:443", "--admin-http=127.0.0.1:9000", "--ws-listen=127.0.0.1:9001",
      "--mesh-listen=127.0.0.1:9002", "--mesh-advertise=mesh.example:9002", "--cluster-endpoints=127.0.0.1:9003,127.0.0.1:9004",
      "--redis-username=worker", "--trusted-cert-files=a.der,b.der", "--allowed-origins=https://one.example,https://two.example",
      "--auto-room-catalog", "--enable-debug-http=true", "--allow-private-webhooks=true",
      "--allow-insecure-transport", "--cascade-reannounce=true", "--server-mode=relay",
      "--log-format=json",
    ],
  )
  let env = build_child_non_secret_env(cfg)
  for
    key in [
      "LUNACAST_ADMIN_TOKEN", "LUNACAST_CLUSTER_SECRET", "LUNACAST_AUTH_JWT_SECRET",
      "LUNACAST_ETCD_TOKEN", "LUNACAST_REDIS_PASSWORD",
    ] {
    assert_false(env.contains(key))
  }
  for kind in [StandaloneDir, EtcdDir, RedisDir, GossipDir] {
    let parsed = config_with_env(env, args=[
      "--cluster=" + cluster_kind_flag(kind),
    ])
    assert_eq(parsed.cluster_kind, kind)
  }
  for slot in [0, 1] {
    for require_origin in [false, true] {
      let args : Array[String] = []
      append_worker_tail_args(
        { ..cfg, require_origin, },
        slot,
        "127.0.0.1:0",
        args,
      )
      assert_eq(
        args.iter().filter(v => v == "--allow-private-webhooks=true").count(),
        1,
      )
      for flag in args {
        assert_false(
          flag.contains(cfg.redis_password) ||
          flag.contains(cfg.admin_token) ||
          flag.contains(cfg.etcd_token),
        )
      }
      let child = config_with_env(env, args~)
      assert_eq(child.allowed_origins, cfg.allowed_origins)
      assert_eq(child.require_origin, require_origin)
      assert_eq(child.auth_required_root, cfg.auth_required_root)
      assert_eq(child.auth_jwt_ed25519_pub, public_key)
      assert_eq(child.revocation_file, "revoked.list")
      assert_eq(child.public_uri, cfg.public_uri)
      assert_eq(child.trusted_cert_files, cfg.trusted_cert_files)
      assert_eq(child.server_mode, Relay)
      assert_eq(child.log_format, Json)
      assert_true(child.cascade_reannounce && child.allow_insecure_transport)
      assert_true(child.auto_room_catalog && child.enable_debug_http)
      if slot == 0 {
        assert_eq(child.ws_listen_tcp, cfg.ws_listen_tcp)
        assert_eq(child.admin_http, cfg.admin_http)
        assert_eq(child.redis_username, cfg.redis_username)
        assert_eq(child.cluster_endpoints, cfg.cluster_endpoints)
        assert_eq(child.mesh_advertise, cfg.mesh_advertise)
        assert_eq(child.mesh_listen_udp, cfg.mesh_listen_udp)
      } else {
        assert_true(
          child.admin_http.is_empty() && child.ws_listen_tcp.is_empty(),
        )
        assert_true(
          child.cluster_endpoints.is_empty() && child.redis_username.is_empty(),
        )
        assert_true(
          child.mesh_advertise.is_empty() && child.mesh_listen_udp.is_empty(),
        )
      }
    }
  }
  let tls_cfg = { ..cfg, tls_cert_file: "cert.pem", tls_key_file: "key.pem", }
  for w in [0, 1] {
    let flags = []
    append_worker_tail_args(tls_cfg, w, "127.0.0.1:0", flags)
    assert_eq(flags.contains("--tls-cert-file=cert.pem"), w == 0)
    assert_eq(flags.contains("--tls-key-file=key.pem"), w == 0)
  }
}

///|
test "supervisor accepts bound UDP endpoints but only loopback sibling control endpoints" {
  let loop_pair = b"127.0.0.1:4433|127.0.0.1:8000"
  guard parse_worker_ready_pair(loop_pair[:], require_loopback_udp=true)
    is Some((addr, control)) else {
    fail("valid worker readiness was refused")
  }
  assert_true(@driver.addr_eq(addr, @socket.Addr::parse("127.0.0.1:4433")))
  assert_eq(control, "127.0.0.1:8000")
  let direct = b"0.0.0.0:4433|[::1]:8000"
  assert_true(
    parse_worker_ready_pair(direct[:], require_loopback_udp=true) is None,
  )
  assert_true(
    parse_worker_ready_pair(direct[:], require_loopback_udp=false) is Some(_),
  )
  for
    invalid in [
      b"\xff", b"", b"127.0.0.1:1", b"|127.0.0.1:2", b"127.0.0.1:1|", b"127.0.0.1:1|127.0.0.1:2|bad",
      b"127.0.0.1:1|192.0.2.1:8000", b"127.0.0.1:1|127.0.0.1", b"127.0.0.1:1|127.0.0.1:0",
      b"127.0.0.1:0|127.0.0.1:2", b"invalid|127.0.0.1:2",
    ] {
    assert_true(
      parse_worker_ready_pair(invalid[:], require_loopback_udp=false) is None,
    )
  }
}

///|
async test "supervisor sends the sparse sibling table over a real authenticated loopback connection" {
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  let key = Bytes::make(32, b'\x62')
  let slots : FixedArray[String?] = [
    Some("127.0.0.1:10"),
    None,
    Some("127.0.0.1:12"),
  ]
  let table = encode_sibling_table_payload(slots)
  assert_eq(table, b"0@127.0.0.1:10,2@127.0.0.1:12")
  assert_false(
    send_ctrl_to_worker(
      key[:],
      "invalid",
      @cascade.loop_op_set_siblings,
      table[:],
    ),
  )
  @async.with_timeout(5000, () => {
    @async.with_task_group(group => {
      let rx = group.spawn(() => {
        let (tcp, _) = listener.accept()
        defer tcp.close()
        assert_eq(
          @cascade.perform_loop_server_handshake(tcp, b'\x00', key[:]),
          b'\xff',
        )
        let (header, props, payload) = @cascade.read_loop_frame(tcp)
        assert_eq(header.op, @cascade.loop_op_set_siblings)
        assert_eq(header.track_slot, 255U)
        assert_true(props.is_empty())
        assert_eq(payload, table)
      })
      assert_true(
        send_ctrl_to_worker(
          key[:],
          listener.addr.to_string(),
          @cascade.loop_op_set_siblings,
          table[:],
        ),
      )
      rx.wait()
    })
  })
}
