///|
/// Unit & live-network tests for `cascade`:
/// 1. Fixed 32-byte `LoopHeader` / `LoopFrame` wire layout & 180 KiB multi-slice streaming pass-through
/// 2. Mutual 256-bit `HMAC-SHA256` Loopback TCP handshake (accepts valid sibling, rejects spoofed key)
/// 3. `LoopPullTable` & `MeshPullTable` single-pull subscription deduplication ($N \to 1$)
/// 4. `PureCidRouter` (`--dispatch=pure`): client source-port NAT migration (0 drops), `draining`
///    Initial gate, and single-worker crash isolation (0 blast radius on surviving workers)
/// 5. Live UDP Raw QUIC **mutual TLS (`Ask::Required`)** inter-node cascade (`MeshQuicClient` <->
///    mTLS `Endpoint`), verifying both authenticated media pull AND handshake rejection of an
///    untrusted node certificate!

///|
fn mk_track(ns : Array[Bytes], name : Bytes) -> @wire.FullTrackName {
  { track_ns: { parts: ns, }, name, }
}

///|
fn mk_kf_props() -> Bytes {
  let b0 = @loc.frame_marking_byte0(
    start_of_frame=true,
    end_of_frame=true,
    independent=true,
    discardable=false,
    base_layer_sync=true,
    temporal_id=b'\x00',
  )
  let mark = Bytes::from_array([b0])
  let meta = try! @loc.LocFastMeta::build(
    timescale=90_000UL,
    timestamp=0UL,
    marking=mark[:],
  )
  let buf = Buffer(capacity=16)
  try! @loc.encode_loc_properties(buf, meta)
  buf.to_bytes()
}

///|
test "LoopFrame enforces exact 32-byte header and streams 180 KiB keyframe without reassembly" {
  let hdr : @cascade.LoopHeader = {
    op: @cascade.loop_op_object_slice,
    flags: (@cascade.loop_flag_first_piece.to_int() |
    @cascade.loop_flag_last_piece.to_int()).to_byte(),
    track_slot: 42U,
    group_id: 99UL,
    subgroup_id: 1U,
    object_id: 7U,
    priority: b'\x20',
    status_byte: b'\x00',
    loc_flags16: 0,
    props_len: 0,
    payload_len: 0,
  }
  let frame_small = try! @cascade.encode_loop_frame(
    hdr,
    b"\x08\x02"[:],
    b"opus"[:],
  )
  // Header is strictly 32 bytes + 2B props + 4B payload = 38 bytes!
  assert_eq(frame_small.length(), 38)
  let parsed_hdr = try! @cascade.decode_loop_header(frame_small[0:32])
  assert_eq(parsed_hdr.track_slot, 42U)
  assert_eq(parsed_hdr.group_id, 99UL)
  assert_eq(parsed_hdr.props_len, 2)
  assert_eq(parsed_hdr.payload_len, 4)

  // 180,000-byte keyframe (> 65,535B) auto-slices into 32 KiB 32B-headed frames and decodes cleanly!
  let relay = @relay.RelayEngine::new()
  let pub_p = relay.add_peer().unwrap()
  let sub_p = relay.add_peer().unwrap()
  let tr = mk_track([b"l2", b"room"], b"4k")
  let tid = relay.register_publisher(pub_p, tr, 0UL, kind=Video).unwrap()
  guard relay.subscribe(sub_p, 0UL, tr) is Ok(..) else { fail("sub failed") }

  let big_payload = Bytes::make(180_000, b'\x7A')
  let props = mk_kf_props()
  let orig : @relay.FastObjectRef = {
    track_id: tid,
    delivery: @wire.Subgroup,
    group_id: 5UL,
    subgroup_id: 0UL,
    object_id: 0UL,
    priority: b'\x80',
    default_priority: false,
    status: @wire.obj_status_normal,
    subgroup_first_object: true,
    subgroup_end_of_group: false,
    meta: try! @loc.parse_loc_properties(props[:]),
    raw_props: props[:],
    payload_len: 180_000,
    offset: 0,
    payload: big_payload[:],
    arrival_ms: 10UL,
  }
  let frames : Array[Bytes] = []
  try! @cascade.encode_object_to_loop_frames(9U, orig, frames)
  assert_eq(frames.length(), 6) // ceil(180000 / 32768) == 6 slices

  let rx_tracker = @cascade.LoopRxStreamTracker::new()
  let mut rx_bytes = 0
  for i = 0; i < frames.length(); i = i + 1 {
    let f = frames[i]
    let fh = try! @cascade.decode_loop_header(f[0:32])
    let pl = fh.props_len.to_int()
    let dl = fh.payload_len.to_int()
    let fobj = try! rx_tracker.decode_to_fast_object(
      tid,
      fh,
      f[32:32 + pl].to_owned(),
      f[32 + pl:32 + pl + dl].to_owned(),
      10UL,
    )
    ignore(relay.on_fast_object(fobj, 10UL))
    while true {
      match relay.poll_peer_next(sub_p, 10UL) {
        Idle => break
        SendSubgroupObject(stream_id~, prefix~, payload~, ..) => {
          rx_bytes += payload.length()
          relay.on_peer_stream_acked(
            sub_p,
            stream_id,
            prefix.length() + payload.length(),
          )
        }
        _ => ()
      }
    }
  }
  assert_eq(rx_bytes, 180_000)

  // Verify LoopPullTable deduplicates 50 viewers into 1 wire pull!
  let pulls = @cascade.LoopPullTable::new()
  for v = 0; v < 50; v = v + 1 {
    let (slot, first) = pulls.acquire(tr, b'\x02').unwrap()
    assert_eq(slot, 1U)
    assert_eq(first, v == 0)
  }
  // Wrong owner_worker cannot release another worker's pull slot!
  assert_true(pulls.release(tr, owner_worker=b'\x01') is None)
  for v = 0; v < 49; v = v + 1 {
    assert_true(pulls.release(tr, owner_worker=b'\x02') is None)
  }
  assert_eq(pulls.release(tr, owner_worker=b'\x02'), Some((b'\x02', 1U)))
}

