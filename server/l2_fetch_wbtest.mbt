///|
fn fetch_test_worker(slot : Byte) -> WorkerRuntime raise {
  WorkerRuntime::new(
    LunaCastConfig::default().with_overrides(
      workers=4,
      worker_slot=slot,
      cluster_secret=Bytes::make(32, b'\x5c'),
      allow_unauthenticated=true,
    ),
  )
}

///|
fn fetch_test_query() -> FetchQuery {
  { request_id: 68UL, track: repair_test_track, params: repair_test_params(), }
}

///|
test "sibling FETCH chooses exact owners first and never fans out to unrelated workers" {
  let rt = fetch_test_worker(b'\x00')
  let tr = repair_test_track
  rt.record_sibling_ns({ parts: [b"room"], }, b'\x01')
  rt.record_sibling_ns({ parts: [b"other"], }, b'\x03')
  rt.record_sibling_ns(tr.track_ns, b'\x02')
  rt.record_sibling_ns(tr.track_ns, b'\x01')
  assert_eq(rt.sibling_fetch_owners(tr), [b'\x02', b'\x01'])
  let peer = rt.relay.add_peer().unwrap()
  ignore(rt.relay.register_publisher(peer, tr, 3UL).unwrap())
  assert_true(rt.sibling_fetch_owners(tr).is_empty())
  rt.active_l2_pulls[@relay.encode_track_key(tr)] = {
    track: tr,
    stop_q: @async.Queue(kind=Blocking(1)),
    opened_ms: 1UL,
    unsub_requested: false,
  }
  assert_eq(rt.sibling_fetch_owners(tr), [b'\x02', b'\x01'])
  assert_true(
    rt.answer_sibling_fetch(
      @wire.Fetch(request_id=68UL, track=tr, params=[]),
      10UL,
    )
    is Refused(code, _) &&
    code == @wire.req_err_does_not_exist,
  )
  rt.relay.set_track_muted(tr, true)
  assert_true(rt.sibling_fetch_owners(tr).is_empty())
}

///|
test "owner applies FETCH filters, mute and zero-duration policy before sending any data" {
  let rt = fetch_test_worker(b'\x01')
  let q = fetch_test_query()
  let msg = @wire.ControlMsg::Fetch(
    request_id=q.request_id,
    track=q.track,
    params=q.params,
  )
  let peer = rt.relay.add_peer().unwrap()
  let props : Array[@wire.KeyValuePair] = [
    IntPair(@wire.prop_max_cache_duration, 500UL),
  ]
  ignore(
    rt.relay
    .register_publisher(peer, q.track, 3UL, track_properties=props)
    .unwrap(),
  )
  ignore(rt.relay.on_object_chunk(peer, repair_test_chunk(), 10UL))
  guard rt.answer_sibling_fetch(msg, 20UL)
    is Cached(track_properties~, objects=1, stream~, ..) else {
    fail("missing cached object")
  }
  assert_true(track_properties.is_empty())
  assert_true(stream.has_suffix(b"ciphertext"))
  let included = @wire.ControlMsg::Fetch(
    request_id=q.request_id,
    track=q.track,
    params=[q.params[0]],
  )
  assert_true(
    rt.answer_sibling_fetch(included, 20UL) is Cached(track_properties=ts, ..) &&
    ts == props,
  )
  assert_false(rt.answer_sibling_fetch(msg, 600UL) is Cached(objects=1, ..))
  rt.relay.set_track_muted(q.track, true)
  assert_true(
    rt.answer_sibling_fetch(msg, 20UL) is Refused(code, _) &&
    code == @wire.req_err_unauthorized,
  )
  rt.relay.set_track_muted(q.track, false)
  let next = rt.relay.add_peer().unwrap()
  ignore(
    rt.relay
    .register_publisher(next, q.track, 3UL, track_properties=[
      @wire.lunacast_audio_track,
      IntPair(@wire.prop_max_cache_duration, 0UL),
    ])
    .unwrap(),
  )
  ignore(rt.relay.on_object_chunk(next, repair_test_chunk(), 30UL))
  assert_true(
    rt.answer_sibling_fetch(msg, 40UL) is Refused(code, _) &&
    code == @wire.req_err_not_supported,
  )
}

