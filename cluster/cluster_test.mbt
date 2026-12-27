///|
/// Unit & live-loopback integration tests for `cluster`:
/// - HRW Rendezvous Hashing, HopLimit loop prevention, Base64 & binary codecs
/// - `StandaloneDirectory` lease expiration & GOAWAY URI migration selection
/// - `EtcdDirectory` against an embedded live HTTP etcd v3 gRPC-Gateway server
/// - `RedisDirectory` against an embedded live TCP RESP2 server (verifying `AUTH` + `SCAN` + `MGET`)
/// - `StaticGossipDirectory` 3-node authenticated UDP mesh + forged HMAC rejection

///|
fn mk_ns(parts : Array[Bytes]) -> @wire.TrackNamespace {
  { parts, }
}

///|
fn[D : @cluster.ClusterDirectory] as_dir(d : D) -> &@cluster.ClusterDirectory {
  d
}

///|
test "cluster codecs, base64, rendezvous hashing, and HopLimit loop guard" {
  for sample in [b"", b"a", b"ab", b"abc", b"\x00\xFF\x7F\x80luna"] {
    let enc = @cluster.base64_encode(sample[:])
    let dec = try! @cluster.base64_decode(enc[:])
    assert_eq(dec, sample)
  }

  let nd : @cluster.NodeRecord = {
    node_id: 7,
    public_uri: "https://edge7.lunacast.io:4433/moq",
    mesh_addr: "10.0.4.7:15433",
    worker_count: b'\x08',
    status: Healthy,
    revision: 42UL,
    lease_until_ms: 99_000UL,
    node_epoch: 0UL,
  }
  let nd_wire = try! @cluster.encode_node_record(nd)
  assert_eq(try! @cluster.decode_node_record(nd_wire[:]), nd)

  let rt : @cluster.RouteOrigin = {
    namespace_prefix: mk_ns([b"lunacast", b"v1", b"room-9"]),
    origin_node: 7,
    hop_count: b'\x02',
    revision: 11UL,
    lease_until_ms: 88_000UL,
    hop_path: [],
    route_cost: 100U,
    origin_epoch: 0UL,
  }
  let rt_wire = try! @cluster.encode_route_origin(rt)
  assert_eq(try! @cluster.decode_route_origin(rt_wire[:]), rt)

  assert_false(@cluster.can_accept_cascade_route(7, 7, b'\x00'))
  assert_true(@cluster.can_accept_cascade_route(2, 7, b'\x03'))
  assert_false(@cluster.can_accept_cascade_route(2, 7, b'\x04'))

  let seen = FixedArray::make(4, false)
  for i = 0; i < 64; i = i + 1 {
    let tr : @wire.FullTrackName = {
      track_ns: mk_ns([b"room", b"r\{i}"]),
      name: b"video",
    }
    let w1 = @cluster.select_rendezvous_worker(tr, b'\x04')
    let w2 = @cluster.select_rendezvous_worker(tr, b'\x04')
    assert_eq(w1, w2)
    assert_true(w1.to_int() >= 0 && w1.to_int() < 4)
    seen[w1.to_int()] = true
  }
  for w = 0; w < 4; w = w + 1 {
    assert_true(seen[w])
  }
}

///|
async test "StandaloneDirectory lifecycle, lease expiry, and GOAWAY migration URI" {
  let dir = as_dir(@cluster.StandaloneDirectory::new(local_node=1))
  dir.register_or_renew_node(
    {
      node_id: 1,
      public_uri: "https://n1.local:4433/moq",
      mesh_addr: "127.0.0.1:15001",
      worker_count: b'\x04',
      status: Healthy,
      revision: 0UL,
      lease_until_ms: 0UL,
      node_epoch: 0UL,
    },
    ttl_ms=5000UL,
    now_ms=1000UL,
  )
  dir.register_or_renew_node(
    {
      node_id: 2,
      public_uri: "https://n2.local:4433/moq",
      mesh_addr: "127.0.0.1:15002",
      worker_count: b'\x04',
      status: Healthy,
      revision: 0UL,
      lease_until_ms: 0UL,
      node_epoch: 0UL,
    },
    ttl_ms=5000UL,
    now_ms=1000UL,
  )
  assert_true(
    dir.publish_route(
      {
        namespace_prefix: mk_ns([b"conf", b"alpha"]),
        origin_node: 1,
        hop_count: b'\x00',
        revision: 0UL,
        lease_until_ms: 0UL,
        hop_path: [],
        route_cost: 100U,
        origin_epoch: 0UL,
      },
      ttl_ms=5000UL,
      now_ms=1000UL,
    ),
  )

  let drained = dir.mark_node_draining(1, now_ms=2000UL)
  assert_true(drained is Some({ status: Draining, .. }))
  assert_eq(
    dir.pick_goaway_uri(draining_node=1, session_seed=99UL, now_ms=2000UL),
    Some("https://n2.local:4433/moq"),
  )

  let origins = dir.lookup_route_origins(
    mk_ns([b"conf", b"alpha", b"sub"]),
    exclude_node=2,
    now_ms=2000UL,
  )
  assert_eq(origins.length(), 1)
  assert_eq(origins[0].origin_node, 1)

  let deltas = dir.sync(now_ms=7000UL)
  assert_true(deltas.length() >= 2)
  assert_eq(dir.healthy_nodes(now_ms=7000UL).length(), 0)
}

