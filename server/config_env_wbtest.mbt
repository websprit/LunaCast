///|
/// Supply only the test settings. In particular, no token or key is inherited
/// from the developer's environment or from the runner's deployment context.
fn config_with_env(
  env : Map[String, String],
  args~ : Array[String] = [],
) -> LunaCastConfig raise {
  match parse_server_config(args[:], key => env.get(key)) {
    Ok(cfg) => cfg
    Err(err) => fail(err)
  }
}

///|
test "configuration resolves pod ordinals and gives explicit node IDs precedence" {
  let pods : Map[String, String] = {
    "POD_NAME": "worker-4",
    "HOSTNAME": "worker-0",
  }
  for
    flag in [
      "--node-id-from-hostname", "--node-id=auto", "--node-id-from-hostname=1",
    ] {
    assert_eq(config_with_env(pods, args=[flag]).node_id.to_int(), 5)
    assert_eq(
      config_with_env(pods, args=[flag, "--node-id=19"]).node_id.to_int(),
      19,
    )
  }
  pods["LUNACAST_NODE_ID"] = "pod-7"
  assert_eq(config_with_env(pods, args=["--node-id=auto"]).node_id.to_int(), 8)
  assert_eq(config_with_env(pods, args=["--node-id=1"]).node_id.to_int(), 1)
  pods["LUNACAST_NODE_ID"] = ""
  pods["POD_NAME"] = ""
  assert_eq(config_with_env(pods, args=["--node-id=auto"]).node_id.to_int(), 1)
  for value in ["", "0", "65536"] {
    pods["HOSTNAME"] = value
    assert_true(
      parse_server_config(["--node-id=auto"], k => pods.get(k)) is Err(_),
    )
  }
}

///|
test "environment config accepts typed limits and direct overrides win over deployment defaults" {
  let env : Map[String, String] = {
    "LUNACAST_CASCADE_LINK_COST": "100000",
    "LUNACAST_CASCADE_REANNOUNCE": "1",
    "LUNACAST_CASCADE_REANNOUNCE_HOLDDOWN_MS": "60000",
    "LUNACAST_MAX_ROOMS_PER_NODE": "65535",
    "LUNACAST_MAX_PARTICIPANTS_PER_ROOM": "1",
    "LUNACAST_MAX_PUBLISH_OPS_PER_TRACK": "0",
    "LUNACAST_NODE_CACHE_MIB": "1048576",
    "LUNACAST_MAX_CATALOG_BYTES": "4096",
    "LUNACAST_ADMIN_RATE_LIMIT_RPM": "100000",
    "LUNACAST_SERVER_MODE": "SFU",
    "LUNACAST_LOG_FORMAT": "json",
    "LUNACAST_WT_MAX_SESSIONS": "16",
    "LUNACAST_AGENT_DISPATCH_WEBHOOK": "https://agent.example/test",
    "LUNACAST_MESH_ADVERTISE": "relay.example:443",
    "LUNACAST_AUTO_ROOM_CATALOG": "true",
    "LUNACAST_ALLOW_UNAUTHENTICATED": "true",
    "LUNACAST_ALLOW_INSECURE_TRANSPORT": "1",
    "LUNACAST_ALLOW_PRIVATE_WEBHOOKS": "1",
    "LUNACAST_AUTH_REQUIRED_ROOT": "/room",
    "LUNACAST_AUTH_ISSUER": "test-issuer",
    "LUNACAST_AUTH_AUDIENCE": "test-audience",
    "LUNACAST_REVOCATION_FILE": "revocations.txt",
  }
  let cfg = config_with_env(env)
  assert_eq(cfg.cascade_link_cost, 100000U)
  assert_true(cfg.cascade_reannounce)
  assert_eq(cfg.cascade_reannounce_holddown_ms, 60000)
  assert_eq(cfg.max_rooms_per_node, 65535)
  assert_eq(cfg.max_participants_per_room, 1)
  assert_eq(cfg.max_publish_ops_per_track, 0)
  assert_eq(cfg.node_cache_mib, 1048576)
  assert_eq(cfg.max_catalog_bytes, 4096)
  assert_eq(cfg.admin_rate_limit_rpm, 100000)
  assert_eq(cfg.server_mode, Sfu)
  assert_eq(cfg.log_format, Json)
  assert_eq(cfg.wt_max_sessions, 16UL)
  assert_eq(cfg.agent_dispatch_webhook, "https://agent.example/test")
  assert_eq(cfg.mesh_advertise, "relay.example:443")
  assert_true(cfg.auto_room_catalog && cfg.allow_unauthenticated)
  assert_true(cfg.allow_insecure_transport && cfg.allow_private_webhooks)
  assert_eq(cfg.auth_required_root, "/room")
  assert_eq(cfg.auth_issuer, "test-issuer")
  assert_eq(cfg.auth_audience, "test-audience")
  assert_eq(cfg.revocation_file, "revocations.txt")
  let command = config_with_env(env, args=[
    "--auto-room-catalog=false", "--allow-unauthenticated=0", "--allow-private-webhooks=false",
    "--allow-insecure-transport=false", "--server-mode=relay", "--log-format=text",
    "--agent-dispatch-webhook=https://example.org/notify", "--mesh-advertise=edge:7000",
    "--mesh-sni=mesh.example", "--auth-issuer=cli-issuer", "--auth-audience=cli-audience",
    "--auth-required-root=/dev", "--max-participants-per-room=16", "--node-cache-mib=0",
  ])
  assert_false(command.auto_room_catalog || command.allow_unauthenticated)
  assert_false(
    command.allow_insecure_transport || command.allow_private_webhooks,
  )
  assert_eq(command.server_mode, Relay)
  assert_eq(command.log_format, Text)
  assert_eq(command.agent_dispatch_webhook, "https://example.org/notify")
  assert_eq(command.mesh_advertise, "edge:7000")
  assert_eq(command.mesh_sni, "mesh.example")
  assert_eq(command.auth_issuer, "cli-issuer")
  assert_eq(command.auth_audience, "cli-audience")
  assert_eq(command.auth_required_root, "/dev")
  assert_eq(command.max_participants_per_room, 16)
  assert_eq(command.node_cache_mib, 0)
  env["LUNACAST_SERVER_MODE"] = "relay"
  env["LUNACAST_LOG_FORMAT"] = "text"
  let relay = config_with_env(env)
  assert_eq(relay.server_mode, Relay)
  assert_eq(relay.log_format, Text)
}