///|
async test "Loopback TCP mutual 256-bit HMAC handshake authenticates sibling and blocks intruder" {
  let good_secret = Bytes::make(32, b'\x3C')
  let bad_secret = Bytes::make(32, b'\x99')
  let srv = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  let addr = srv.addr

  @async.with_task_group(group => {
    // 1. Valid mutual handshake between Worker 0 and Worker 3.
    let srv_task = group.spawn(() => {
      let (conn, _) = srv.accept()
      defer conn.close()
      @cascade.perform_loop_server_handshake(conn, b'\x00', good_secret[:])
    })
    let cli_conn = @socket.Tcp::connect(addr)
    let seen_srv = @cascade.perform_loop_client_handshake(
      cli_conn,
      b'\x03',
      good_secret[:],
    )
    cli_conn.close()
    assert_eq(seen_srv, b'\x00')
    assert_eq(srv_task.wait(), b'\x03')

    // 2. Spoofed secret MUST fail handshake on server!
    let srv_reject_task = group.spawn(() => {
      let (conn, _) = srv.accept()
      defer conn.close()
      let ok = Some(
        @cascade.perform_loop_server_handshake(conn, b'\x00', good_secret[:]),
      ) catch {
        _ => None
      }
      ok is None
    })
    let evil_conn = @socket.Tcp::connect(addr)
    let cli_ok = Some(
      @cascade.perform_loop_client_handshake(
        evil_conn,
        b'\x01',
        bad_secret[:],
        timeout_ms=300,
      ),
    ) catch {
      _ => None
    }
    evil_conn.close()
    assert_true(cli_ok is None)
    assert_true(srv_reject_task.wait())
    srv.close()
  })
}

///|
test "PureCidRouter preserves worker target across client NAT port migration and isolates crashed worker" {
  let secret = @cid.CidSecret::new(
    0x0123_4567_89AB_CDEFUL,
    config_rotation=b'\x02',
  )
  let w0 = try! @socket.Addr::parse("127.0.0.1:21000")
  let w1 = try! @socket.Addr::parse("127.0.0.1:21001")
  let w2 = try! @socket.Addr::parse("127.0.0.1:21002")
  let w3 = try! @socket.Addr::parse("127.0.0.1:21003")
  let router = @cascade.PureCidRouter::new(local_node=1, secret~, worker_addrs=[
    w0, w1, w2, w3,
  ])

  // Mint an 8-byte CID owned by Node 1, Worker 2.
  let cid_w2 = try! @cid.try_encode_cid(
    1,
    b'\x02',
    secret,
    b"\xAA\xBB\xCC\xDD"[:],
  )
  // Build a QUIC 1-RTT short-header packet: `[0x40][8B DCID][payload...]`
  let pkt_buf = Buffer(capacity=32)
  pkt_buf.write_byte(b'\x40')
  pkt_buf.write_bytesview(cid_w2[:])
  pkt_buf.write_bytesview(b"encrypted-quic-payload"[:])
  let short_pkt = pkt_buf.to_bytes()

  // Client sends from old Wi-Fi IP/port, then migrates to 5G IP + 50 different source ports ->
  // EVERY single packet routes deterministically to Worker 2 (`w2`)!
  let addr_wifi = try! @socket.Addr::parse("192.168.1.50:54321")
  assert_eq(router.classify_client_packet(short_pkt[:], addr_wifi), Some(w2))
  for p = 40000; p < 40050; p = p + 1 {
    let addr_5g = try! @socket.Addr::parse("100.64.88.9:\{p}")
    assert_eq(router.classify_client_packet(short_pkt[:], addr_5g), Some(w2))
  }

  // Kill Worker 1 (`set_worker_alive(1, false)`) -> Worker 2's routed traffic is 100% unaffected!
  router.set_worker_alive(b'\x01', false)
  assert_eq(router.classify_client_packet(short_pkt[:], addr_wifi), Some(w2))

  // Enter Draining -> new unrouted Initial packets are blocked, while existing Routed packets pass!
  router.set_draining(true)
  let init_buf = Buffer(capacity=64)
  init_buf.write_byte(b'\xC0') // Long header Initial
  init_buf.write_bytesview(b"\x00\x00\x00\x01"[:]) // QUIC v1
  init_buf.write_byte(b'\x08')
  init_buf.write_bytesview(b"\x11\x22\x33\x44\x55\x66\x77\x88"[:]) // Random client ODCID (unrouted)
  init_buf.write_byte(b'\x00')
  let init_pkt = init_buf.to_bytes()
  assert_eq(router.classify_client_packet(init_pkt[:], addr_wifi), None)
  assert_eq(router.stats().dropped_draining_initial, 1UL)
  assert_eq(router.classify_client_packet(short_pkt[:], addr_wifi), Some(w2))
}