///|
async test "EtcdDirectory syncs nodes, routes, and drain state over live HTTP etcd v3 gateway" {
  let kv_map : Map[String, Bytes] = Map([])
  let srv = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  defer srv.close()
  let port = srv.addr.port()

  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      srv.run_forever((req, body_reader, conn) => {
        let req_json = body_reader.read_all().json()
        let mut resp_json : Json = Json::null()
        if req.path == "/v3/lease/grant" {
          resp_json = { "ID": "778899", "TTL": "10" }
        } else if req.path == "/v3/lease/keepalive" {
          resp_json = { "result": { "ID": "778899", "TTL": "10" } }
        } else if req.path == "/v3/kv/put" {
          if req_json is Object(o) &&
            o.get("key") is Some(String(kb64)) &&
            o.get("value") is Some(String(vb64)) {
            let kbytes = @cluster.base64_decode(kb64[:])
            let vbytes = @cluster.base64_decode(vb64[:])
            let sb = StringBuilder(capacity=kbytes.length())
            for i = 0; i < kbytes.length(); i = i + 1 {
              sb.write_char(kbytes[i].to_int().unsafe_to_char())
            }
            kv_map[sb.to_string()] = vbytes
          }
          resp_json = { "header": { "revision": "2" } }
        } else if req.path == "/v3/kv/deleterange" {
          if req_json is Object(o) && o.get("key") is Some(String(kb64)) {
            let kbytes = @cluster.base64_decode(kb64[:])
            let sb = StringBuilder(capacity=kbytes.length())
            for i = 0; i < kbytes.length(); i = i + 1 {
              sb.write_char(kbytes[i].to_int().unsafe_to_char())
            }
            kv_map.remove(sb.to_string())
          }
          resp_json = { "deleted": "1" }
        } else if req.path == "/v3/kv/range" {
          let kvs : Array[Json] = []
          for k, v in kv_map {
            let kb = Buffer(capacity=k.length())
            kb.write_string_utf8(k[:])
            let item : Json = {
              "key": Json::string(@cluster.base64_encode(kb.to_bytes()[:])),
              "value": Json::string(@cluster.base64_encode(v[:])),
            }
            kvs.push(item)
          }
          resp_json = { "kvs": Json::array(kvs) }
        }
        let resp_hdrs : Map[@http.CaseInsensitiveString, String] = Map([
          (@http.CaseInsensitiveString("content-type"), "application/json"),
        ])
        conn.send_response(200, "OK", extra_headers=resp_hdrs)
        conn.write(resp_json)
        conn.end_response()
      })
    })

    let ep = "http://127.0.0.1:\{port}"
    let n1 = as_dir(@cluster.EtcdDirectory::new(local_node=1, endpoints=[ep]))
    let n2 = as_dir(@cluster.EtcdDirectory::new(local_node=2, endpoints=[ep]))

    n1.register_or_renew_node(
      {
        node_id: 1,
        public_uri: "https://n1:4433/moq",
        mesh_addr: "127.0.0.1:16001",
        worker_count: b'\x02',
        status: Healthy,
        revision: 0UL,
        lease_until_ms: 0UL,
        node_epoch: 0UL,
      },
      ttl_ms=10_000UL,
      now_ms=100UL,
    )
    n2.register_or_renew_node(
      {
        node_id: 2,
        public_uri: "https://n2:4433/moq",
        mesh_addr: "127.0.0.1:16002",
        worker_count: b'\x02',
        status: Healthy,
        revision: 0UL,
        lease_until_ms: 0UL,
        node_epoch: 0UL,
      },
      ttl_ms=10_000UL,
      now_ms=100UL,
    )
    assert_true(
      n1.publish_route(
        {
          namespace_prefix: mk_ns([b"live", b"ch1"]),
          origin_node: 1,
          hop_count: b'\x00',
          revision: 0UL,
          lease_until_ms: 0UL,
          hop_path: [],
          route_cost: 100U,
          origin_epoch: 0UL,
        },
        ttl_ms=10_000UL,
        now_ms=100UL,
      ),
    )

    ignore(n2.sync(now_ms=200UL))
    assert_eq(n2.healthy_nodes(now_ms=200UL).length(), 2)
    let rts = n2.lookup_route_origins(
      mk_ns([b"live", b"ch1"]),
      exclude_node=2,
      now_ms=200UL,
    )
    assert_eq(rts.length(), 1)
    assert_eq(rts[0].origin_node, 1)

    ignore(n1.mark_node_draining(1, now_ms=300UL))
    n1.withdraw_route(mk_ns([b"live", b"ch1"]), 1)
    ignore(n2.sync(now_ms=350UL))
    assert_eq(n2.healthy_nodes(now_ms=350UL).length(), 1)
    assert_eq(
      n2
      .lookup_route_origins(
        mk_ns([b"live", b"ch1"]),
        exclude_node=2,
        now_ms=350UL,
      )
      .length(),
      0,
    )
  })
}

///|
test "namespace snapshots coalesce live owners and preserve tuple boundaries" {
  let store = @cluster.ClusterStateStore::new(local_node=1)
  let add = fn(
    node : UInt16,
    ns : @wire.TrackNamespace,
    expiry : UInt64,
  ) raise {
    assert_true(
      store.upsert_route({
        namespace_prefix: ns,
        origin_node: node,
        hop_path: [node],
        hop_count: b'\x00',
        revision: 1UL,
        lease_until_ms: expiry,
        route_cost: 1U,
        origin_epoch: 1UL,
      }),
    )
  }
  let prefix = mk_ns([b"conf"])
  let a = mk_ns([b"conf", b"a", b"bc"])
  let b = mk_ns([b"conf", b"ab", b"c"])
  add(1, mk_ns([b"conf", b"self"]), 0UL)
  add(2, a, 400UL)
  add(3, a, 800UL)
  add(2, b, 0UL)
  add(2, mk_ns([b"other"]), 0UL)
  add(4, mk_ns([b"conf", b"expired"]), 0UL)
  assert_true(
    store.upsert_node({
      node_id: 4,
      public_uri: "https://localhost",
      mesh_addr: "127.0.0.1:4433",
      worker_count: b'\x01',
      status: Healthy,
      revision: 1UL,
      lease_until_ms: 200UL,
      node_epoch: 1UL,
    }),
  )
  assert_eq(store.lookup_sub_namespaces(prefix, 1, 200UL), [a, b])
  assert_eq(store.lookup_sub_namespaces(prefix, 1, 400UL), [a, b])
  assert_eq(store.lookup_sub_namespaces(prefix, 1, 800UL), [b])
}

///|
async test "RedisDirectory syncs over live TCP RESP2 server using AUTH + SCAN + MGET" {
  let store_kv : Map[String, Bytes] = Map([])
  let mut saw_scan = false
  let mut saw_auth = false
  let tcp_srv = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer tcp_srv.close()
  let port = tcp_srv.addr.port()

  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      tcp_srv.run_forever((conn, _peer) => {
        while true {
          let hdr_opt = conn.read_until("\r\n") catch { _ => None }
          guard hdr_opt is Some(hdr) && hdr.has_prefix("*") else { break }
          let mut argc = 0
          for ch in hdr[1:] {
            argc = argc * 10 + (ch.to_int() - 48)
          }
          let args : Array[Bytes] = Array(capacity=argc)
          for i = 0; i < argc; i = i + 1 {
            let bline = (conn.read_until("\r\n") catch { _ => None }).unwrap_or(
              "$0",
            )
            let mut blen = 0
            for ch in bline[1:] {
              blen = blen * 10 + (ch.to_int() - 48)
            }
            let raw = conn.read_exactly(blen + 2)
            args.push(raw[0:blen].to_owned())
          }
          let cmd_sb = StringBuilder(capacity=args[0].length())
          for j = 0; j < args[0].length(); j = j + 1 {
            let c = args[0][j].to_int()
            cmd_sb.write_char(
              (if c >= 97 && c <= 122 { c - 32 } else { c }).unsafe_to_char(),
            )
          }
          let cmd = cmd_sb.to_string()
          let bytes_to_key = fn(b : Bytes) -> String {
            let sb = StringBuilder(capacity=b.length())
            for j = 0; j < b.length(); j = j + 1 {
              sb.write_char(b[j].to_int().unsafe_to_char())
            }
            sb.to_string()
          }
          if cmd == "AUTH" {
            saw_auth = true
            conn.write(b"+OK\r\n")
          } else if cmd == "SET" {
            store_kv[bytes_to_key(args[1])] = args[2]
            conn.write(b"+OK\r\n")
          } else if cmd == "DEL" {
            store_kv.remove(bytes_to_key(args[1]))
            conn.write(b":1\r\n")
          } else if cmd == "SCAN" {
            saw_scan = true
            let out = Buffer(capacity=256)
            out.write_bytesview(b"*2\r\n$1\r\n0\r\n*"[:])
            out.write_string_utf8(store_kv.length().to_string()[:])
            out.write_bytesview(b"\r\n"[:])
            for k, _ in store_kv {
              out.write_byte(b'$')
              out.write_string_utf8(k.length().to_string()[:])
              out.write_bytesview(b"\r\n"[:])
              out.write_string_utf8(k[:])
              out.write_bytesview(b"\r\n"[:])
            }
            conn.write(out.to_bytes())
          } else if cmd == "MGET" {
            let n = args.length() - 1
            let out = Buffer(capacity=256)
            out.write_byte(b'*')
            out.write_string_utf8(n.to_string()[:])
            out.write_bytesview(b"\r\n"[:])
            for k = 1; k < args.length(); k = k + 1 {
              match store_kv.get(bytes_to_key(args[k])) {
                Some(v) => {
                  out.write_byte(b'$')
                  out.write_string_utf8(v.length().to_string()[:])
                  out.write_bytesview(b"\r\n"[:])
                  out.write_bytesview(v[:])
                  out.write_bytesview(b"\r\n"[:])
                }
                None => out.write_bytesview(b"$-1\r\n"[:])
              }
            }
            conn.write(out.to_bytes())
          } else {
            conn.write(b"-ERR unknown\r\n")
          }
        }
      })
    })

    let ep = "127.0.0.1:\{port}"
    let r1_raw = @cluster.RedisDirectory::new(
      local_node=10,
      endpoint=ep,
      password="s3cr3t",
    )
    let r2_raw = @cluster.RedisDirectory::new(
      local_node=20,
      endpoint=ep,
      password="s3cr3t",
    )
    let r1 = as_dir(r1_raw)
    let r2 = as_dir(r2_raw)
    r1.register_or_renew_node(
      {
        node_id: 10,
        public_uri: "https://r10:4433/moq",
        mesh_addr: "127.0.0.1:17010",
        worker_count: b'\x04',
        status: Healthy,
        revision: 0UL,
        lease_until_ms: 0UL,
        node_epoch: 0UL,
      },
      ttl_ms=10_000UL,
      now_ms=100UL,
    )
    assert_true(
      r1.publish_route(
        {
          namespace_prefix: mk_ns([b"sfu", b"room-77"]),
          origin_node: 10,
          hop_count: b'\x00',
          revision: 0UL,
          lease_until_ms: 0UL,
          hop_path: [],
          route_cost: 100U,
          origin_epoch: 0UL,
        },
        ttl_ms=10_000UL,
        now_ms=100UL,
      ),
    )

    ignore(r2.sync(now_ms=200UL))
    assert_true(saw_auth)
    assert_true(saw_scan)
    assert_eq(r2.healthy_nodes(now_ms=200UL).length(), 1)
    assert_eq(
      r2
      .lookup_route_origins(
        mk_ns([b"sfu", b"room-77"]),
        exclude_node=20,
        now_ms=200UL,
      )
      .length(),
      1,
    )

    r1.remove_node(10)
    r1.withdraw_route(mk_ns([b"sfu", b"room-77"]), 10)
    ignore(r2.sync(now_ms=300UL))
    assert_eq(r2.healthy_nodes(now_ms=300UL).length(), 0)

    r1_raw.close()
    r2_raw.close()
  })
}