///|
test "invalid deployment limits and short secret values fail with the setting name" {
  for
    (setting, value) in [
      ("NODE_ID", "0"),
      ("LOCAL_L2_SECRET", "ab"),
      ("CLUSTER_SECRET", "zz"),
      ("CERT_SEED", "ab"),
      ("ADMIN_TOKEN", "short"),
      ("AUTH_JWT_SECRET", "short"),
      ("AUTH_JWT_SECRET_HEX", "ff"),
      ("AUTH_JWT_ED25519_PUB", "aa"),
      ("WEBHOOK_SECRET", "short"),
      ("WEBHOOK_SECRET_HEX", "g"),
      ("CASCADE_LINK_COST", "0"),
      ("CASCADE_REANNOUNCE_HOLDDOWN_MS", "99"),
      ("MAX_ROOMS_PER_NODE", "65536"),
      ("MAX_PARTICIPANTS_PER_ROOM", "0"),
      ("MAX_PUBLISH_OPS_PER_TRACK", "1000001"),
      ("NODE_CACHE_MIB", "1048577"),
      ("MAX_CATALOG_BYTES", "4095"),
      ("ADMIN_RATE_LIMIT_RPM", "100001"),
      ("SERVER_MODE", "mesh"),
      ("LOG_FORMAT", "xml"),
      ("WT_MAX_SESSIONS", "17"),
    ] {
    let key = "LUNACAST_" + setting
    guard parse_server_config([], k => if k == key { Some(value) } else { None })
      is Err(msg) else {
      fail("accepted invalid \{key}")
    }
    assert_true(msg.contains(key), msg~)
  }
}

///|
test "binary and mounted settings keep separate values and explicit filenames replace the defaults" {
  let bytes = Bytes::make(32, b'\x38')
  let hx = encode_hex_bytes(bytes[:])
  let env : Map[String, String] = {
    "LUNACAST_LOCAL_L2_SECRET": hx,
    "LUNACAST_CLUSTER_SECRET": hx,
    "LUNACAST_CERT_SEED": hx,
    "LUNACAST_AUTH_JWT_SECRET": "01234567890123456789012345678901",
    "LUNACAST_AUTH_JWT_SECRET_HEX": hx,
    "LUNACAST_AUTH_JWT_ED25519_PUB": hx,
    "LUNACAST_WEBHOOK_SECRET": "test-only-secret",
    "LUNACAST_WEBHOOK_SECRET_HEX": hx,
    "LUNACAST_ADMIN_TOKEN": "test-only-token-1",
    "LUNACAST_ETCD_TOKEN": "test-etcd",
    "LUNACAST_REDIS_PASSWORD": "test-redis",
    "LUNACAST_CLUSTER_SECRET_FILE": "cluster",
    "LUNACAST_ETCD_TOKEN_FILE": "etcd",
    "LUNACAST_CERT_SEED_FILE": "seed",
    "LUNACAST_ADMIN_TOKEN_FILE": "admin",
    "LUNACAST_METRICS_TOKEN_FILE": "metrics",
    "LUNACAST_REDIS_PASSWORD_FILE": "redis",
    "LUNACAST_WEBHOOK_SECRET_FILE": "webhook",
    "LUNACAST_AUTH_JWT_SECRET_FILE": "jwt",
    "LUNACAST_TLS_CERT_FILE": "cert",
    "LUNACAST_TLS_KEY_FILE": "key",
  }
  let cfg = config_with_env(env)
  for
    actual in [
      cfg.local_l2_secret,
      cfg.cluster_secret,
      cfg.cert_seed,
      cfg.auth_jwt_secret,
      cfg.auth_jwt_ed25519_pub,
      cfg.webhook_secret,
    ] {
    assert_eq(actual, bytes)
  }
  assert_eq(cfg.admin_token, "test-only-token-1")
  assert_eq(cfg.etcd_token, "test-etcd")
  assert_eq(cfg.redis_password, "test-redis")
  assert_eq(
    [
      cfg.cluster_secret_file,
      cfg.etcd_token_file,
      cfg.cert_seed_file,
      cfg.admin_token_file,
      cfg.metrics_token_file,
      cfg.redis_password_file,
      cfg.webhook_secret_file,
      cfg.auth_jwt_secret_file,
      cfg.tls_cert_file,
      cfg.tls_key_file,
    ],
    [
      "cluster", "etcd", "seed", "admin", "metrics", "redis", "webhook", "jwt", "cert",
      "key",
    ],
  )
  let cli = config_with_env(env, args=[
    "--etcd-token-file=x1", "--cert-seed-file=x2", "--admin-token-file=x3", "--metrics-token-file=x4",
    "--redis-password-file=x5", "--webhook-secret-file=x6", "--auth-jwt-secret-file=x7",
    "--auth-jwt-ed25519-pub-file=x8", "--tls-cert-file=x9", "--tls-key-file=x10",
    "--trusted-cert-files=a,b", "--cluster-secret-file=x11",
  ])
  assert_eq(
    [
      cli.etcd_token_file,
      cli.cert_seed_file,
      cli.admin_token_file,
      cli.metrics_token_file,
      cli.redis_password_file,
      cli.webhook_secret_file,
      cli.auth_jwt_secret_file,
      cli.auth_jwt_ed25519_pub_file,
      cli.tls_cert_file,
      cli.tls_key_file,
      cli.cluster_secret_file,
    ],
    ["x1", "x2", "x3", "x4", "x5", "x6", "x7", "x8", "x9", "x10", "x11"],
  )
  assert_eq(cli.trusted_cert_files, ["a", "b"])
}