///|
async test "MeshQuicClient cascades MOQT objects over live Raw QUIC mTLS and rejects untrusted peer cert" {
  let cert_node1 = @driver.generate_mesh_mtls_cert(
    Bytes::make(32, b'\x11')[:],
    host="localhost",
  )
  let cert_node2 = @driver.generate_mesh_mtls_cert(
    Bytes::make(32, b'\x22')[:],
    host="localhost",
  )
  let cert_rogue = @driver.generate_mesh_mtls_cert(
    Bytes::make(32, b'\xEE')[:],
    host="localhost",
  )
  let trusted = [cert_node1.cert_der(), cert_node2.cert_der()]
  let secret = @cid.CidSecret::new(0x5566_7788_99AA_BBCCUL)

  let relay1 = @relay.RelayEngine::new()
  let pub1 = relay1.add_peer().unwrap()
  let tr = mk_track([b"mesh", b"room1"], b"video")
  ignore(relay1.register_publisher(pub1, tr, 0UL, kind=Video))
  // Seed a keyframe in Node 1's cache so Late-Join immediately delivers on mTLS subscribe!
  let kf_props = mk_kf_props()
  ignore(
    relay1.on_object_chunk(
      pub1,
      {
        delivery: @wire.Subgroup,
        track_alias: 0UL,
        request_id: 0UL,
        group_id: 1UL,
        subgroup_id: 0UL,
        object_id: 0UL,
        priority: b'\x80',
        default_priority: false,
        end_of_group: false,
        status: @wire.obj_status_normal,
        properties: kf_props[:],
        payload_len: 14,
        offset: 0,
        data: b"mtls-cascade-0"[:],
      },
      10UL,
    ),
  )

  let srv_cfg = @cascade.build_mesh_quic_server_config(
    bind_addr="127.0.0.1:0",
    node_id=1,
    worker_slot=b'\x00',
    cid_secret=secret,
    local_cert=cert_node1,
    trusted_peer_certs=trusted[:],
  )

  let mut srv_addr_opt : @socket.Addr? = None
  let mut stop_srv = false
  let srv_sessions : Map[Bytes, (@session.MoqtSession, @relay.PeerId, UInt64?)] = Map([],
  )
  let pacer_to_quic : Map[UInt64, UInt64] = Map([])

  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      @driver.run_quic_udp_server(
        srv_cfg,
        cert_node1,
        on_ready=addr => srv_addr_opt = Some(addr),
        should_stop=() => stop_srv,
        on_session=(sess, now_us) => {
          let now_ms = (now_us / 1000L).reinterpret_as_uint64()
          let (msess, pid, ctrl_opt) = match srv_sessions.get(sess.cid) {
            Some(t) => t
            None => {
              let ms = @session.MoqtSession::new(Server, transport=NativeQuic)
              let p = relay1.add_peer().unwrap()
              let csid = sess.open_uni()
              let setup_b = try! ms.build_setup(
                extra_options=@cascade.build_mesh_setup_options(1, b'\x00'),
              )
              sess.write(csid, setup_b, fin=false)
              let tup = (ms, p, Some(csid))
              srv_sessions[sess.cid] = tup
              tup
            }
          }
          ignore(ctrl_opt)
          for ev in sess.take_events() {
            match ev {
              @conn.Event::Readable(sid) => {
                let d = sess.read(sid)
                let fin = sess.finished(sid)
                if d.length() > 0 || fin {
                  if (sid & 0x2UL) != 0UL {
                    msess.on_uni_stream_data(sid, d[:], fin, _ => ())
                  } else {
                    msess.on_bidi_stream_data(sid, d[:], fin)
                  }
                }
              }
              _ => ()
            }
          }
          for mev in msess.take_events() {
            if mev
              is @session.RequestReceived(
                stream_id~,
                msg=@wire.ControlMsg::Subscribe(request_id~, track~, params~),
              ) {
              if relay1.subscribe(pid, request_id, track, params~, now_ms~)
                is Ok(tx_alias~, ..) {
                ignore(msess.respond_subscribe_ok(stream_id, tx_alias))
              }
            }
          }
          for act in msess.take_actions() {
            if act is @session.WriteStream(sid, bytes, fin) {
              sess.write(sid, bytes, fin~)
            }
          }
          while true {
            match relay1.poll_peer_next(pid, now_ms) {
              Idle => break
              SendSubgroupObject(stream_id=psid, prefix~, payload~, fin~) => {
                let qsid = match pacer_to_quic.get(psid) {
                  Some(s) => s
                  None => {
                    let s = sess.open_uni()
                    pacer_to_quic[psid] = s
                    s
                  }
                }
                let buf = Buffer(capacity=prefix.length() + payload.length())
                buf.write_bytesview(prefix)
                buf.write_bytesview(payload)
                let wb = buf.to_bytes()
                sess.write(qsid, wb, fin~)
                relay1.on_peer_stream_acked(pid, psid, wb.length())
              }
              _ => ()
            }
          }
        },
      )
    })

    while srv_addr_opt is None {
      @async.sleep(2)
    }
    let srv_addr = srv_addr_opt.unwrap()

    // 1. Rogue client with untrusted cert MUST fail mTLS handshake and never establish MOQT!
    let rogue_cli = @cascade.MeshQuicClient::connect(
      local_node=9,
      remote_endpoint=srv_addr.to_string(),
      local_cert=cert_rogue,
      trusted_peer_certs=trusted[:],
    )
    let rogue_udp = @socket.UdpClient(srv_addr)
    let clock = @driver.MonotonicClock::start()
    let rbuf = FixedArray::make(4096, b'\x00')
    for tick = 0; tick < 15; tick = tick + 1 {
      let us = clock.now_us()
      rogue_cli.quic_cli.tick(us)
      for pkt in rogue_cli.quic_cli.poll_out(us) {
        rogue_udp.send(pkt) catch {
          _ => ()
        }
      }
      let rx = @async.with_timeout_opt(8, () => rogue_udp.recv(rbuf)) catch {
        _ => None
      }
      if rx is Some(n) && n > 0 {
        let p = Bytes::from_array(rbuf[:n])
        rogue_cli.quic_cli.recv(p, clock.now_us()) catch {
          _ => ()
        }
      }
    }
    rogue_udp.close()
    assert_false(rogue_cli.is_established())

    // 2. Trusted Node 2 mTLS client establishes MOQT, subscribes, and pulls `mtls-cascade-0`!
    let relay2 = @relay.RelayEngine::new()
    let mesh_pub2 = relay2.add_peer().unwrap()
    let viewer2 = relay2.add_peer().unwrap()
    // Pre-register viewer2's subscription waiting on mesh_pub2 (or register after subscribe_ok).
    let node2_cli = @cascade.MeshQuicClient::connect(
      local_node=2,
      remote_endpoint=srv_addr.to_string(),
      local_cert=cert_node2,
      trusted_peer_certs=trusted[:],
    )
    assert_true(@driver.addr_eq(node2_cli.remote_addr(), srv_addr))
    assert_false(node2_cli.subscribe_track(1, tr))
    let udp2 = @socket.UdpClient(srv_addr)
    let mut subscribed = false
    let mut got_sub_ok = false
    let mut got_payload = b""

    for step = 0; step < 60 && got_payload.is_empty(); step = step + 1 {
      let us = clock.now_us()
      node2_cli.quic_cli.tick(us)
      node2_cli.step(relay2, mesh_pub2, us, on_sub_ok=(sub_tr, _, _) => {
        got_sub_ok = true
        ignore(relay2.subscribe(viewer2, 0UL, sub_tr))
      })
      if node2_cli.is_established() && !subscribed {
        subscribed = node2_cli.subscribe_track(1, tr)
        assert_true(node2_cli.subscribe_track(1, tr))
        node2_cli.step(relay2, mesh_pub2, clock.now_us())
      }
      for pkt in node2_cli.quic_cli.poll_out(clock.now_us()) {
        udp2.send(pkt) catch {
          _ => ()
        }
      }
      let rx = @async.with_timeout_opt(10, () => udp2.recv(rbuf)) catch {
        _ => None
      }
      if rx is Some(n) && n > 0 {
        let p = Bytes::from_array(rbuf[:n])
        node2_cli.quic_cli.recv(p, clock.now_us()) catch {
          _ => ()
        }
        node2_cli.step(relay2, mesh_pub2, clock.now_us(), on_sub_ok=(
          sub_tr,
          _,
          _,
        ) => {
          got_sub_ok = true
          ignore(relay2.subscribe(viewer2, 0UL, sub_tr))
        })
      }
      while true {
        match relay2.poll_peer_next(viewer2, 20UL) {
          Idle => break
          SendSubgroupObject(payload~, ..) => got_payload = payload.to_owned()
          _ => ()
        }
      }
    }

    udp2.close()
    stop_srv = true
    assert_true(node2_cli.is_established())
    assert_true(got_sub_ok)
    assert_eq(node2_cli.peer_node_id(), 1)
    assert_eq(got_payload, b"mtls-cascade-0")
    // A second viewer shares the upstream pull until the last release.
    assert_false(node2_cli.unsubscribe_track(1, tr, relay2, mesh_pub2))
    assert_true(relay2.is_publisher_bound(tr))
    assert_true(node2_cli.unsubscribe_track(1, tr, relay2, mesh_pub2))
    assert_false(relay2.is_publisher_bound(tr))
    assert_false(node2_cli.unsubscribe_track(1, tr, relay2, mesh_pub2))
    // Cancel before SUBSCRIBE_OK, then allow a fresh attempt.
    assert_true(node2_cli.subscribe_track(1, tr))
    assert_true(node2_cli.unsubscribe_track(1, tr, relay2, mesh_pub2))
    assert_true(node2_cli.subscribe_track(1, tr))
    assert_true(node2_cli.unsubscribe_track(1, tr, relay2, mesh_pub2))
  })
}