///|
async test "StaticGossipDirectory 3-node UDP mesh converges and rejects forged HMAC packets" {
  let secret = Bytes::make(32, b'\xA5')
  let g1_raw = @cluster.StaticGossipDirectory::bind(
    local_node=1,
    bind_addr="127.0.0.1:0",
    seed_peers=[],
    secret~,
  )
  let a1 = g1_raw.local_addr().to_string()
  let g2_raw = @cluster.StaticGossipDirectory::bind(
    local_node=2,
    bind_addr="127.0.0.1:0",
    seed_peers=[a1],
    secret~,
  )
  let a2 = g2_raw.local_addr().to_string()
  let g3_raw = @cluster.StaticGossipDirectory::bind(
    local_node=3,
    bind_addr="127.0.0.1:0",
    seed_peers=[a1, a2],
    secret~,
  )
  g1_raw.add_peer(g2_raw.local_addr())
  g1_raw.add_peer(g3_raw.local_addr())
  g2_raw.add_peer(g3_raw.local_addr())
  let g1 = as_dir(g1_raw)
  let g2 = as_dir(g2_raw)
  let g3 = as_dir(g3_raw)

  g1.register_or_renew_node(
    {
      node_id: 1,
      public_uri: "https://g1:4433/moq",
      mesh_addr: "127.0.0.1:18001",
      worker_count: b'\x02',
      status: Healthy,
      revision: 0UL,
      lease_until_ms: 0UL,
      node_epoch: 0UL,
    },
    ttl_ms=10_000UL,
    now_ms=100UL,
  )
  assert_true(
    g1.publish_route(
      {
        namespace_prefix: mk_ns([b"mesh", b"stream1"]),
        origin_node: 1,
        hop_count: b'\x00',
        revision: 0UL,
        lease_until_ms: 0UL,
        hop_path: [],
        route_cost: 100U,
        origin_epoch: 0UL,
      },
      ttl_ms=10_000UL,
      now_ms=100UL,
    ),
  )

  let attacker_raw = @cluster.StaticGossipDirectory::bind(
    local_node=99,
    bind_addr="127.0.0.1:0",
    seed_peers=[g3_raw.local_addr().to_string()],
    secret=Bytes::make(32, b'\x11'),
  )
  as_dir(attacker_raw).register_or_renew_node(
    {
      node_id: 99,
      public_uri: "https://evil:4433/moq",
      mesh_addr: "127.0.0.1:19999",
      worker_count: b'\x01',
      status: Healthy,
      revision: 0UL,
      lease_until_ms: 0UL,
      node_epoch: 0UL,
    },
    ttl_ms=10_000UL,
    now_ms=100UL,
  )

  ignore(g2.sync(now_ms=150UL))
  ignore(g3.sync(now_ms=150UL))
  assert_eq(g3_raw.auth_failures(), 1UL)
  assert_true(g3.get_node(99, now_ms=150UL) is None)
  assert_true(g3.get_node(1, now_ms=150UL) is Some(_))
  let rts = g3.lookup_route_origins(
    mk_ns([b"mesh", b"stream1"]),
    exclude_node=3,
    now_ms=150UL,
  )
  assert_eq(rts.length(), 1)
  assert_eq(rts[0].hop_count, b'\x01')

  attacker_raw.close()
  g1_raw.close()
  g2_raw.close()
  g3_raw.close()
}

///|
test "strict UTF-8 rejects overlongs and surrogates while accepting valid 4-byte UTF-8 and domain KDF" {
  // Valid 4-byte UTF-8 (U+1F319 CRESCENT MOON)
  let ok_moon = try! @cluster.decode_utf8_strict(b"\xF0\x9F\x8C\x99"[:])
  assert_eq(ok_moon, "🌙")
  // Overlong 2-byte '/' (C0 AF)
  assert_true(
    (Some(@cluster.decode_utf8_strict(b"\xC0\xAF"[:])) catch { _ => None })
    is None,
  )
  // Overlong 3-byte '/' (E0 80 AF)
  assert_true(
    (Some(@cluster.decode_utf8_strict(b"\xE0\x80\xAF"[:])) catch { _ => None })
    is None,
  )
  // UTF-16 high surrogate U+D800 (ED A0 80)
  assert_true(
    (Some(@cluster.decode_utf8_strict(b"\xED\xA0\x80"[:])) catch { _ => None })
    is None,
  )
  // Beyond U+10FFFF (F4 90 80 80)
  assert_true(
    (Some(@cluster.decode_utf8_strict(b"\xF4\x90\x80\x80"[:])) catch {
      _ => None
    })
    is None,
  )
  // Domain separation KDF produces distinct 32-byte subkeys
  let master = Bytes::make(32, b'\x42')
  let k1 = @cluster.derive_subkey(master[:], b"lunacast-gossip-v1"[:])
  let k2 = @cluster.derive_subkey(master[:], b"lunacast-loop-v1"[:])
  assert_eq(k1.length(), 32)
  assert_eq(k2.length(), 32)
  assert_true(k1 != k2)
}

