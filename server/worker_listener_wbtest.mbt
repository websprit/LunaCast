///|
async test "failed worker socket registration never signals ready and releases the loop listener for restart" {
  let cfg = loopback_worker_config().with_overrides(mesh_listen_udp="")
  // Missing per-boot credentials reject registration before a kernel call
  // on every platform, including Linux runners with eBPF privileges.
  let broken = WorkerRuntime::new({
    ..cfg,
    role: Worker,
    dispatch: Ebpf,
    ebpf_sock_name: "lunacast-test-supervisor",
    local_l2_secret: b"",
  })
  let mut announced = false
  let error = try {
    @async.with_timeout(5000, () => broken.run(on_ready=_ => announced = true))
    None
  } catch {
    Failure::Failure(message) => Some(message)
    other => raise other
  }
  guard error is Some(message) else {
    fail("expected failed socket registration")
  }
  assert_true(message.contains("failed to register SO_REUSEPORT socket"))
  assert_false(announced)
  assert_true(broken.is_draining())
  let address = broken.room_sync_origin
  assert_false(address.is_empty())
  let replacement = WorkerRuntime::new(
    cfg.with_overrides(loop_listen_tcp=address),
  )
  with_loopback_worker(replacement, (ready, _) => {
    assert_true(
      @driver.addr_eq(ready.loop_addr, @socket.Addr::parse(address[:])),
    )
    assert_false(replacement.is_draining())
  })
}

///|
async test "bulk worker reports both live endpoints to the supervisor and isolates its WS listener" {
  let ctrl = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer ctrl.close()
  let reservation = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  let address = reservation.addr.to_string()
  let cfg = lifecycle_config().with_overrides(
    admin_http="",
    server_mode=Sfu,
    auto_room_catalog=false,
    supervisor_ctrl_tcp=ctrl.addr.to_string(),
    high_throughput=true,
    ws_listen_tcp=address,
    allowed_origins=["https://watch.test"],
    require_origin=true,
    drain_grace_ms=10,
  )
  let rt = WorkerRuntime::new(cfg)
  reservation.close()
  let dir = new_mirror_ctx().dir
  @async.with_timeout(10000, () => {
    @async.with_task_group(group => {
      let mut ready : WorkerReadyInfo? = None
      group.spawn_bg(no_wait=true, () => {
        rt.run(on_ready=i => ready = Some(i), shared_dir=dir)
      })
      let (tcp, _) = ctrl.accept()
      defer tcp.close()
      assert_eq(
        @cascade.perform_loop_server_handshake(
          tcp,
          b'\xff',
          effective_l2_secret(cfg)[:],
        ),
        cfg.worker_slot,
      )
      let (header, _, body) = @cascade.read_loop_frame(tcp)
      assert_eq(header.op, @cascade.loop_op_worker_ready)
      let info = ready.unwrap()
      assert_eq(
        @cluster.decode_utf8_strict(body[:]),
        "\{info.quic_addr}|\{info.loop_addr}",
      )
      assert_true(info.admin_addr is None)
      let base = "http://" + address
      let origin = "https://watch.test"
      let headers = Map([(@http.CaseInsensitiveString("Origin"), origin)])
      for
        (meth, code) in [
          (@http.Get, 200),
          (@http.Head, 200),
          (@http.Options, 204),
          (@http.Post, 405),
        ] {
        let (res, data) = @http.request(
          base + "/certificate.sha256?v=2",
          meth,
          headers,
          b"",
        )
        assert_eq(res.code, code)
        if meth is Get {
          assert_eq(data.text(), info.cert_sha256_hex)
          assert_eq(
            res.headers.get(@http.CaseInsensitiveString("cache-control")),
            Some("no-store"),
          )
          assert_eq(
            res.headers.get(
              @http.CaseInsensitiveString("access-control-allow-origin"),
            ),
            Some(origin),
          )
        } else {
          assert_true(data.binary().is_empty())
        }
      }
      assert_eq(@http.get(base + "/metrics").0.code, 404)
      let ws = @websocket.Conn::connect("ws://\{address}/ws", headers~)
      defer ws.close()
      let setup = ws.recv().read_all().binary()
      assert_true(
        decode_qmux_frame(setup[:]) is Some(StreamData(stream_id=3UL, ..)),
      )
      let moqt = @session.MoqtSession::new(Client, transport=WebTransport)
      ws.send_binary(
        encode_qmux_frame(
          StreamData(stream_id=2UL, fin=false, data=moqt.build_setup()),
        )[:],
      )
      while !rt.directory_ready ||
            !rt.ws_peers.values().any(p => p.moqt.state() == Established) {
        @async.sleep(2)
      }
      let peer = rt.ws_peers.values().to_array()[0]
      // Keep the reader inside the lifetime of the socket. Closing the
      // underlying TCP handle cannot reliably wake a pending Windows read.
      let mut reader_exited = false
      @async.with_task_group(readers => {
        readers.spawn_bg(no_wait=true, () => {
          defer {
            reader_exited = true
          }
          while !@async.is_being_cancelled() {
            ignore(ws.recv().read_all())
          }
        })
        while peer.delivery.last_pong_us is None {
          @async.sleep(5)
        }
        assert_true(peer.delivery.confirmed > 0L)
        assert_eq(rt.ws_peers.length(), 1)
        readers.return_immediately(())
      })
      assert_true(reader_exited)
      ws.send_close()
      while !rt.ws_peers.is_empty() {
        @async.sleep(2)
      }
    })
  })
  assert_true(rt.is_draining())
  guard dir.get_node(cfg.node_id, now_ms=0UL) is Some(record) else {
    fail("lost directory registration")
  }
  assert_true(record.status is Draining)
}