///|
test "LoopFrame rejects 32-bit overflow, isolates interleaved groups, and preserves LocFastMeta flags" {
  let relay = @relay.RelayEngine::new()
  let pub_p = relay.add_peer().unwrap()
  let tr = mk_track([b"l2", b"multi"], b"video")
  let tid = relay.register_publisher(pub_p, tr, 0UL, kind=Video).unwrap()
  let props = mk_kf_props()
  let meta = try! @loc.parse_loc_properties(props[:])

  // 1. Subgroup ID > 0xFFFF_FFFF must fail explicitly instead of silently truncating!
  let bad_obj : @relay.FastObjectRef = {
    track_id: tid,
    delivery: @wire.Subgroup,
    group_id: 1UL,
    subgroup_id: 0x1_0000_0000UL,
    object_id: 0UL,
    priority: b'\x80',
    default_priority: false,
    status: @wire.obj_status_normal,
    subgroup_first_object: true,
    subgroup_end_of_group: false,
    meta,
    raw_props: props[:],
    payload_len: 4,
    offset: 0,
    payload: b"test"[:],
    arrival_ms: 1UL,
  }
  let bad_out : Array[Bytes] = []
  assert_true(
    (Some(@cascade.encode_object_to_loop_frames(1U, bad_obj, bad_out)) catch {
      _ => None
    })
    is None,
  )

  // 2. Interleave two 70 KiB objects across Group 10 and Group 11 on the SAME (track_slot=1, subgroup=0)!
  let pay_g10 = Bytes::make(70_000, b'\xAA')
  let pay_g11 = Bytes::make(70_000, b'\xBB')
  let obj_g10 : @relay.FastObjectRef = {
    ..bad_obj,
    group_id: 10UL,
    subgroup_id: 0UL,
    payload_len: 70_000,
    payload: pay_g10[:],
  }
  let obj_g11 : @relay.FastObjectRef = {
    ..bad_obj,
    group_id: 11UL,
    subgroup_id: 0UL,
    payload_len: 70_000,
    payload: pay_g11[:],
  }
  let frames10 : Array[Bytes] = []
  let frames11 : Array[Bytes] = []
  try! @cascade.encode_object_to_loop_frames(1U, obj_g10, frames10)
  try! @cascade.encode_object_to_loop_frames(1U, obj_g11, frames11)
  assert_eq(frames10.length(), 3)
  assert_eq(frames11.length(), 3)

  let rx = @cascade.LoopRxStreamTracker::new()
  let mut bytes10 = 0
  let mut bytes11 = 0
  for i = 0; i < 3; i = i + 1 {
    for pair in [(frames10[i], 10UL), (frames11[i], 11UL)] {
      let (f, expected_g) = pair
      let fh = try! @cascade.decode_loop_header(f[0:32])
      let pl = fh.props_len.to_int()
      let dl = fh.payload_len.to_int()
      let fo = try! rx.decode_to_fast_object(
        tid,
        fh,
        f[32:32 + pl].to_owned(),
        f[32 + pl:32 + pl + dl].to_owned(),
        10UL,
      )
      assert_eq(fo.group_id, expected_g)
      assert_true(fo.meta.is_independent())
      if expected_g == 10UL {
        bytes10 += fo.payload.length()
      } else {
        bytes11 += fo.payload.length()
      }
    }
  }
  assert_eq(bytes10, 70_000)
  assert_eq(bytes11, 70_000)
}