///|
async test "StaticGossipDirectory blocks hop_count=255 wrap, replays, and expired pull resurrection" {
  let secret = Bytes::make(32, b'\x5A')
  let g1_raw = @cluster.StaticGossipDirectory::bind(
    local_node=1,
    bind_addr="127.0.0.1:0",
    seed_peers=[],
    secret~,
  )
  let g2_raw = @cluster.StaticGossipDirectory::bind(
    local_node=2,
    bind_addr="127.0.0.1:0",
    seed_peers=[g1_raw.local_addr().to_string()],
    secret~,
  )
  let g1 = as_dir(g1_raw)
  let g2 = as_dir(g2_raw)

  // Craft an authenticated packet with hop_count = 255 (Byte wrap attack) and replay it twice.
  let derived = @cluster.derive_subkey(secret[:], b"lunacast-gossip-v1"[:])
  let wrap_rt : @cluster.RouteOrigin = {
    namespace_prefix: mk_ns([b"wrap", b"attack"]),
    origin_node: 9,
    hop_count: b'\xFF',
    revision: 99UL,
    lease_until_ms: 5000UL,
    hop_path: [],
    route_cost: 100U,
    origin_epoch: 0UL,
  }
  let rt_body = @cluster.encode_route_origin(wrap_rt)
  let wall_ms = (@async.now() & 0x7FFF_FFFF_FFFF_FFFFL).reinterpret_as_uint64()
  let pkt_buf = Buffer(capacity=23 + rt_body.length() + 32)
  pkt_buf.write_byte(b'L')
  pkt_buf.write_byte(b'G')
  pkt_buf.write_byte(b'\x03') // gossip_op_route_upsert
  pkt_buf.write_byte(b'\x00')
  pkt_buf.write_byte(b'\x09') // sender_node = 9
  pkt_buf.write_byte(((rt_body.length() >> 8) & 0xFF).to_byte())
  pkt_buf.write_byte((rt_body.length() & 0xFF).to_byte())
  // seq = 100
  for sh = 56; sh >= 0; sh = sh - 8 {
    pkt_buf.write_byte(((100UL >> sh) & 0xFFUL).to_byte())
  }
  for sh = 56; sh >= 0; sh = sh - 8 {
    pkt_buf.write_byte(((wall_ms >> sh) & 0xFFUL).to_byte())
  }
  pkt_buf.write_bytesview(rt_body[:])
  let unsigned = pkt_buf.to_bytes()
  let tag = @cluster.hmac_sha256(derived[:], unsigned[:])
  let signed_buf = Buffer(capacity=unsigned.length() + 32)
  signed_buf.write_bytesview(unsigned[:])
  signed_buf.write_bytesview(tag[:])
  let signed_pkt = signed_buf.to_bytes()

  let raw_sock = @socket.UdpServer(@socket.Addr::parse("127.0.0.1:0"))
  raw_sock.sendto(signed_pkt, g2_raw.local_addr())
  raw_sock.sendto(signed_pkt, g2_raw.local_addr()) // exact replay
  ignore(g2.sync(now_ms=1000UL))
  assert_eq(g2_raw.auth_failures(), 0UL)
  assert_eq(g2_raw.replay_drops(), 1UL)
  // Hop wrap must NOT have inserted a route with hop_count = 0!
  assert_eq(
    g2
    .lookup_route_origins(
      mk_ns([b"wrap", b"attack"]),
      exclude_node=2,
      now_ms=1000UL,
    )
    .length(),
    0,
  )

  // Expired node on g1 must NOT be resurrected when g2 requests anti-entropy pull.
  g1.register_or_renew_node(
    {
      node_id: 1,
      public_uri: "https://g1:4433/moq",
      mesh_addr: "127.0.0.1:18101",
      worker_count: b'\x01',
      status: Healthy,
      revision: 0UL,
      lease_until_ms: 0UL,
      node_epoch: 0UL,
    },
    ttl_ms=500UL,
    now_ms=1000UL,
  )
  // Drain initial broadcast so g2 starts clean at t=2000 (after expiry at 1500).
  ignore(g2.sync(now_ms=2000UL))
  assert_true(g2.get_node(1, now_ms=2000UL) is None)
  g2_raw.request_anti_entropy()
  ignore(g1.sync(now_ms=2000UL))
  ignore(g2.sync(now_ms=2000UL))
  assert_true(g2.get_node(1, now_ms=2000UL) is None)

  raw_sock.close()
  g1_raw.close()
  g2_raw.close()
}

///|
async test "EtcdDirectory re-grants lease when keepalive returns expired TTL=0" {
  let mut grant_calls = 0
  let mut keepalive_calls = 0
  let srv = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  defer srv.close()
  let port = srv.addr.port()

  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      srv.run_forever((req, body_reader, conn) => {
        ignore(body_reader.read_all())
        let resp_json : Json = if req.path == "/v3/lease/grant" {
          grant_calls += 1
          let id = if grant_calls == 1 { "1001" } else { "1002" }
          { "ID": Json::string(id), "TTL": "10" }
        } else if req.path == "/v3/lease/keepalive" {
          keepalive_calls += 1
          // Signal expired lease with TTL=0!
          { "result": { "ID": "1001", "TTL": "0" } }
        } else {
          { "header": { "revision": "1" } }
        }
        let resp_hdrs : Map[@http.CaseInsensitiveString, String] = Map([
          (@http.CaseInsensitiveString("content-type"), "application/json"),
        ])
        conn.send_response(200, "OK", extra_headers=resp_hdrs)
        conn.write(resp_json)
        conn.end_response()
      })
    })

    let ep = "http://127.0.0.1:\{port}"
    let d = as_dir(@cluster.EtcdDirectory::new(local_node=5, endpoints=[ep]))
    let nd : @cluster.NodeRecord = {
      node_id: 5,
      public_uri: "https://n5:4433/moq",
      mesh_addr: "127.0.0.1:16005",
      worker_count: b'\x01',
      status: Healthy,
      revision: 0UL,
      lease_until_ms: 0UL,
      node_epoch: 0UL,
    }
    d.register_or_renew_node(nd, ttl_ms=10_000UL, now_ms=100UL)
    assert_eq(grant_calls, 1)
    // Second renew triggers keepalive -> TTL=0 -> must automatically re-grant!
    d.register_or_renew_node(nd, ttl_ms=10_000UL, now_ms=200UL)
    assert_eq(keepalive_calls, 1)
    assert_eq(grant_calls, 2)
  })
}

///|
async test "RedisDirectory preserves live cache entries when SCAN hits safety cap without cursor=0" {
  let tcp_srv = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer tcp_srv.close()
  let port = tcp_srv.addr.port()

  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      tcp_srv.run_forever((conn, _peer) => {
        while true {
          let hdr_opt = conn.read_until("\r\n") catch { _ => None }
          guard hdr_opt is Some(hdr) && hdr.has_prefix("*") else { break }
          let mut argc = 0
          for ch in hdr[1:] {
            argc = argc * 10 + (ch.to_int() - 48)
          }
          let args : Array[Bytes] = Array(capacity=argc)
          for i = 0; i < argc; i = i + 1 {
            let bline = (conn.read_until("\r\n") catch { _ => None }).unwrap_or(
              "$0",
            )
            let mut blen = 0
            for ch in bline[1:] {
              blen = blen * 10 + (ch.to_int() - 48)
            }
            let raw = conn.read_exactly(blen + 2)
            args.push(raw[0:blen].to_owned())
          }
          if args[0] == b"SET" || args[0] == b"set" {
            conn.write(b"+OK\r\n")
          } else if args[0] == b"SCAN" || args[0] == b"scan" {
            // Always return non-zero cursor "42" and empty key list so scan never completes!
            conn.write(b"*2\r\n$2\r\n42\r\n*0\r\n")
          } else {
            conn.write(b"+OK\r\n")
          }
        }
      })
    })

    let r_raw = @cluster.RedisDirectory::new(
      local_node=11,
      endpoint="127.0.0.1:\{port}",
    )
    let r = as_dir(r_raw)
    r.register_or_renew_node(
      {
        node_id: 11,
        public_uri: "https://r11:4433/moq",
        mesh_addr: "127.0.0.1:17011",
        worker_count: b'\x01',
        status: Healthy,
        revision: 0UL,
        lease_until_ms: 0UL,
        node_epoch: 0UL,
      },
      ttl_ms=10_000UL,
      now_ms=100UL,
    )
    assert_true(r.get_node(11, now_ms=200UL) is Some(_))
    ignore(r.sync(now_ms=200UL))
    // Because SCAN did not terminate with cursor "0", node 11 must NOT be evicted!
    assert_false(r.policy_snapshot_complete())
    assert_true(r.get_node(11, now_ms=200UL) is Some(_))
    r_raw.close()
  })
}

