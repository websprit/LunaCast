///|
/// White-box unit tests for `server/config.mbt` internal parsers, bounds validation, and KDF isolation.

///|
test "parse_u32_simple validates digits and Int32 upper bound" {
  assert_eq(parse_u32_simple("0"[:]), Some(0))
  assert_eq(parse_u32_simple("42"[:]), Some(42))
  assert_eq(parse_u32_simple("2147483647"[:]), Some(2_147_483_647))
  assert_eq(parse_u32_simple("2147483648"[:]), None)
  assert_eq(parse_u32_simple("99999999999"[:]), None)
  assert_eq(parse_u32_simple(""[:]), None)
  assert_eq(parse_u32_simple("-1"[:]), None)
  assert_eq(parse_u32_simple("12a3"[:]), None)
}

///|
test "split_csv ignores empty segments and preserves order" {
  assert_eq(split_csv(""[:]), [])
  assert_eq(split_csv(",,,"[:]), [])
  assert_eq(split_csv("a,b,c"[:]), ["a", "b", "c"])
  assert_eq(split_csv(",alpha,,beta,"[:]), ["alpha", "beta"])
}

///|
test "parse_sibling_loops parses valid slots and rejects malformed entries" {
  match parse_sibling_loops("0@127.0.0.1:9000,255@[::1]:9001"[:]) {
    Ok(items) => {
      assert_eq(items.length(), 2)
      assert_eq(items[0], (b'\x00', "127.0.0.1:9000"))
      assert_eq(items[1], (b'\xFF', "[::1]:9001"))
    }
    Err(msg) => fail("unexpected error: \{msg}")
  }
  assert_true(parse_sibling_loops("bad-no-at"[:]) is Err(_))
  assert_true(parse_sibling_loops("@127.0.0.1:9000"[:]) is Err(_))
  assert_true(parse_sibling_loops("0@"[:]) is Err(_))
  assert_true(parse_sibling_loops("256@127.0.0.1:9000"[:]) is Err(_))
  assert_true(parse_sibling_loops("x@127.0.0.1:9000"[:]) is Err(_))
}

///|
test "hex codec roundtrips mixed case and rejects invalid inputs" {
  let raw = b"\x00\x0a\x5b\xde\xff"
  let enc = encode_hex_bytes(raw[:])
  assert_eq(enc, "000a5bdeff")
  assert_eq(decode_hex_bytes("000A5bDeFF"[:]), Some(raw))
  assert_eq(decode_hex_bytes(""[:]), None)
  assert_eq(decode_hex_bytes("abc"[:]), None)
  assert_eq(decode_hex_bytes("zz"[:]), None)
  assert_eq(decode_hex_bytes("0g"[:]), None)
}

///|
test "parse_cli_args enforces bounds and couples allowed-origins to require-origin" {
  // Supplying `--allowed-origins` without `--require-origin` automatically enables origin enforcement.
  match
    parse_cli_args(["--allowed-origins=https://a.example,https://b.example"][:]) {
    Ok(cfg) => {
      assert_eq(cfg.allowed_origins, ["https://a.example", "https://b.example"])
      assert_true(cfg.require_origin)
    }
    Err(msg) => fail("unexpected error: \{msg}")
  }
  // Explicit `--require-origin=false` overrides the automatic default.
  match
    parse_cli_args(
      ["--allowed-origins=https://a.example", "--require-origin=false"][:],
    ) {
    Ok(cfg) => assert_false(cfg.require_origin)
    Err(msg) => fail("unexpected error: \{msg}")
  }
  // Reject invalid bounds, secrets, and unknown flags.
  assert_true(parse_cli_args(["--node-id=0"][:]) is Err(_))
  assert_true(parse_cli_args(["--node-id=65536"][:]) is Err(_))
  assert_true(parse_cli_args(["--workers=0"][:]) is Err(_))
  assert_true(parse_cli_args(["--workers=257"][:]) is Err(_))
  assert_true(parse_cli_args(["--worker-slot=256"][:]) is Err(_))
  assert_true(parse_cli_args(["--drain-grace-ms=300001"][:]) is Err(_))
  // Sensitive secrets MUST NEVER be accepted on the command line (Major 3)!
  assert_true(
    parse_cli_args(["--cluster-secret=00112233445566778899aabbccddeeff"][:])
    is Err(_),
  )
  assert_true(
    parse_cli_args(
      [
        "--cert-seed=00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff",
      ][:],
    )
    is Err(_),
  )
  assert_true(parse_cli_args(["--admin-token=topsecret"][:]) is Err(_))
  assert_true(parse_cli_args(["--redis-password=topsecret"][:]) is Err(_))
  assert_true(parse_cli_args(["--role=bogus"][:]) is Err(_))
  assert_true(parse_cli_args(["--dispatch=bogus"][:]) is Err(_))
  assert_true(parse_cli_args(["--cluster=bogus"][:]) is Err(_))
  assert_true(parse_cli_args(["--unknown-flag=1"][:]) is Err(_))
  assert_true(parse_cli_args(["--missing-equals"][:]) is Err(_))
}