///|
async test "PureCidRouter blocks forged return reflection, IPv6 affinity collision, and draining Initial spoof" {
  let secret = @cid.CidSecret::new(0x1122_3344_5566_7788UL)
  let auth_key = Bytes::make(32, b'\xCC')
  let w0 = try! @socket.Addr::parse("127.0.0.1:21100")
  let w1 = try! @socket.Addr::parse("127.0.0.1:21101")
  let router = @cascade.PureCidRouter::new(
    local_node=1,
    secret~,
    worker_addrs=[w0, w1],
    proxy_auth_key=auth_key,
  )

  // 1. Even if an attacker embeds a valid LunaCast CID in an Initial packet, draining blocks it!
  let valid_cid = try! @cid.try_encode_cid(
    1,
    b'\x00',
    secret,
    b"\x01\x02\x03\x04"[:],
  )
  let spoof_init = Buffer(capacity=32)
  spoof_init.write_byte(b'\xC0') // Initial
  spoof_init.write_bytesview(b"\x00\x00\x00\x01"[:])
  spoof_init.write_byte(b'\x08')
  spoof_init.write_bytesview(valid_cid[:])
  spoof_init.write_byte(b'\x00')
  let spoof_pkt = spoof_init.to_bytes()
  router.set_draining(true)
  let cli_v6_a = try! @socket.Addr::parse("[2001:db8::1]:40000")
  assert_eq(router.classify_client_packet(spoof_pkt[:], cli_v6_a), None)
  assert_eq(router.stats().dropped_draining_initial, 1UL)

  // 2. Two distinct IPv6 clients with identical port do NOT collide in affinity ring; dead worker slot overwrites in-place!
  router.set_draining(false)
  let cli_v6_b = try! @socket.Addr::parse("[2001:db8::2]:40000")
  let target_a1 = router.classify_client_packet(spoof_pkt[:], cli_v6_a).unwrap()
  let target_b1 = router.classify_client_packet(spoof_pkt[:], cli_v6_b).unwrap()
  assert_true(target_a1 != target_b1)
  // Kill w0 -> cli_v6_a must transparently fail over to w1 and stay pinned there!
  router.set_worker_alive(b'\x00', false)
  assert_eq(router.classify_client_packet(spoof_pkt[:], cli_v6_a), Some(w1))
  assert_eq(router.classify_client_packet(spoof_pkt[:], cli_v6_a), Some(w1))

  // 3. Live PureCidRouter::run rejects untrusted/forged UDP reflection packets on ret_sock!
  let victim_sock = @socket.UdpServer(@socket.Addr::parse("127.0.0.1:0"))
  let fake_worker_sock = @socket.UdpServer(@socket.Addr::parse("127.0.0.1:0"))
  let trusted_worker_sock = @socket.UdpServer(
    @socket.Addr::parse("127.0.0.1:0"),
  )
  let live_router = @cascade.PureCidRouter::new(
    local_node=1,
    secret~,
    worker_addrs=[trusted_worker_sock.addr],
    proxy_auth_key=auth_key,
  )
  let mut ret_addr_opt : @socket.Addr? = None
  let mut stop = false
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      live_router.run(
        public_bind_addr="127.0.0.1:0",
        return_bind_addr="127.0.0.1:0",
        on_ready=(_, ra) => ret_addr_opt = Some(ra),
        should_stop=() => stop,
      )
    })
    while ret_addr_opt is None {
      @async.sleep(2)
    }
    let ret_addr = ret_addr_opt.unwrap()
    // (a) Untrusted source socket sending even a validly signed envelope MUST be dropped!
    let forged_src_env = @driver.encode_udp_proxy_envelope(
      victim_sock.addr,
      b"reflection-attack"[:],
      auth_key=auth_key[:],
    )
    fake_worker_sock.sendto(forged_src_env, ret_addr)
    // (b) Trusted worker socket sending an envelope with wrong MAC MUST also be dropped!
    let bad_mac_env = @driver.encode_udp_proxy_envelope(
      victim_sock.addr,
      b"tampered-mac"[:],
      auth_key=Bytes::make(32, b'\x01')[:],
    )
    trusted_worker_sock.sendto(bad_mac_env, ret_addr)
    @async.sleep(30)
    let vbuf = FixedArray::make(128, b'\x00')
    let reflected = @async.with_timeout_opt(25, () => victim_sock.recvfrom(vbuf)) catch {
      _ => None
    }
    assert_true(reflected is None)
    assert_eq(live_router.stats().return_packets, 0UL)
    assert_eq(live_router.stats().dropped_untrusted_return, 2UL)
    stop = true
  })
  victim_sock.close()
  fake_worker_sock.close()
  trusted_worker_sock.close()
}