///|
async test "regression: Gossip 64-packet out-of-order anti-replay window and concurrent RedisDirectory mutex" {
  // 1. Out-of-order UDP gossip packets (seq=205 then seq=203) both succeed; duplicate seq=203 drops!
  let secret = Bytes::make(32, b'\x6B')
  let g_raw = @cluster.StaticGossipDirectory::bind(
    local_node=2,
    bind_addr="127.0.0.1:0",
    seed_peers=[],
    secret~,
  )
  let g = as_dir(g_raw)
  let derived = @cluster.derive_subkey(secret[:], b"lunacast-gossip-v1"[:])
  let make_rt_pkt = fn(name_b : Bytes, seq : UInt64, rev : UInt64) -> Bytes {
    let rt : @cluster.RouteOrigin = {
      namespace_prefix: mk_ns([b"ooo", name_b]),
      origin_node: 7,
      hop_count: b'\x00',
      revision: rev,
      lease_until_ms: 10_000UL,
      hop_path: [],
      route_cost: 100U,
      origin_epoch: 0UL,
    }
    let body = try! @cluster.encode_route_origin(rt)
    let wall_ms = (@async.now() & 0x7FFF_FFFF_FFFF_FFFFL).reinterpret_as_uint64()
    let pb = Buffer(capacity=23 + body.length() + 32)
    pb.write_byte(b'L')
    pb.write_byte(b'G')
    pb.write_byte(b'\x03')
    pb.write_byte(b'\x00')
    pb.write_byte(b'\x07')
    pb.write_byte(((body.length() >> 8) & 0xFF).to_byte())
    pb.write_byte((body.length() & 0xFF).to_byte())
    for sh = 56; sh >= 0; sh = sh - 8 {
      pb.write_byte(((seq >> sh) & 0xFFUL).to_byte())
    }
    for sh = 56; sh >= 0; sh = sh - 8 {
      pb.write_byte(((wall_ms >> sh) & 0xFFUL).to_byte())
    }
    pb.write_bytesview(body[:])
    let unsigned = pb.to_bytes()
    let tag = @cluster.hmac_sha256(derived[:], unsigned[:])
    let full = Buffer(capacity=unsigned.length() + 32)
    full.write_bytesview(unsigned[:])
    full.write_bytesview(tag[:])
    full.to_bytes()
  }
  let sender = @socket.UdpServer(@socket.Addr::parse("127.0.0.1:0"))
  let p205 = make_rt_pkt(b"a", 205UL, 1UL)
  let p203 = make_rt_pkt(b"b", 203UL, 2UL)
  sender.sendto(p205, g_raw.local_addr())
  sender.sendto(p203, g_raw.local_addr())
  ignore(g.sync(now_ms=500UL))
  assert_eq(g_raw.replay_drops(), 0UL)
  assert_eq(
    g
    .lookup_route_origins(mk_ns([b"ooo", b"b"]), exclude_node=2, now_ms=500UL)
    .length(),
    1,
  )
  // Re-sending seq=203 MUST now be rejected as a replay!
  sender.sendto(p203, g_raw.local_addr())
  ignore(g.sync(now_ms=510UL))
  assert_eq(g_raw.replay_drops(), 1UL)
  sender.close()
  g_raw.close()

  // 2. Concurrent coroutines sharing a single `RedisDirectory` serialize TCP frames without corruption!
  let tcp_srv = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer tcp_srv.close()
  let port = tcp_srv.addr.port()
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      tcp_srv.run_forever(
        (conn, _peer) => {
          while true {
            let hdr_opt = conn.read_until("\r\n") catch { _ => None }
            guard hdr_opt is Some(hdr) && hdr.has_prefix("*") else { break }
            let mut argc = 0
            for ch in hdr[1:] {
              argc = argc * 10 + (ch.to_int() - 48)
            }
            let args : Array[Bytes] = Array(capacity=argc)
            for i = 0; i < argc; i = i + 1 {
              let bline = (conn.read_until("\r\n") catch { _ => None }).unwrap_or(
                "$0",
              )
              let mut blen = 0
              for ch in bline[1:] {
                blen = blen * 10 + (ch.to_int() - 48)
              }
              let raw = conn.read_exactly(blen + 2)
              args.push(raw[0:blen].to_owned())
            }
            @async.pause()
            if args[0] == b"SCAN" {
              conn.write(b"*2\r\n$1\r\n0\r\n*0\r\n")
            } else {
              conn.write(b"+OK\r\n")
            }
          }
        },
        allow_failure=true,
      )
    })
    let r_raw = @cluster.RedisDirectory::new(
      local_node=3,
      endpoint="127.0.0.1:\{port}",
    )
    let r = as_dir(r_raw)
    @async.with_task_group(wg => {
      for k = 0; k < 6; k = k + 1 {
        let idx = k
        wg.spawn_bg(() => {
          ignore(
            r.publish_route(
              {
                namespace_prefix: mk_ns([b"conc", b"r\{idx}"]),
                origin_node: 3,
                hop_count: b'\x00',
                revision: 0UL,
                lease_until_ms: 0UL,
                hop_path: [3],
                route_cost: 100U,
                origin_epoch: 0UL,
              },
              ttl_ms=5000UL,
              now_ms=100UL,
            ),
          )
          ignore(r.sync(now_ms=110UL))
        })
      }
    })
    r_raw.close()
  })
}