///|
test "QUIC congestion defaults to NewReno and reaches each worker via CLI" {
  let base = LunaCastConfig::default()
  assert_eq(base.quic_cc(), NewReno)
  let custom = base.with_overrides(quic_cc=Bbr)
  assert_eq(custom.with_overrides(workers=2).quic_cc(), Bbr)
  for name in ["newreno", "bbr"] {
    let option = "--quic-cc=\{name}"
    let cfg = match parse_cli_args([option, "--high-throughput"][:]) {
      Ok(cfg) => cfg
      Err(msg) => fail(msg)
    }
    assert_eq(cfg.quic_cc().name(), name)
    assert_true(cfg.high_throughput())
    for slot in [0, 1] {
      let args = ["--role=worker"]
      append_worker_tail_args(cfg, slot, "127.0.0.1:4433", args)
      assert_true(args.contains(option))
      match parse_cli_args(args[:]) {
        Ok(worker) => assert_eq(worker.quic_cc(), cfg.quic_cc())
        Err(msg) => fail(msg)
      }
    }
  }
  for bad in ["", "cubic", "bbr2"] {
    match parse_cli_args(["--quic-cc=\{bad}"][:]) {
      Err(msg) => assert_eq(msg, "--quic-cc must be 'newreno' or 'bbr'")
      Ok(_) => fail("unexpected QUIC congestion choice: \{bad}")
    }
  }
}

///|
test "domain-separated KDF derives distinct CID, proxy, public-cert, and mesh-cert keys" {
  let secret = Bytes::make(32, b'\x42')
  let cid_sec = cid_secret_from_cluster_secret(secret[:])
  let proxy_key = proxy_auth_key_from_cluster_secret(secret[:])
  assert_eq(proxy_key.length(), 32)
  // First 8 bytes of proxy key MUST differ from the 64-bit CID secret key.
  let mut proxy_hi = 0UL
  for i = 0; i < 8; i = i + 1 {
    proxy_hi = (proxy_hi << 8) | proxy_key.unsafe_get(i).to_uint64()
  }
  assert_true(proxy_hi != cid_sec.key)

  let base = LunaCastConfig::default()
  let cfg = base.with_overrides(cert_seed=secret)
  let pub_cert = derive_public_cert(cfg)
  let mesh_cert = derive_mesh_cert(cfg)
  assert_true(pub_cert.cert_der() != mesh_cert.cert_der())
  assert_true(pub_cert.sha256_hex() != mesh_cert.sha256_hex())

  // `LunaCastConfig::with_overrides` rejects invalid domain invariants.
  let bad_nid = try {
    ignore(base.with_overrides(node_id=0))
    false
  } catch {
    _ => true
  }
  assert_true(bad_nid)
  let bad_workers = try {
    ignore(base.with_overrides(workers=0))
    false
  } catch {
    _ => true
  }
  assert_true(bad_workers)
  let bad_sec = try {
    ignore(base.with_overrides(cluster_secret=b"short"))
    false
  } catch {
    _ => true
  }
  assert_true(bad_sec)
  let bad_seed = try {
    ignore(base.with_overrides(cert_seed=b"not32bytes"))
    false
  } catch {
    _ => true
  }
  assert_true(bad_seed)
}

///|
test "only high-throughput MoonQUIC BBR relays expand the stream write watermark" {
  let relay = LunaCastConfig::default().with_overrides(server_mode=Relay)
  let bulk = relay.with_overrides(high_throughput=true)
  assert_eq(bulk.public_stream_watermark(), None)
  let bbr = bulk.with_overrides(quic_cc=Bbr)
  assert_eq(bbr.public_stream_watermark(), Some(32_768))
  assert_eq(bbr.with_overrides(server_mode=Sfu).public_stream_watermark(), None)
  assert_eq(relay.with_overrides(quic_cc=Bbr).public_stream_watermark(), None)
  assert_eq(
    bbr.with_overrides(quic_engine=MsQuic).public_stream_watermark(),
    None,
  )
  assert_eq(
    bbr.with_overrides(quic_engine=Quiche).public_stream_watermark(),
    None,
  )
}

///|
test "public QUIC engine selection preserves engine defaults and explicit BBR" {
  let base = LunaCastConfig::default()
  assert_eq(base.quic_engine(), MoonQuic)
  assert_eq(base.quic_cc_name(), "newreno")
  for name in ["moonquic", "msquic", "quiche", "picoquic"] {
    let option = "--quic-engine=\{name}"
    let cfg = match parse_cli_args([option][:]) {
      Ok(cfg) => cfg
      Err(msg) => fail(msg)
    }
    assert_eq(cfg.quic_engine().name(), name)
    assert_eq(cfg.public_stream_watermark(), None)
    assert_eq(
      cfg.with_overrides(quic_cc=Bbr).public_stream_watermark(),
      if name == "picoquic" {
        Some(32_768)
      } else {
        None
      },
    )
    assert_eq(
      cfg.quic_cc_name(),
      if name == "msquic" || name == "quiche" {
        "cubic"
      } else {
        "newreno"
      },
    )
    assert_eq(cfg.with_overrides(quic_cc=Bbr).quic_engine(), cfg.quic_engine())
    let worker = ["--role=worker"]
    append_worker_tail_args(cfg, 0, "127.0.0.1:4433", worker)
    assert_true(worker.contains(option))
    assert_false(worker.contains("--quic-cc=newreno"))
    match parse_cli_args([option, "--quic-cc=bbr"][:]) {
      Ok(c) => assert_eq(c.quic_cc_name(), "bbr")
      Err(msg) => fail(msg)
    }
  }
  assert_eq(base.with_overrides(quic_engine=Quiche).quic_cc_name(), "cubic")
}

///|
test "no silent QUIC fallback for incompatible listener or congestion options" {
  for
    arg in [
      "--quic-cc=newreno", "--role=router", "--workers=2", "--dispatch=ebpf", "--proxy-return=127.0.0.1:4433",
      "--ebpf-sock=worker",
    ] {
    assert_true(parse_cli_args([arg, "--quic-engine=msquic"][:]) is Err(_))
  }
  for bad in ["", "quic", "msquic.so", "../msquic"] {
    assert_true(parse_cli_args(["--quic-engine=\{bad}"][:]) is Err(_))
  }
}