///|
async test "MeshQuicClient fails closed when peer SETUP omits mandatory OriginNodeId option" {
  let cert_srv = @driver.generate_ephemeral_mesh_cert(host="localhost")
  let cert_cli = @driver.generate_ephemeral_mesh_cert(host="localhost")
  let trusted = [cert_srv.cert_der(), cert_cli.cert_der()]
  let secret = @cid.CidSecret::new(0x1357_9BDF_2468_ACE0UL)
  let srv_cfg = @cascade.build_mesh_quic_server_config(
    bind_addr="127.0.0.1:0",
    node_id=1,
    worker_slot=b'\x00',
    cid_secret=secret,
    local_cert=cert_srv,
    trusted_peer_certs=trusted[:],
  )
  let mut srv_addr_opt : @socket.Addr? = None
  let mut stop_srv = false
  let srv_sent : Map[Bytes, Bool] = Map([])

  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      @driver.run_quic_udp_server(
        srv_cfg,
        cert_srv,
        on_ready=a => srv_addr_opt = Some(a),
        should_stop=() => stop_srv,
        on_session=(sess, _now_us) => {
          if !srv_sent.contains(sess.cid) {
            srv_sent[sess.cid] = true
            let ms = @session.MoqtSession::new(Server, transport=NativeQuic)
            let csid = sess.open_uni()
            // Intentionally send SETUP WITHOUT `setup_opt_origin_node`!
            let sb = try! ms.build_setup()
            sess.write(csid, sb, fin=false)
          }
          ignore(sess.take_events())
        },
      )
    })
    while srv_addr_opt is None {
      @async.sleep(2)
    }
    let srv_addr = srv_addr_opt.unwrap()
    let relay = @relay.RelayEngine::new()
    let mesh_pub = relay.add_peer().unwrap()
    let cli = @cascade.MeshQuicClient::connect(
      local_node=2,
      remote_endpoint=srv_addr.to_string(),
      local_cert=cert_cli,
      trusted_peer_certs=trusted[:],
    )
    let udp = @socket.UdpClient(srv_addr)
    let clock = @driver.MonotonicClock::start()
    let rbuf = FixedArray::make(4096, b'\x00')
    for _i = 0; _i < 40 && !cli.is_closed(); _i = _i + 1 {
      let us = clock.now_us()
      cli.quic_cli.tick(us)
      cli.step(relay, mesh_pub, us)
      for pkt in cli.quic_cli.poll_out(clock.now_us()) {
        udp.send(pkt) catch {
          _ => ()
        }
      }
      let rx = @async.with_timeout_opt(8, () => udp.recv(rbuf)) catch {
        _ => None
      }
      if rx is Some(n) && n > 0 {
        cli.quic_cli.recv(Bytes::from_array(rbuf[:n]), clock.now_us()) catch {
          _ => ()
        }
        cli.step(relay, mesh_pub, clock.now_us())
      }
    }
    udp.close()
    stop_srv = true
    assert_false(cli.is_established())
    assert_true(cli.is_closed())
  })
}