///|
async test "Security regression: reject empty route/bad public_uri, directory HMAC tamper, and cross-node gossip spoofing" {
  // 1. Empty namespace route and non-moqt/https `public_uri` MUST fail encoding.
  let bad_uri_ok = (Some(
      @cluster.encode_node_record({
        node_id: 1,
        public_uri: "javascript:alert(1)",
        mesh_addr: "127.0.0.1:9000",
        worker_count: b'\x01',
        status: Healthy,
        revision: 1UL,
        lease_until_ms: 1000UL,
        node_epoch: 0UL,
      }),
    ) catch {
      _ => None
    })
    is Some(_)
  assert_false(bad_uri_ok)

  let empty_route_ok = (Some(
      @cluster.encode_route_origin({
        namespace_prefix: { parts: [], },
        origin_node: 1,
        hop_count: b'\x00',
        revision: 1UL,
        lease_until_ms: 1000UL,
        hop_path: [],
        route_cost: 100U,
        origin_epoch: 0UL,
      }),
    ) catch {
      _ => None
    })
    is Some(_)
  assert_false(empty_route_ok)

  // 2. Directory value HMAC sealing rejects unsigned & tampered payloads.
  let sec = Bytes::make(32, b'\x7A')
  let body = b"node-payload-1234"
  let sealed_val = @cluster.seal_directory_value(sec[:], body[:])
  assert_eq(@cluster.open_directory_value(sec[:], sealed_val[:]), Some(body))
  assert_eq(@cluster.open_directory_value(sec[:], body[:]), None)
  let bad = FixedArray::make(sealed_val.length(), b'\x00')
  for i = 0; i < sealed_val.length(); i = i + 1 {
    bad[i] = sealed_val.unsafe_get(i)
  }
  bad[4] = bad[4] ^ b'\xFF'
  assert_eq(
    @cluster.open_directory_value(sec[:], bad.unsafe_reinterpret_as_bytes()[:]),
    None,
  )

  // 3. StaticGossipDirectory MUST ignore cross-node `remove_node` / `withdraw_route` spoofing!
  let g1_raw = @cluster.StaticGossipDirectory::bind(
    local_node=1,
    bind_addr="127.0.0.1:0",
    seed_peers=[],
    secret=sec,
  )
  let g2_raw = @cluster.StaticGossipDirectory::bind(
    local_node=2,
    bind_addr="127.0.0.1:0",
    seed_peers=[g1_raw.local_addr().to_string()],
    secret=sec,
  )
  let g3_raw = @cluster.StaticGossipDirectory::bind(
    local_node=3,
    bind_addr="127.0.0.1:0",
    seed_peers=[g1_raw.local_addr().to_string()],
    secret=sec,
  )
  g1_raw.add_peer(g2_raw.local_addr())
  g1_raw.add_peer(g3_raw.local_addr())
  let g1 = as_dir(g1_raw)
  let g2 = as_dir(g2_raw)
  let g3 = as_dir(g3_raw)
  let now = @async.now().reinterpret_as_uint64()
  g2.register_or_renew_node(
    {
      node_id: 2,
      public_uri: "https://g2.example:4433/moq",
      mesh_addr: "127.0.0.1:18002",
      worker_count: b'\x01',
      status: Healthy,
      revision: 1UL,
      lease_until_ms: 0UL,
      node_epoch: 0UL,
    },
    ttl_ms=30_000UL,
    now_ms=now,
  )
  assert_true(
    g2.publish_route(
      {
        namespace_prefix: mk_ns([b"tenant", b"g2"]),
        origin_node: 2,
        hop_count: b'\x00',
        revision: 1UL,
        lease_until_ms: 0UL,
        hop_path: [],
        route_cost: 100U,
        origin_epoch: 0UL,
      },
      ttl_ms=30_000UL,
      now_ms=now,
    ),
  )
  ignore(g1.sync(now_ms=now + 10UL))
  assert_true(g1.get_node(2, now_ms=now + 10UL) is Some(_))
  assert_eq(
    g1
    .lookup_route_origins(
      mk_ns([b"tenant", b"g2"]),
      exclude_node=1,
      now_ms=now + 10UL,
    )
    .length(),
    1,
  )
  // Compromised node 3 attempts to remove node 2 and withdraw node 2's route!
  g3.remove_node(2)
  g3.withdraw_route(mk_ns([b"tenant", b"g2"]), 2)
  ignore(g1.sync(now_ms=now + 20UL))
  // Node 1 MUST retain both node 2 and its route (sender ownership binding).
  assert_true(g1.get_node(2, now_ms=now + 20UL) is Some(_))
  assert_eq(
    g1
    .lookup_route_origins(
      mk_ns([b"tenant", b"g2"]),
      exclude_node=1,
      now_ms=now + 20UL,
    )
    .length(),
    1,
  )
  g1_raw.close()
  g2_raw.close()
  g3_raw.close()
}

///|
async test "Gossip cluster synchronizes monotonic SubjectRevocation and LWW TrackMute across nodes and anti-entropy restarts" {
  let sec = Bytes::make(32, b'\x7A')
  let g1_raw = @cluster.StaticGossipDirectory::bind(
    local_node=1,
    bind_addr="127.0.0.1:0",
    seed_peers=[],
    secret=sec,
  )
  let g2_raw = @cluster.StaticGossipDirectory::bind(
    local_node=2,
    bind_addr="127.0.0.1:0",
    seed_peers=[g1_raw.local_addr().to_string()],
    secret=sec,
  )
  g1_raw.add_peer(g2_raw.local_addr())
  let g1 = as_dir(g1_raw)
  let g2 = as_dir(g2_raw)
  let now = @async.now().reinterpret_as_uint64()
  let mic_tr : @wire.FullTrackName = {
    track_ns: mk_ns([b"room", b"demo", b"bob"]),
    name: b"mic",
  }

  // Node 1 kicks bob (revoke_below_gen = 3) and mutes bob's mic.
  assert_true(
    g1.publish_revocation(
      {
        subject: "bob",
        revoke_below_gen: 3L,
        revision: 0UL,
        lease_until_ms: 0UL,
      },
      ttl_ms=60_000UL,
      now_ms=now,
    ),
  )
  assert_true(
    g1.publish_track_mute(
      { track: mic_tr, muted: true, revision: 0UL, lease_until_ms: 0UL, },
      ttl_ms=60_000UL,
      now_ms=now,
    ),
  )
  let deltas2 = g2.sync(now_ms=now + 5UL)
  assert_eq(g2.lookup_revocation("bob", now_ms=now + 5UL), 3L)
  assert_true(g2.is_track_muted_in_dir(mic_tr, now_ms=now + 5UL))
  assert_eq(deltas2.length(), 2)

  // Stale lower generation (gen = 2) on Node 2 MUST NOT downgrade the floor below 3!
  assert_false(
    g2.publish_revocation(
      {
        subject: "bob",
        revoke_below_gen: 2L,
        revision: 0UL,
        lease_until_ms: 0UL,
      },
      ttl_ms=60_000UL,
      now_ms=now + 10UL,
    ),
  )
  assert_eq(g2.lookup_revocation("bob", now_ms=now + 10UL), 3L)

  // Node 3 cold-boots later and pulls anti-entropy from Node 2 -> immediately recovers both kick & mute!
  let g3_raw = @cluster.StaticGossipDirectory::bind(
    local_node=3,
    bind_addr="127.0.0.1:0",
    seed_peers=[g2_raw.local_addr().to_string()],
    secret=sec,
  )
  let g3 = as_dir(g3_raw)
  g3_raw.request_anti_entropy()
  @async.sleep(10)
  ignore(g2.sync(now_ms=now + 20UL))
  @async.sleep(10)
  ignore(g3.sync(now_ms=now + 30UL))
  assert_eq(g3.lookup_revocation("bob", now_ms=now + 30UL), 3L)
  assert_true(g3.is_track_muted_in_dir(mic_tr, now_ms=now + 30UL))

  g1_raw.close()
  g2_raw.close()
  g3_raw.close()
}

///|
fn write_u16_be_test(buf : Buffer, v : Int32) -> Unit {
  buf.write_byte(((v >> 8) & 0xFF).to_byte())
  buf.write_byte((v & 0xFF).to_byte())
}

///|
fn write_u64_be_test(buf : Buffer, v : UInt64) -> Unit {
  for s = 56; s >= 0; s = s - 8 {
    buf.write_byte(((v >> s) & 0xFFUL).to_byte())
  }
}