///|
test "sibling FETCH strips authorization and preserves the exact location and request ID" {
  let q = fetch_test_query()
  let expected = q.params.copy()
  q.params.push({
    ptype: @wire.param_authorization_token,
    value: LenBytes(
      @wire.encode_auth_token(
        UseValue(token_type=0UL, token_value=b"session-only"),
      ),
    ),
  })
  let encoded = q.sibling_request()
  let h = @cascade.decode_loop_header(encoded[0:32])
  assert_eq(h.op, loop_op_cache_fetch)
  assert_eq(h.track_slot.reinterpret_as_int(), encoded.length() - 32)
  guard @wire.decode_control_msg(encoded[32:])
    is Some((Fetch(request_id~, track~, params~), n)) else {
    fail("missing FETCH")
  }
  assert_eq(n, encoded.length() - 32)
  assert_eq(request_id, q.request_id)
  assert_eq(track, q.track)
  assert_eq(params.length(), expected.length())
  for param in expected {
    assert_true(params.contains(param))
  }
}

///|
test "outstanding sibling reads are bounded per peer and per worker and released on failure" {
  let rt = fetch_test_worker(b'\x00')
  let limits = rt.sibling_fetches
  let peers = Array::makei(5, _ => rt.relay.add_peer().unwrap())
  for i in 0..<4 {
    for _ in 0..<4 {
      assert_true(limits.acquire(peers[i]))
    }
    assert_false(limits.acquire(peers[i]))
  }
  assert_false(limits.acquire(peers[4]))
  assert_eq(limits.outbound, max_sibling_fetches)
  for p in peers {
    for _ in 0..<4 {
      limits.release(p)
    }
  }
  assert_eq(limits.outbound, 0)
  assert_true(limits.per_peer.is_empty())
}

///|
async test "authenticated FETCH skips a wrong track owner and reads a complete multi-slice range" {
  let rt = fetch_test_worker(b'\x00')
  let empty = fetch_test_worker(b'\x01')
  let owner = fetch_test_worker(b'\x02')
  let q = fetch_test_query()
  let peer = rt.relay.add_peer().unwrap()
  let pub_peer = owner.relay.add_peer().unwrap()
  ignore(
    owner.relay
    .register_publisher(pub_peer, q.track, 3UL, cache_mode=Windowed)
    .unwrap(),
  )
  let blob = Bytes::make(100_000, b'\x41')
  let obj = {
    ..repair_test_chunk(),
    data: blob[:],
    payload_len: blob.length(),
  }
  ignore(owner.relay.on_object_chunk(pub_peer, obj, 1UL))
  let clock = @driver.MonotonicClock::start()
  @async.with_task_group(group => {
    for dest in [empty, owner] {
      let srv = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
      let slot = dest.cfg.worker_slot
      rt.register_sibling_loop(slot, srv.addr.to_string())
      rt.record_sibling_ns(q.track.track_ns, slot)
      group.spawn_bg(no_wait=true, () => {
        srv.run_forever(
          (tcp, _) => {
            let client = @cascade.perform_loop_server_handshake(
              tcp,
              slot,
              effective_l2_secret(dest.cfg)[:],
            )
            assert_eq(client, b'\x00')
            let (hdr, _, _) = @cascade.read_loop_frame(tcp)
            assert_eq(hdr.op, loop_op_cache_fetch)
            dest.serve_sibling_fetch(clock, tcp, hdr.track_slot)
          },
          allow_failure=false,
        )
      })
    }
    let owners = rt.sibling_fetch_owners(q.track)
    let result = rt.fetch_from_siblings(peer, q, owners)
    guard result is Cached(stream~, objects=1, ..) else {
      fail("owner read failed")
    }
    assert_true(stream.has_suffix(blob))
    assert_true(
      @wire.parse_uni_stream_header(stream[:]) is Some((FetchStream(68UL), _)),
    )
    assert_true(rt.sibling_fetches.per_peer.is_empty())
    assert_eq(owner.sibling_fetches.inbound, 0)
    assert_eq(rt.active_l2_pulls.length(), 0)
    assert_true(rt.relay.find_track(q.track) is None)
  })
}

