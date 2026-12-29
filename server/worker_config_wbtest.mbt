///|
test "worker configuration copies listener and trust lists and validates numeric limits" {
  let base = lifecycle_config()
  let reject = fn(f : () -> LunaCastConfig raise) -> Unit raise {
    ignore(f()) catch {
      Failure::Failure(_) => return
      e => raise e
    }
    fail("invalid worker settings accepted")
  }
  reject(() => base.with_overrides(drain_grace_ms=300001))
  reject(() => base.with_overrides(cascade_link_cost=0U))
  reject(() => base.with_overrides(cascade_reannounce_holddown_ms=99))
  reject(() => base.with_overrides(max_client_connections=65536))
  reject(() => base.with_overrides(max_ingress_bps=-1))
  reject(() => base.with_overrides(max_rooms_per_node=0))
  reject(() => base.with_overrides(max_participants_per_room=65536))
  reject(() => base.with_overrides(max_publish_ops_per_track=-1))
  reject(() => base.with_overrides(node_cache_mib=1048577))
  reject(() => base.with_overrides(max_catalog_bytes=4095))
  reject(() => base.with_overrides(admin_rate_limit_rpm=100001))
  reject(() => base.with_overrides(wt_max_sessions=17UL))
  let hosts = ["https://studio.test"]
  let files = ["trust.der"]
  let cfg = base.with_overrides(
    worker_slot=b'\x01',
    workers=2,
    allowed_origins=hosts,
    trusted_cert_files=files,
    require_origin=true,
    allow_unauthenticated=false,
    enable_debug_http=true,
    agent_dispatch_webhook="https://events.test/hook",
    drain_grace_ms=300000,
    cascade_link_cost=1U,
    cascade_reannounce_holddown_ms=100,
    max_client_connections=65535,
    max_ingress_bps=0,
    max_rooms_per_node=1,
    max_participants_per_room=65535,
    max_publish_ops_per_track=0,
    node_cache_mib=1048576,
    max_catalog_bytes=4096,
    admin_rate_limit_rpm=100000,
    wt_max_sessions=16UL,
  )
  hosts.clear()
  files.clear()
  cfg.allowed_origins().clear()
  assert_eq(cfg.trusted_cert_files, ["trust.der"])
  assert_eq(cfg.allowed_origins(), ["https://studio.test"])
  assert_eq(cfg.worker_slot(), b'\x01')
  assert_eq(cfg.listen_udp(), "127.0.0.1:0")
  assert_eq(cfg.agent_dispatch_webhook(), "https://events.test/hook")
  assert_true(cfg.require_origin())
  assert_true(cfg.enable_debug_http())
  assert_false(cfg.allow_unauthenticated())
  assert_eq(cfg.wt_max_sessions(), 16UL)
  assert_eq(decode_hex_bytes("🎥"), None)
}

///|
async test "worker and supervisor reject incomplete credentials before binding any listeners" {
  let base = lifecycle_config()
  let malformed = [
    { ..base, admin_token: "", },
    { ..base, auth_issuer: "", },
    { ..base, auth_jwt_secret: b"short", },
    { ..base, auth_jwt_ed25519_pub: b"short", },
    { ..base, cluster_kind: EtcdDir, cluster_endpoints: ["https://[bad]"], },
    {
      ..base,
      agent_dispatch_webhook: "invalid",
      webhook_secret: Bytes::make(32, b'x'),
    },
    { ..base, auth_jwt_secret: b"", auth_required_root: "room/r", },
  ]
  for cfg in malformed {
    guard cfg.validate_runtime_security() is Err(why) else {
      fail("expected invalid settings")
    }
    let result = Ok(WorkerRuntime::new(cfg)) catch { e => Err(e) }
    assert_true(result is Err(e) && e.to_string().contains(why), msg=why)
    let launched = Ok(run_multiprocess_cluster("unused", cfg)) catch {
      e => Err(e)
    }
    assert_true(launched is Err(e) && e.to_string().contains(why), msg=why)
  }
}

///|
test "a child with derived inputs reproduces the public and mesh certificates of its supervisor" {
  for
    uri in [
      "no-scheme", "https:///empty", "moqt://bad:0", "https://[::]", "moqt://127.0.0.1:443",
    ] {
    assert_eq(extract_public_cert_san_host(uri), "localhost")
  }
  assert_eq(
    extract_public_cert_san_host("moqt://[2001:db8::9]:443/x"),
    "2001:db8::9",
  )
  let base = lifecycle_config().with_overrides(
    public_uri="https://relay.test:443/live",
  )
  let parent = WorkerRuntime::new(base)
  assert_eq(parent.room_manager().total_participants(), 0)
  let for_domain = fn(domain : Bytes) {
    @cluster.derive_subkey(base.cert_seed[:], domain[:])
  }
  let child = {
    ..base,
    public_cert_subseed: for_domain(b"lunacast-public-cert-v1"),
    mesh_cert_subseed: for_domain(b"lunacast-mesh-cert-v1:1"),
    mesh_leaf_cert_der: parent.mesh_cert().cert_der(),
    mesh_ca_cert_der: parent.mesh_ca_cert_der,
    local_l2_secret: Bytes::make(32, b'\x33'),
    cid_subkey: @cluster.derive_subkey(
      base.cluster_secret[:],
      b"lunacast-cid-v1"[:],
    ),
  }
  assert_eq(effective_cid_secret(child).key, effective_cid_secret(base).key)
  assert_eq(effective_l2_secret(child), child.local_l2_secret)
  assert_eq(
    effective_proxy_auth_key(child),
    proxy_auth_key_from_cluster_secret(child.local_l2_secret[:]),
  )
  let reloaded = WorkerRuntime::new(child)
  assert_eq(reloaded.cert().cert_der(), parent.cert().cert_der())
  assert_eq(reloaded.mesh_cert().cert_der(), parent.mesh_cert().cert_der())
  assert_eq(reloaded.mesh_ca_cert_der, parent.mesh_ca_cert_der)
  let rebuilt = derive_mesh_cert({ ..child, mesh_leaf_cert_der: b"", })
  assert_eq(rebuilt.cert_der(), parent.mesh_cert().cert_der())
}