///|
test "CLI validates directory topology, loopback control sockets, limits and mounted file paths" {
  for
    (name, kind) in [
      ("redis", RedisDir),
      ("gossip", GossipDir),
      ("standalone", StandaloneDir),
    ] {
    let cfg = config_with_env({}, args=["--cluster=" + name])
    assert_eq(cfg.cluster_kind, kind)
  }
  let cfg = config_with_env({}, args=[
    "--ebpf-fallback", "--secrets-from-stdin", "--allow-insecure-transport", "--auto-room-catalog",
    "--gossip-room-catalog=1", "--enable-debug-http=true", "--redis-username=service",
    "--ws-listen=127.0.0.1:0", "--loop-listen=127.0.0.1:1", "--supervisor-ctrl=127.0.0.1:2",
    "--sibling-loops=0@127.0.0.1:3,255@127.0.0.1:4",
  ])
  assert_true(cfg.ebpf_fallback_pure && cfg.secrets_from_stdin)
  assert_true(cfg.allow_insecure_transport && cfg.auto_room_catalog)
  assert_true(cfg.gossip_room_catalog && cfg.enable_debug_http)
  assert_eq(cfg.redis_username, "service")
  assert_eq(cfg.ws_listen_tcp, "127.0.0.1:0")
  assert_eq(cfg.loop_listen_tcp, "127.0.0.1:1")
  assert_eq(cfg.supervisor_ctrl_tcp, "127.0.0.1:2")
  assert_eq(cfg.sibling_loops, [
    (b'\x00', "127.0.0.1:3"),
    (b'\xff', "127.0.0.1:4"),
  ])
  let reset = config_with_env({}, args=[
    "--secrets-from-stdin=0", "--ebpf-fallback=false", "--gossip-room-catalog=false",
  ])
  assert_false(
    reset.secrets_from_stdin ||
    reset.ebpf_fallback_pure ||
    reset.gossip_room_catalog,
  )
  for
    bad in [
      "argument", "--node-id=xx", "--worker-slot=-1", "--workers=two", "--sibling-loops=0@0.0.0.0:1",
      "--sibling-loops=256@127.0.0.1:2", "--sibling-loops=worker", "--loop-listen=0.0.0.0:1",
      "--max-rooms-per-node=0", "--max-participants-per-room=0", "--max-publish-ops-per-track=-1",
      "--max-catalog-bytes=4095", "--admin-rate-limit-rpm=100001", "--server-mode=invalid",
      "--log-format=csv", "--quic-cc=bad", "--quic-engine=bad", "--tls-key-file=key",
      "--cascade-link-cost=0",
    ] {
    assert_true(
      parse_server_config(["lunacast", bad], _ => None) is Err(_),
      msg=bad,
    )
  }
  for
    key in [
      "metrics-token", "admin-token", "cluster-secret", "etcd-token", "redis-password",
      "cert-seed", "auth-jwt-secret", "auth-jwt-ed25519-pub", "webhook-secret", "revocation",
    ] {
    let flag = "--\{key}-file="
    assert_true(parse_server_config([flag], _ => None) is Err(_), msg=flag)
  }
}