///|
async test "dedicated TLS listener serves the worker fingerprint and drains after stop" {
  let tmp = @fs.tmpdir(prefix="lunacast-wss-worker-")
  defer @fs.rmdir(tmp, recursive=true)
  let (crt, key) = @driver.generate_self_signed_tls_pem(host="localhost")
  let pem = tmp + "/cert.pem"
  @fs.write_file(pem, crt)
  @fs.write_file(tmp + "/key.pem", key)
  let reservation = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  let address = reservation.addr
  let cfg = lifecycle_config().with_overrides(
    ws_listen_tcp=address.to_string(),
    tls_cert_file=pem,
    tls_key_file=tmp + "/key.pem",
    drain_grace_ms=10,
    dispatch=Ebpf,
    ebpf_fallback_pure=true,
  )
  let rt = WorkerRuntime::new(cfg)
  reservation.close()
  @async.with_timeout(15000, () => {
    @async.with_task_group(group => {
      let mut ready : WorkerReadyInfo? = None
      let worker = group.spawn(() => rt.run(on_ready=i => ready = Some(i)))
      while ready is None {
        @async.sleep(2)
      }
      let tcp = @socket.Tcp::connect(address)
      defer tcp.close()
      let client = @tls.Tls::client(
        tcp,
        host="localhost",
        trust=CustomPemFile(pem),
      )
      defer client.close()
      client.write(
        b"GET /certificate.sha256 HTTP/1.1\r\nHost: localhost\r\n\r\n",
      )
      guard tls_read_http1_head_bounded(client) is HeadOk(head, leftover) else {
        fail("missing TLS response")
      }
      assert_true(head.has_prefix("HTTP/1.1 200 "))
      let rx = { conn: client, leftover, off: 0, }
      let expected = @cluster.string_to_utf8_bytes(
        ready.unwrap().cert_sha256_hex,
      )
      assert_eq(rx.read_exact(expected.length()), Some(expected))
      assert_true(rt.ws_peers.is_empty())
      rt.stop()
      worker.wait()
      assert_true(rt.is_draining())
    })
  })
}