///|
test "sibling FETCH rechecks scope, token revocation, mute and cancellation before opening a stream" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let secret = b"test-only-sibling-fetch-signing-key"
  for
    state in [
      "allowed", "wrong-room", "revoked", "kicked", "muted", "cancelled",
    ] {
    let rt = @relay.RelayEngine::new()
    let auth = AuthVerifier::new(hs256_secret=secret)
    let viewer = RepairTestPeer::new(rt, cert, auth~)
    let pc = viewer.pc
    let q = fetch_test_query()
    let root = match state {
      "wrong-room" => "room/other"
      "kicked" => "room"
      _ => "room/test"
    }
    let claims = build_jwt_claims(
      subject="viewer",
      jti="fetch-ticket",
      generation=1L,
      root~,
      sub_prefixes=["*"],
      exp_sec=@async.now() / 1000L + 60L,
    )
    let token = @cluster.string_to_utf8_bytes(sign_hs256_jwt(claims, secret[:]))
    q.params.push({
      ptype: @wire.param_authorization_token,
      value: LenBytes(
        @wire.encode_auth_token(UseValue(token_type=0UL, token_value=token)),
      ),
    })
    let payload = @wire.encode_control_msg(
      Fetch(request_id=q.request_id, track=q.track, params=q.params),
    )
    viewer.client.write(4UL, payload, fin=true)
    for pkt in viewer.client.poll_out(30_000L) {
      viewer.endpoint.recv(
        pkt,
        @socket.Addr::parse("127.0.0.1:9000"),
        31_000L,
        wall=@async.now() / 1000L,
      )
    }
    for ev in viewer.sess.take_events() {
      if ev is @driver.PeerEvent::Readable(4UL, data, fin) {
        pc.moqt.on_bidi_stream_data(4UL, data[:], fin)
      }
    }
    let waiting : Array[(FetchReply, Int64) -> Unit] = []
    pc.dispatch_moqt_events(
      viewer.sess,
      1U.to_uint16(),
      rt,
      32_000L,
      32UL,
      _ => (),
      (_, _) => (),
      _ => (),
      _ => (),
      _ => false,
      (_, _, _, _) => (),
      _ => None,
      _ => None,
      on_sibling_fetch=(_, reply) => {
        waiting.push(reply)
        true
      },
    )
    if state == "wrong-room" {
      assert_true(waiting.is_empty())
      pc.flush_moqt(viewer.sess, 32_000L)
      assert_true(viewer.sess.buffered(4UL) > 0UL)
      continue
    }
    assert_eq(waiting.length(), 1)
    match state {
      "revoked" => auth.revoke_jti("fetch-ticket")
      "kicked" =>
        auth.revoke_subject_below(
          encode_room_revocation_key("test", "viewer"),
          2L,
        )
      "muted" => rt.set_track_muted(q.track, true)
      "cancelled" => pc.moqt.on_stop_sending(4UL)
      _ => ()
    }
    let buf = Buffer()
    @wire.encode_fetch_header(buf, q.request_id)
    let wire = buf.to_bytes()
    waiting[0](
      Cached(params=[], track_properties=[], stream=wire, objects=0),
      45_000L,
    )
    if state == "allowed" {
      assert_eq(viewer.sess.buffered(3UL), wire.length().to_uint64())
    } else {
      assert_eq(viewer.sess.buffered(3UL), 0UL)
      if state != "cancelled" {
        assert_true(viewer.sess.buffered(4UL) > 0UL)
      }
    }
  }
}