///|
test "Phase 2.1: v1 LN/LR backward decode, v2 LO/LS roundtrip, hop_path anti-loop, and Healthy>Draining+cost+penalty ranking" {
  // 1. Hand-craft legacy v1 NodeRecord ("LN", 0x4C4E) and verify backward-compatible decode (`node_epoch == 0UL`).
  let v1_nd = Buffer(capacity=64)
  write_u16_be_test(v1_nd, 0x4C4E)
  write_u16_be_test(v1_nd, 9)
  v1_nd.write_byte(b'\x04')
  v1_nd.write_byte(b'\x01')
  write_u64_be_test(v1_nd, 55UL)
  write_u64_be_test(v1_nd, 120_000UL)
  let pub_u = b"https://n9.local:4433/moq"
  let mesh_u = b"10.0.0.9:15433"
  write_u16_be_test(v1_nd, pub_u.length())
  v1_nd.write_bytesview(pub_u[:])
  write_u16_be_test(v1_nd, mesh_u.length())
  v1_nd.write_bytesview(mesh_u[:])
  let dec_v1_nd = try! @cluster.decode_node_record(v1_nd.to_bytes()[:])
  assert_eq(dec_v1_nd.node_id, 9)
  assert_eq(dec_v1_nd.node_epoch, 0UL)
  assert_eq(dec_v1_nd.public_uri, "https://n9.local:4433/moq")
  assert_eq(dec_v1_nd.mesh_addr, "10.0.0.9:15433")

  // 2. Hand-craft legacy v1 RouteOrigin ("LR", 0x4C52) -> auto-populates `hop_path=[origin]`, `route_cost=hop*100`, `origin_epoch=0`.
  let v1_rt = Buffer(capacity=64)
  write_u16_be_test(v1_rt, 0x4C52)
  write_u16_be_test(v1_rt, 9)
  v1_rt.write_byte(b'\x02')
  v1_rt.write_byte(b'\x02')
  write_u64_be_test(v1_rt, 77UL)
  write_u64_be_test(v1_rt, 120_000UL)
  write_u16_be_test(v1_rt, 4)
  v1_rt.write_bytesview(b"room"[:])
  write_u16_be_test(v1_rt, 4)
  v1_rt.write_bytesview(b"demo"[:])
  let dec_v1_rt = try! @cluster.decode_route_origin(v1_rt.to_bytes()[:])
  assert_eq(dec_v1_rt.origin_node, 9)
  assert_eq(dec_v1_rt.hop_path, [9])
  assert_eq(dec_v1_rt.route_cost, 200U)
  assert_eq(dec_v1_rt.origin_epoch, 0UL)

  // 3. v2 LO/LS exact roundtrip with `node_epoch`, `origin_epoch`, `route_cost`, and multi-node `hop_path`.
  let v2_nd : @cluster.NodeRecord = {
    node_id: 9,
    public_uri: "https://n9.local:4433/moq",
    mesh_addr: "10.0.0.9:15433",
    worker_count: b'\x04',
    status: Healthy,
    revision: 88UL,
    lease_until_ms: 200_000UL,
    node_epoch: 0x0001_2345_6789_ABCDUL,
  }
  let v2_nd_wire = try! @cluster.encode_node_record(v2_nd)
  assert_eq(v2_nd_wire[0], b'L')
  assert_eq(v2_nd_wire[1], b'O')
  assert_eq(try! @cluster.decode_node_record(v2_nd_wire[:]), v2_nd)

  let v2_rt : @cluster.RouteOrigin = {
    namespace_prefix: mk_ns([b"room", b"demo"]),
    origin_node: 3,
    hop_count: b'\x02',
    revision: 19UL,
    lease_until_ms: 200_000UL,
    hop_path: [3, 2],
    route_cost: 600U,
    origin_epoch: 9001UL,
  }
  let v2_rt_wire = try! @cluster.encode_route_origin(v2_rt)
  assert_eq(v2_rt_wire[0], b'L')
  assert_eq(v2_rt_wire[1], b'S')
  assert_eq(try! @cluster.decode_route_origin(v2_rt_wire[:]), v2_rt)

  // 4. Explicit 3-node `hop_path` loop guard (`1 -> 2 -> 3 -> 1` MUST be blocked at node 1).
  let looped : @cluster.RouteOrigin = {
    namespace_prefix: mk_ns([b"room", b"loop"]),
    origin_node: 3,
    hop_count: b'\x02',
    revision: 1UL,
    lease_until_ms: 0UL,
    hop_path: [3, 1, 2],
    route_cost: 200U,
    origin_epoch: 10UL,
  }
  assert_false(@cluster.can_accept_cascade_route_v2(1, looped))
  assert_true(@cluster.can_accept_cascade_route_v2(4, looped))

  // 5. Multi-origin ranking: non-penalized > penalized, Healthy > Draining, lower route_cost > higher.
  let nodes : Map[UInt16, @cluster.NodeRecord] = Map([
    (
      2,
      {
        node_id: 2,
        public_uri: "https://n2.local/moq",
        mesh_addr: "10.0.0.2:15433",
        worker_count: b'\x02',
        status: Draining,
        revision: 1UL,
        lease_until_ms: 50_000UL,
        node_epoch: 100UL,
      },
    ),
    (
      3,
      {
        node_id: 3,
        public_uri: "https://n3.local/moq",
        mesh_addr: "10.0.0.3:15433",
        worker_count: b'\x02',
        status: Healthy,
        revision: 1UL,
        lease_until_ms: 50_000UL,
        node_epoch: 100UL,
      },
    ),
    (
      4,
      {
        node_id: 4,
        public_uri: "https://n4.local/moq",
        mesh_addr: "10.0.0.4:15433",
        worker_count: b'\x02',
        status: Healthy,
        revision: 1UL,
        lease_until_ms: 50_000UL,
        node_epoch: 100UL,
      },
    ),
  ])
  let candidates : Array[@cluster.RouteOrigin] = [
    // Node 2 is Draining with cheapest cost (50) -> MUST rank behind Healthy nodes 3 and 4!
    {
      namespace_prefix: mk_ns([b"room", b"r1"]),
      origin_node: 2,
      hop_count: b'\x00',
      revision: 1UL,
      lease_until_ms: 50_000UL,
      hop_path: [2],
      route_cost: 50U,
      origin_epoch: 100UL,
    },
    // Node 3 is Healthy cross-region (cost 500).
    {
      namespace_prefix: mk_ns([b"room", b"r1"]),
      origin_node: 3,
      hop_count: b'\x01',
      revision: 1UL,
      lease_until_ms: 50_000UL,
      hop_path: [3],
      route_cost: 500U,
      origin_epoch: 100UL,
    },
    // Node 4 is Healthy same-region (cost 100) -> MUST be #1 when not penalized!
    {
      namespace_prefix: mk_ns([b"room", b"r1"]),
      origin_node: 4,
      hop_count: b'\x01',
      revision: 1UL,
      lease_until_ms: 50_000UL,
      hop_path: [4],
      route_cost: 100U,
      origin_epoch: 100UL,
    },
    // Loop route containing local_node=1 -> MUST be filtered out completely.
    looped,
  ]
  let thash = @cluster.hash_track_name({
    track_ns: mk_ns([b"room", b"r1"]),
    name: b"video",
  })
  let empty_pen : Map[UInt16, UInt64] = Map([])
  let ranked = @cluster.rank_route_candidates(
    candidates,
    1,
    nid => nodes.get(nid),
    empty_pen,
    thash,
    10_000UL,
  )
  assert_eq(ranked.length(), 3)
  assert_eq(ranked[0].origin_node, 4)
  assert_eq(ranked[1].origin_node, 3)
  assert_eq(ranked[2].origin_node, 2)

  // Penalize Node 4 until 15,000ms -> Node 3 jumps to #1, Node 2 is #2, penalized Node 4 falls back to #3!
  let pen : Map[UInt16, UInt64] = Map([(4, 15_000UL)])
  let ranked_pen = @cluster.rank_route_candidates(
    candidates,
    1,
    nid => nodes.get(nid),
    pen,
    thash,
    10_000UL,
  )
  assert_eq(ranked_pen.length(), 3)
  assert_eq(ranked_pen[0].origin_node, 3)
  assert_eq(ranked_pen[1].origin_node, 2)
  assert_eq(ranked_pen[2].origin_node, 4)
}