///|
test "PureCidRouter balances new Initials by worker load and preserves O(1) SplitMix64 affinity" {
  let secret = @cid.CidSecret::new(0x1122_3344_5566_7788UL)
  let w0 = try! @socket.Addr::parse("127.0.0.1:22000")
  let w1 = try! @socket.Addr::parse("127.0.0.1:22001")
  let w2 = try! @socket.Addr::parse("127.0.0.1:22002")
  let router = @cascade.PureCidRouter::new(local_node=1, secret~, worker_addrs=[
    w0, w1, w2,
  ])
  // Worker 0 and 1 are heavily loaded; Worker 2 is idle -> new Initial MUST land on Worker 2.
  router.set_worker_load(b'\x00', 80)
  router.set_worker_load(b'\x01', 50)
  router.set_worker_load(b'\x02', 2)

  let init_buf = Buffer(capacity=32)
  init_buf.write_byte(b'\xC0')
  init_buf.write_bytesview(b"\x00\x00\x00\x01"[:])
  init_buf.write_byte(b'\x08')
  init_buf.write_bytesview(b"\xAA\xBB\xCC\xDD\xEE\xFF\x00\x11"[:])
  init_buf.write_byte(b'\x00')
  let init_pkt = init_buf.to_bytes()

  let c1 = try! @socket.Addr::parse("10.0.0.10:50001")
  assert_eq(router.classify_client_packet(init_pkt[:], c1), Some(w2))
  // Repeated Initial retransmissions from the same address stick to Worker 2 even if load changes.
  router.set_worker_load(b'\x02', 100)
  assert_eq(router.classify_client_packet(init_pkt[:], c1), Some(w2))

  // A brand-new client prefers the least-loaded healthy worker (Worker 1, load=50).
  let c2 = try! @socket.Addr::parse("10.0.0.11:50002")
  assert_eq(router.classify_client_packet(init_pkt[:], c2), Some(w1))

  // If Worker 2 dies, c1 rebinds cleanly to the next least-loaded healthy worker (Worker 1).
  router.set_worker_alive(b'\x02', false)
  assert_eq(router.classify_client_packet(init_pkt[:], c1), Some(w1))
}

