///|
test "public meeting configuration needs durable revocations and specific HTTPS origins" {
  let base = LunaCastConfig::default().with_overrides(
    auth_jwt_ed25519_pub=Bytes::make(32, b'a'),
    auto_room_catalog=true,
    listen_udp="0.0.0.0:4433",
    allowed_origins=["https://meet.example.com"],
    require_origin=true,
  )
  assert_true(base.validate_runtime_security() is Err(_))
  let good = base.with_overrides(revocation_file="/state/kicks")
  assert_true(good.validate_runtime_security() is Ok(_))
  for kind in [EtcdDir, RedisDir] {
    assert_true(
      base.with_overrides(cluster_kind=kind).validate_runtime_security()
      is Err(_),
    )
  }
  for
    origins in [
      [],
      ["*"],
      ["https://*.test"],
      ["http://meet.example.com"],
      ["https://meet.example.com/path"],
    ] {
    let c = good.with_overrides(allowed_origins=origins)
    assert_true(c.validate_runtime_security() is Err(_))
  }
  assert_true(
    good.with_overrides(require_origin=false).validate_runtime_security()
    is Err(_),
  )
  assert_true(
    good
    .with_overrides(allow_unauthenticated=true, auth_jwt_ed25519_pub=b"")
    .validate_runtime_security()
    is Err(_),
  )
}

///|
test "plaintext directory policy uses the actual Redis parser and rejects lookalike loopback hosts" {
  let base = LunaCastConfig::default().with_overrides(
    allow_unauthenticated=true,
    cluster_kind=RedisDir,
  )
  for
    ep in [
      "10.0.0.2:6379", "cache:6379", "127.bad.example:6379", "redis://localhost.example:6379",
      "redis://user:pass@127.0.0.1:6379", "http://127.0.0.1:6379", "rediss://foo:bar@cache:6379",
      "[2001:db8::1]:6379", "rediss://node:0", "rediss://:123",
    ] {
    assert_true(
      base.with_overrides(cluster_endpoints=[ep]).validate_runtime_security()
      is Err(_),
    )
  }
  for
    ep in [
      "rediss://cache:6379", "rediss://[2001:db8::1]:6379", "127.0.0.1:6379", "redis://[::1]:6379",
    ] {
    assert_true(
      base.with_overrides(cluster_endpoints=[ep]).validate_runtime_security()
      is Ok(_),
    )
  }
  assert_true(
    base
    .with_overrides(cluster_kind=EtcdDir, cluster_endpoints=["10.0.0.2:2379"])
    .validate_runtime_security()
    is Err(_),
  )
  assert_false(is_loopback_bind_addr("127.0.0.1.example:1234"))
  assert_true(is_loopback_bind_addr("127.0.0.1:0"))
  assert_true(is_loopback_bind_addr("[::1]:0"))
}

///|
async test "webhooks require TLS and independent credentials outside local development" {
  let cfg = LunaCastConfig::default().with_overrides(
    allow_unauthenticated=true,
    agent_dispatch_webhook="https://hooks.example.org/meeting",
  )
  assert_true(
    cfg.with_overrides(allow_private_webhooks=true).validate_runtime_security()
    is Err(_),
  )
  assert_true(cfg.validate_runtime_security() is Err(_))
  let signed = cfg.with_overrides(
    webhook_secret=b"dedicated-webhook-secret-32bytes",
  )
  assert_true(signed.validate_runtime_security() is Ok(_))
  for allow in [false, true] {
    assert_true(
      validate_agent_dispatch_webhook_syntax(
        "http://hooks.example.org/meeting", allow,
      )
      is Err(_),
    )
    assert_true(
      resolve_verified_webhook_target("http://192.0.2.10/hook", allow) is Err(_),
    )
  }
  assert_true(
    resolve_verified_webhook_target("http://127.0.0.1:8081/events", true)
    is Ok(_),
  )
}