///|
test "video repair uses a local hit and drops late or superseded sibling replies" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for state in ["local", "sibling", "expired", "cancelled", "rejoined"] {
    let relay = @relay.RelayEngine::new()
    let up = RepairTestPeer::new(relay, cert)
    let viewer = RepairTestPeer::new(relay, cert)
    let tr = repair_test_track
    ignore(
      relay.register_publisher(up.pc.peer_id, tr, 3UL, kind=Video).unwrap(),
    )
    if state == "local" {
      ignore(relay.on_object_chunk(up.pc.peer_id, repair_test_chunk(), 40UL))
    }
    let waiting : Array[(FetchReply, Int64) -> Unit] = []
    viewer.request(relay, [up, viewer], 68UL, on_sibling_fetch=(_, deliver) => {
      waiting.push(deliver)
      true
    })
    assert_eq(up.pc.upstream_fetches.length(), 0)
    if state == "local" {
      assert_true(waiting.is_empty())
      viewer.verify_reply(68UL)
      continue
    }
    assert_eq(waiting.length(), 1)
    let peer = viewer.pc.peer_id
    if state == "cancelled" || state == "rejoined" {
      assert_true(relay.unsubscribe(peer, 2UL))
      if state == "rejoined" {
        assert_true(relay.subscribe(peer, 8UL, tr) is Ok(..))
      }
    }
    ignore(relay.on_object_chunk(up.pc.peer_id, repair_test_chunk(), 60UL))
    let response = fetch_test_query().read_cache(relay, peer, 65UL)
    assert_true(response is Cached(objects=1, ..))
    waiting[0](response, if state == "expired" { 550_000L } else { 65_000L })
    if state == "sibling" {
      viewer.verify_reply(68UL)
    } else {
      assert_eq(viewer.sess.buffered(3UL), 0UL)
      assert_true(viewer.sess.buffered(4UL) > 0UL)
    }
  }
}

///|
async test "invalid or interrupted owner replies cannot deliver partial bytes or retain credit" {
  let rt = fetch_test_worker(b'\x00')
  let peer = rt.relay.add_peer().unwrap()
  let q = fetch_test_query()
  let slot = b'\x01'
  for
    state in [
      "wrong-id", "truncated", "too-large", "trailing-control", "cancel",
    ] {
    let mut request_read = false
    @async.with_task_group(group => {
      let srv = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
      rt.register_sibling_loop(slot, srv.addr.to_string())
      group.spawn_bg(no_wait=true, () => {
        srv.run_forever(
          (tcp, _) => {
            ignore(
              @cascade.perform_loop_server_handshake(
                tcp,
                slot,
                effective_l2_secret(rt.cfg)[:],
              ),
            )
            let (hdr, _, _) = @cascade.read_loop_frame(tcp)
            ignore(read_sibling_fetch_control(tcp, hdr.track_slot))
            request_read = true
            if state == "cancel" {
              // Cancel only after the owner's handshake and request are
              // complete. A timer can fire before either on a busy runner.
              assert_eq(rt.sibling_fetches.outbound, 1)
              group.return_immediately(())
              return
            }
            let buf = Buffer()
            @wire.encode_fetch_header(
              buf,
              if state == "wrong-id" {
                4UL
              } else {
                q.request_id
              },
            )
            let data = buf.to_bytes()
            let control = @wire.encode_control_msg(
                RequestOk(params=[], track_properties=[]),
              ) +
              (if state == "trailing-control" { b"\x00" } else { b"" })
            let announced = match state {
              "truncated" => data.length() + 1
              "too-large" => max_sibling_fetch_bytes + 1
              _ => data.length()
            }
            let reply = {
              ..hdr,
              track_slot: control.length().reinterpret_as_uint(),
              group_id: announced.to_uint64(),
            }
            tcp.write(
              @cascade.encode_loop_frame(reply, b""[:], b""[:]) + control + data,
            )
          },
          allow_failure=false,
        )
      })
      let response = rt.fetch_from_siblings(peer, q, [slot])
      assert_not_eq(state, "cancel")
      assert_true(
        response is Refused(code, _) && code == @wire.req_err_unavailable,
      )
    })
    assert_true(request_read, msg=state)
    assert_eq(rt.sibling_fetches.outbound, 0)
    assert_true(rt.sibling_fetches.per_peer.is_empty())
  }
}