///|
test "Phase 2.2: ClusterStateStore node_epoch fencing rejects zombie writes and purges stale routes" {
  let store = @cluster.ClusterStateStore::new(local_node=1)
  assert_true(
    try! store.upsert_node({
      node_id: 2,
      public_uri: "https://n2.local/moq",
      mesh_addr: "10.0.0.2:15433",
      worker_count: b'\x02',
      status: Healthy,
      revision: 10UL,
      lease_until_ms: 60_000UL,
      node_epoch: 1000UL,
    }),
  )
  assert_true(
    try! store.upsert_route({
      namespace_prefix: mk_ns([b"room", b"old"]),
      origin_node: 2,
      hop_count: b'\x00',
      revision: 11UL,
      lease_until_ms: 60_000UL,
      hop_path: [2],
      route_cost: 100U,
      origin_epoch: 1000UL,
    }),
  )
  ignore(store.take_deltas())

  // Node 2 restarts with a strictly higher epoch (2000UL) and lower revision (1UL):
  // MUST take over and immediately withdraw all epoch-1000 stale routes!
  assert_true(
    try! store.upsert_node({
      node_id: 2,
      public_uri: "https://n2.local/moq",
      mesh_addr: "10.0.0.2:15433",
      worker_count: b'\x02',
      status: Healthy,
      revision: 1UL,
      lease_until_ms: 90_000UL,
      node_epoch: 2000UL,
    }),
  )
  let deltas = store.take_deltas()
  assert_true(
    deltas.any(fn(d) { d is @cluster.RouteWithdrawn(origin_node=2, ..) }),
  )
  assert_eq(
    store.lookup_route_origins(mk_ns([b"room", b"old"]), 1, 2000UL).length(),
    0,
  )

  // Delayed zombie write-backs from epoch 1000 (even with huge revision 99999UL) MUST be rejected!
  assert_false(
    try! store.upsert_node({
      node_id: 2,
      public_uri: "https://zombie.local/moq",
      mesh_addr: "10.0.0.2:15433",
      worker_count: b'\x02',
      status: Dead,
      revision: 99_999UL,
      lease_until_ms: 90_000UL,
      node_epoch: 1000UL,
    }),
  )
  assert_false(
    try! store.upsert_route({
      namespace_prefix: mk_ns([b"room", b"zombie"]),
      origin_node: 2,
      hop_count: b'\x00',
      revision: 99_999UL,
      lease_until_ms: 90_000UL,
      hop_path: [2],
      route_cost: 100U,
      origin_epoch: 1000UL,
    }),
  )
  assert_eq(store.known_node_epoch(2), 2000UL)
}

///|
async test "Phase 2.2: StaticGossipDirectory resets SeqWindow on HMAC-verified newer node_epoch and triggers anti-entropy" {
  let sec = b"gossip-epoch-secret-0123456789ab"
  let g1_raw = @cluster.StaticGossipDirectory::bind(
    local_node=1,
    bind_addr="127.0.0.1:0",
    seed_peers=[],
    secret=sec,
  )
  let g2_raw = @cluster.StaticGossipDirectory::bind(
    local_node=2,
    bind_addr="127.0.0.1:0",
    seed_peers=[g1_raw.local_addr().to_string()],
    secret=sec,
  )
  let g1 = as_dir(g1_raw)
  let g2 = as_dir(g2_raw)
  let now = 50_000UL

  // Initial incarnation of Node 2 (epoch = 100) registers itself and publishes route `old-room`.
  g2.register_or_renew_node(
    {
      node_id: 2,
      public_uri: "https://n2.local:4433/moq",
      mesh_addr: "127.0.0.1:15102",
      worker_count: b'\x02',
      status: Healthy,
      revision: 0UL,
      lease_until_ms: 0UL,
      node_epoch: 100UL,
    },
    ttl_ms=30_000UL,
    now_ms=now,
  )
  assert_true(
    g2.publish_route(
      {
        namespace_prefix: mk_ns([b"room", b"stale-before-restart"]),
        origin_node: 2,
        hop_count: b'\x00',
        revision: 0UL,
        lease_until_ms: 0UL,
        hop_path: [2],
        route_cost: 100U,
        origin_epoch: 100UL,
      },
      ttl_ms=30_000UL,
      now_ms=now,
    ),
  )
  @async.sleep(10)
  ignore(g1.sync(now_ms=now + 10UL))
  assert_eq(
    g1
    .lookup_route_origins(
      mk_ns([b"room", b"stale-before-restart"]),
      exclude_node=1,
      now_ms=now + 10UL,
    )
    .length(),
    1,
  )
  g2_raw.close()

  // Node 2 restarts quickly with a brand-new `StaticGossipDirectory` and higher `node_epoch = 200`.
  let g2_restarted_raw = @cluster.StaticGossipDirectory::bind(
    local_node=2,
    bind_addr="127.0.0.1:0",
    seed_peers=[g1_raw.local_addr().to_string()],
    secret=sec,
  )
  let g2_restarted = as_dir(g2_restarted_raw)
  g2_restarted.register_or_renew_node(
    {
      node_id: 2,
      public_uri: "https://n2.local:4433/moq",
      mesh_addr: "127.0.0.1:15102",
      worker_count: b'\x02',
      status: Healthy,
      revision: 0UL,
      lease_until_ms: 0UL,
      node_epoch: 200UL,
    },
    ttl_ms=30_000UL,
    now_ms=now + 20UL,
  )
  @async.sleep(10)
  ignore(g1.sync(now_ms=now + 30UL))
  // Old route from epoch 100 MUST be purged immediately and anti-entropy resync counter bumped!
  assert_eq(
    g1
    .lookup_route_origins(
      mk_ns([b"room", b"stale-before-restart"]),
      exclude_node=1,
      now_ms=now + 30UL,
    )
    .length(),
    0,
  )
  assert_true(g1.full_resync_count() >= 1UL)
  g1_raw.close()
  g2_restarted_raw.close()
}

///|
async test "Phase 2.2: RedisDirectory tracks incomplete SCAN recovery and bumps full_resync_count" {
  let tcp_srv = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer tcp_srv.close()
  let port = tcp_srv.addr.port()
  @async.with_task_group(group => {
    let scan_calls : Ref[Int32] = Ref(0)
    group.spawn_bg(no_wait=true, () => {
      tcp_srv.run_forever(
        (conn, _peer) => {
          defer conn.close()
          let scratch = FixedArray::make(4096, b'\x00')
          while true {
            let n = conn.read(scratch, offset=0, max_len=4096) catch {
              _ => break
            }
            if n <= 0 {
              break
            }
            let raw = scratch.unsafe_reinterpret_as_bytes()[0:n]
            // Detect SCAN vs SET/MGET simply via command token.
            let is_scan = raw.find(b"$4\r\nSCAN\r\n"[:]) is Some(_)
            if is_scan {
              scan_calls.val += 1
              if scan_calls.val == 1 {
                // First SCAN fails with a server error -> forces `needs_full_reconcile = true`!
                conn.write(b"-ERR transient scan failure\r\n"[:]) catch {
                  _ => break
                }
              } else {
                // Second SCAN succeeds with cursor "0" and empty keys -> full reconcile completes!
                conn.write(b"*2\r\n$1\r\n0\r\n*0\r\n"[:]) catch {
                  _ => break
                }
              }
            } else {
              conn.write(b"+OK\r\n"[:]) catch {
                _ => break
              }
            }
          }
        },
        allow_failure=true,
      )
    })

    let r_raw = @cluster.RedisDirectory::new(
      local_node=1,
      endpoint="redis://127.0.0.1:\{port}",
    )
    let r = as_dir(r_raw)
    assert_eq(r.full_resync_count(), 0UL)
    // First sync fails mid-SCAN and arms `needs_full_reconcile`.
    let first_ok = (Some(r.sync(now_ms=1000UL)) catch { _ => None }) is Some(_)
    assert_false(first_ok)
    // Second sync recovers and performs full reconcile -> increments `full_resync_count`.
    ignore(r.sync(now_ms=2000UL))
    assert_eq(r.full_resync_count(), 1UL)
    assert_true(r.policy_snapshot_complete())
    r_raw.close()
  })
}