///|
test "PureCidRouter 4096-slot TTL affinity never overwrites active handshakes and evicts expired entries" {
  let secret = @cid.CidSecret::new(0x1357_2468_ACE0_FDB9UL, config_rotation=1)
  let w0 = try! @socket.Addr::parse("127.0.0.1:42000")
  let w1 = try! @socket.Addr::parse("127.0.0.1:42001")
  let w2 = try! @socket.Addr::parse("127.0.0.1:42002")
  let w3 = try! @socket.Addr::parse("127.0.0.1:42003")
  let router = @cascade.PureCidRouter::new(local_node=1, secret~, worker_addrs=[
    w0, w1, w2, w3,
  ])
  let init_buf = Buffer(capacity=32)
  init_buf.write_byte(b'\xC0')
  init_buf.write_bytesview(b"\x00\x00\x00\x01"[:])
  init_buf.write_byte(b'\x08')
  init_buf.write_bytesview(b"\x01\x02\x03\x04\x05\x06\x07\x08"[:])
  init_buf.write_byte(b'\x00')
  let init_pkt = init_buf.to_bytes()

  // 1. Find 10 distinct client addresses hashing to the exact same base bucket (`hash & 4095`).
  let anchor = try! @socket.Addr::parse("10.99.0.1:10000")
  let target_bucket = @driver.addr_hash64(anchor) & 4095UL
  let colliding : Array[@socket.Addr] = [anchor]
  let mut cand_port = 10001
  while colliding.length() < 10 && cand_port < 65000 {
    let cand = try! @socket.Addr::parse("10.99.0.1:\{cand_port}")
    if (@driver.addr_hash64(cand) & 4095UL) == target_bucket {
      colliding.push(cand)
    }
    cand_port += 1
  }
  assert_eq(colliding.length(), 10)

  // Pin the first 8 colliding clients inside the 8-way bucket at t = 1_000 ms, biasing each to a
  // specific worker via load so any accidental overwrite would route to a different worker!
  let pinned_targets : Array[@socket.Addr] = []
  for i = 0; i < 8; i = i + 1 {
    router.set_worker_load(b'\x00', if i % 4 == 0 { 0 } else { 100 })
    router.set_worker_load(b'\x01', if i % 4 == 1 { 0 } else { 100 })
    router.set_worker_load(b'\x02', if i % 4 == 2 { 0 } else { 100 })
    router.set_worker_load(b'\x03', if i % 4 == 3 { 0 } else { 100 })
    let assigned = router
      .classify_client_packet(init_pkt[:], colliding[i], now_ms=1_000UL)
      .unwrap()
    pinned_targets.push(assigned)
  }

  // Flip worker loads completely so any overwrite + re-pick would choose `w3`, then send 2 overflow
  // colliding clients at t = 2_000 ms (within the 15s TTL).
  router.set_worker_load(b'\x00', 500)
  router.set_worker_load(b'\x01', 500)
  router.set_worker_load(b'\x02', 500)
  router.set_worker_load(b'\x03', 0)
  let ov1 = router
    .classify_client_packet(init_pkt[:], colliding[8], now_ms=2_000UL)
    .unwrap()
  let ov2 = router
    .classify_client_packet(init_pkt[:], colliding[9], now_ms=2_000UL)
    .unwrap()
  // Overflow handshakes remain deterministically sticky via stateless consistent hash:
  assert_eq(
    router.classify_client_packet(init_pkt[:], colliding[8], now_ms=2_500UL),
    Some(ov1),
  )
  assert_eq(
    router.classify_client_packet(init_pkt[:], colliding[9], now_ms=2_500UL),
    Some(ov2),
  )
  // NONE of the 8 active in-flight handshakes were overwritten!
  for i = 0; i < 8; i = i + 1 {
    assert_eq(
      router.classify_client_packet(init_pkt[:], colliding[i], now_ms=3_000UL),
      Some(pinned_targets[i]),
    )
  }

  // 2. Advance past the 15s TTL (t = 20_000 ms) -> expired slots reclaim cleanly and use least-loaded `w3`!
  assert_eq(
    router.classify_client_packet(init_pkt[:], colliding[8], now_ms=20_000UL),
    Some(w3),
  )

  // 3. Zero-allocation IPv6 `addr_eq` & `addr_hash64` equivalence across textual forms.
  let v6_a = try! @socket.Addr::parse("[2001:db8:0:0::1]:4433")
  let v6_b = try! @socket.Addr::parse("[2001:db8::1]:4433")
  assert_true(@driver.addr_eq(v6_a, v6_b))
  assert_eq(@driver.addr_hash64(v6_a), @driver.addr_hash64(v6_b))
}

///|
test "L2 LoopStream preserves 2-byte LOC VIDEO_FRAME_MARKING spatial LID across workers for SVC shedding" {
  let b0 = @loc.frame_marking_byte0(
    start_of_frame=true,
    end_of_frame=true,
    independent=false,
    discardable=false,
    base_layer_sync=false,
    temporal_id=b'\x01',
  )
  let marking = Bytes::from_array([b0, b'\x02'])
  let meta = try! @loc.LocFastMeta::build(marking=marking[:])
  let props_buf = Buffer()
  try! @loc.encode_loc_properties(props_buf, meta)
  let raw_props = props_buf.to_bytes()

  let tid : @relay.TrackId = { key: { idx: 1, gen: 1U, }, }
  let obj : @relay.FastObjectRef = {
    track_id: tid,
    delivery: @wire.Subgroup,
    group_id: 5UL,
    subgroup_id: 0UL,
    object_id: 1UL,
    priority: b'\x80',
    default_priority: false,
    status: @wire.obj_status_normal,
    subgroup_first_object: false,
    subgroup_end_of_group: false,
    meta,
    raw_props: raw_props[:],
    payload_len: 4,
    offset: 0,
    payload: b"svc!"[:],
    arrival_ms: 100UL,
  }
  let frames : Array[Bytes] = []
  try! @cascade.encode_object_to_loop_frames(7U, obj, frames)
  assert_eq(frames.length(), 1)
  let raw_frame = frames[0]
  let hdr = try! @cascade.decode_loop_header(raw_frame[0:32])
  let plen = hdr.props_len.to_int()
  let dlen = hdr.payload_len.to_int()
  let props = raw_frame[32:32 + plen].to_owned()
  let payload = raw_frame[32 + plen:32 + plen + dlen].to_owned()
  let tracker = @cascade.LoopRxStreamTracker::new()
  let out_obj = try! tracker.decode_to_fast_object(
    tid, hdr, props, payload, 200UL,
  )
  assert_eq(out_obj.meta.layer_id(), Some(b'\x02'))
  assert_eq(out_obj.meta.temporal_id(), b'\x01')
}
