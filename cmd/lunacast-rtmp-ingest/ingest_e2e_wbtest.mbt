///|
test "ingest flags accept both value forms and enforce listener and counter bounds" {
  let addr = "--relay-addr=127.0.0.1:4433"
  guard parse_ingest_opts(
      [
        "--relay-addr", "127.0.0.1:4433", "--rtmp-listen", "[::1]:0", "--relay-sni",
        "localhost", "--ca-cert", "server.der", "--token-file", "token", "--token-env",
        "DEV_TOKEN", "--max-conns-per-ip", "1024", "--max-sessions=4", "--quic-cc=bbr",
      ][:],
    )
    is Ok(opts) else {
    fail("valid ingest flags rejected")
  }
  assert_eq(opts.max_sessions, 4)
  assert_eq(opts.max_conns_per_ip, 1024)
  assert_eq(opts.ca_cert, "server.der")
  assert_eq(opts.token_env, "DEV_TOKEN")
  assert_eq(opts.token_file, "token")
  assert_true(opts.quic_cc is Bbr)
  assert_eq(opts.relay_sni, "localhost")
  assert_true(ingest_help().contains("--rtmp-listen"))
  for
    missing in [
      "--rtmp-listen", "--tls-cert-file", "--tls-key-file", "--relay-addr", "--relay-sni",
      "--ca-cert", "--quic-cc", "--token-file", "--token-env", "--max-conns-per-ip",
      "--max-sessions",
    ] {
    assert_true(parse_ingest_opts([addr, missing][:]) is Err(_))
  }
  for
    bad in [
      "stray", "--unsupported", "--max-conns-per-ip=0", "--max-conns-per-ip=1025",
      "--max-sessions=bad", "--max-sessions=", "--max-sessions=1000001",
    ] {
    assert_true(parse_ingest_opts([addr, bad][:]) is Err(_))
  }
  assert_true(parse_ingest_opts([][:]) is Err(_))
  assert_eq(extract_peer_ip("[::1]:1935"), "::1")
  assert_eq(extract_peer_ip("127.0.0.1:1234"), "127.0.0.1")
  assert_eq(extract_peer_ip("localhost"), "localhost")
  assert_eq(token_fingerprint(""), "none")
  let token = "private-test-token"
  let rendered = token_fingerprint(token)
  assert_false(rendered.contains(token))
  assert_true(rendered.has_prefix("sha256:"))
  assert_eq(rendered.length(), 15)
}

///|
fn rtmp_command(values : Array[@rtmp.Amf0Value], stream~ : Int32 = 0) -> Bytes {
  let msg = @rtmp.encode_amf0_values(values)
  @rtmp.encode_rtmp_chunks(
    3,
    @rtmp.rtmp_msg_command_amf0,
    0U,
    stream,
    msg[:],
    chunk_size=128,
  )
}

///|
async fn publisher_start(tcp : @socket.Tcp) -> Unit {
  let hello = @rtmp.build_rtmp_c0_c1()
  tcp.write(hello[:7])
  tcp.write(hello[7:])
  let reply = tcp.read_exactly(3073)
  assert_eq(reply[0], @rtmp.rtmp_version)
  assert_eq(reply[1537:].to_owned(), hello[1:].to_owned())
  tcp.write(reply[1:1537])
  tcp.write(
    rtmp_command([Str("connect"), Number(1.0), Obj(Map([("app", Str("live"))]))]),
  )
  let control = @rtmp.build_window_ack_size(2500000) +
    @rtmp.build_set_peer_bandwidth(2500000) +
    @rtmp.build_set_chunk_size(4096) +
    @rtmp.build_stream_begin(0) +
    @rtmp.build_connect_result(1.0)
  assert_eq(tcp.read_exactly(control.length()), control)
  tcp.write(
    rtmp_command([Str("releaseStream"), Number(2.0), Null, Str("camera")]),
  )
  tcp.write(rtmp_command([Str("createStream"), Number(3.0), Null]))
  let created = @rtmp.build_simple_result(2.0) +
    @rtmp.build_create_stream_result(3.0, 1)
  assert_eq(tcp.read_exactly(created.length()), created)
  tcp.write(
    rtmp_command(
      [Str("publish"), Number(0.0), Null, Str("camera"), Str("live")],
      stream=1,
    ),
  )
  let start = @rtmp.build_stream_begin(1) +
    @rtmp.build_on_status_publish_start(1)
  assert_eq(tcp.read_exactly(start.length()), start)
}

///|
async fn verify_ingested_tracks(
  tcp : @socket.Tcp,
  info : @server.WorkerReadyInfo,
) -> Unit {
  let viewer = @client.MoqtClient::connect(
    @client.MoqtClientConfig::new(
      info.quic_addr.to_string(),
      server_name="localhost",
      trusted_cert_ders=[info.cert_der],
    ),
  )
  defer viewer.close()
  assert_true(viewer.wait_established())
  for name in [b"video", b"audio", b"catalog"] {
    assert_true(
      viewer.subscribe_track({
        track_ns: { parts: [b"live", b"camera"], },
        name,
      }),
    )
  }
  for _ in 0..<150 {
    if viewer.sub_ok_count() == 3 {
      break
    }
    viewer.pump_once(wait_ms=5)
  }
  assert_eq(viewer.sub_ok_count(), 3)
  let avcc = b"\x17\x00\x00\x00\x00\x01\x64\x00\x1f\xff\xe1\x00\x04\x67\x64\x00\x1f\x01\x00\x03\x68\xee\x3c"
  let idr = b"\x17\x01\x00\x00\x00\x00\x00\x00\x03\x65\x88\x84"
  let delta = b"\x27\x01\x00\x00\x00\x00\x00\x00\x02\x41\x01"
  let packets = Buffer()
  for
    (kind, ts, payload) in [
      (@rtmp.rtmp_msg_video, 0U, avcc),
      (@rtmp.rtmp_msg_video, 40U, idr),
      (@rtmp.rtmp_msg_video, 80U, delta),
      (@rtmp.rtmp_msg_audio, 0U, b"\xaf\x00\x11\x90"),
      (@rtmp.rtmp_msg_audio, 81U, b"\xaf\x01\x21\x10\x04"),
    ] {
    let chunk = @rtmp.encode_rtmp_chunks(
      if kind == @rtmp.rtmp_msg_video {
        6
      } else {
        4
      },
      kind,
      ts,
      1,
      payload[:],
      chunk_size=128,
    )
    packets.write_bytesview(chunk[:])
  }
  tcp.write(packets.to_bytes())
  let mut key_seen = false
  let mut delta_seen = false
  let mut audio_seen = false
  let mut catalog_seen = false
  for _ in 0..<250 {
    viewer.pump_once(wait_ms=6)
    for obj in viewer.take_received_objects() {
      let track = obj.track.unwrap()
      if track.name == b"video" {
        let meta = @loc.parse_loc_properties(obj.properties[:])
        if obj.object_id == 0UL {
          assert_true(meta.is_independent())
          assert_eq(meta.timestamp, 40000UL)
          assert_eq(
            obj.payload,
            b"\x00\x00\x00\x01\x67\x64\x00\x1f\x00\x00\x00\x01\x68\xee\x3c\x00\x00\x00\x01\x65\x88\x84",
          )
          key_seen = true
        } else {
          assert_eq(obj.object_id, 1UL)
          assert_eq(meta.timestamp, 80000UL)
          assert_eq(obj.payload, b"\x00\x00\x00\x01\x41\x01")
          delta_seen = true
        }
      } else if track.name == b"audio" {
        assert_eq(obj.payload, b"\x21\x10\x04")
        let config = @loc.extract_loc_configs(obj.properties[:])
        assert_eq(config.audio_config.to_owned(), b"\x11\x90")
        audio_seen = true
      } else if track.name == b"catalog" {
        guard @msf.decode_catalog_bytes(obj.payload[:]) is Independent(catalog) else {
          fail("independent catalog expected")
        }
        if catalog.tracks().length() == 2 {
          assert_eq(catalog.tracks().map(t => t.name()), ["video", "audio"])
          catalog_seen = true
        }
      }
    }
    if key_seen && delta_seen && audio_seen && catalog_seen {
      break
    }
  }
  assert_true(key_seen, msg="missing AVC random access unit")
  assert_true(delta_seen, msg="missing delta frame")
  assert_true(audio_seen, msg="missing audio")
  assert_true(catalog_seen, msg="missing two-track catalog")
  viewer.close_graceful()
}

///|
async test "RTMP ingest handles a bad version then publishes H.264, AAC and an updated catalog to QUIC" {
  let dir = @fs.tmpdir(prefix="lunacast-ingest-")
  defer @fs.rmdir(dir, recursive=true)
  let rt = @server.WorkerRuntime::new(
    @server.LunaCastConfig::default().with_overrides(
      listen_udp="127.0.0.1:0",
      allow_unauthenticated=true,
      server_mode=Relay,
    ),
  )
  @async.with_timeout(15000, () => {
    @async.with_task_group(group => {
      let mut ready : @server.WorkerReadyInfo? = None
      group.spawn_bg(no_wait=true, () => rt.run(on_ready=i => ready = Some(i)))
      while ready is None {
        @async.sleep(1)
      }
      let info = ready.unwrap()
      @fs.write_file(dir + "/relay.der", info.cert_der)
      @fs.write_file(dir + "/token", b"\n")
      guard parse_ingest_opts(
          [
            "--rtmp-listen=127.0.0.1:0",
            "--relay-addr=\{info.quic_addr}",
            "--ca-cert=\{dir}/relay.der",
            "--relay-sni=localhost",
            "--token-file=\{dir}/token",
            "--max-sessions=2",
          ][:],
        )
        is Ok(opts) else {
        fail("bad loopback config")
      }
      let mut bound : @socket.Addr? = None
      let server = group.spawn(() => {
        run_ingest_server(opts, on_ready=a => bound = Some(a))
      })
      while bound is None {
        @async.sleep(1)
      }
      let addr = bound.unwrap()
      let invalid = @socket.Tcp::connect(addr)
      invalid.write(Bytes::make(1537, b'\x00'))
      assert_true(read_exact_bytes(invalid, 1) is None)
      invalid.close()
      let publisher = @socket.Tcp::connect(addr)
      defer publisher.close()
      publisher_start(publisher)
      verify_ingested_tracks(publisher, info)
      // A second publish on the same socket must close the original
      // session without creating a second set of QUIC publications.
      publisher.write(
        rtmp_command(
          [Str("publish"), Number(0.0), Null, Str("duplicate")],
          stream=1,
        ),
      )
      assert_true(read_exact_bytes(publisher, 1) is None)
      server.wait()
    })
  })
}

///|
async test "RTMP per-IP limit blocks excess handshakes and releases the slot after rejected publish" {
  guard parse_ingest_opts(
      [
        "--relay-addr=127.0.0.1:9", "--rtmp-listen=127.0.0.1:0", "--max-conns-per-ip=1",
        "--max-sessions=3", "--allow-insecure-rtmp=false", "--insecure-dev-cert=true",
        "--token-env=LUNACAST_INGEST_ABSENT_FIXTURE",
      ][:],
    )
    is Ok(opts) else {
    fail("configuration rejected")
  }
  assert_true(opts.insecure_dev_cert)
  assert_false(opts.allow_insecure_rtmp)
  @async.with_timeout(8000, () => {
    @async.with_task_group(group => {
      let mut bound : @socket.Addr? = None
      let server = group.spawn(() => {
        run_ingest_server(opts, on_ready=a => bound = Some(a))
      })
      while bound is None {
        @async.sleep(1)
      }
      let addr = bound.unwrap()
      let first = @socket.Tcp::connect(addr)
      defer first.close()
      first.write(@rtmp.build_rtmp_c0_c1())
      let challenge = first.read_exactly(3073)
      let excess = @socket.Tcp::connect(addr)
      assert_true(read_exact_bytes(excess, 1) is None)
      excess.close()
      first.write(challenge[1:1537])
      let bad = @rtmp.encode_rtmp_chunks(
        3,
        @rtmp.rtmp_msg_command_amf0,
        0U,
        0,
        b"\xff"[:],
      )
      first.write(
        bad +
        rtmp_command([Null, Null]) +
        rtmp_command([Str("publish"), Number(1.0), Null, Str("../private")]),
      )
      assert_true(read_exact_bytes(first, 1) is None)
      let second = @socket.Tcp::connect(addr)
      second.write(@rtmp.build_rtmp_c0_c1())
      let response = second.read_exactly(3073)
      second.write(response[1:1537])
      second.write(@rtmp.build_set_chunk_size(0))
      assert_true(read_exact_bytes(second, 1) is None)
      second.close()
      let incomplete = @socket.Tcp::connect(addr)
      incomplete.write(b"\x03\x00")
      incomplete.close()
      server.wait()
    })
  })
}

///|
async test "RTMPS terminates TLS before accepting an RTMP handshake" {
  let dir = @fs.tmpdir(prefix="lunacast-rtmps-")
  defer @fs.rmdir(dir, recursive=true)
  let (cert, key) = @driver.generate_self_signed_tls_pem(host="localhost")
  @fs.write_file(dir + "/cert.pem", cert)
  @fs.write_file(dir + "/key.pem", key)
  guard parse_ingest_opts(
      [
        "--relay-addr=127.0.0.1:9",
        "--rtmp-listen=127.0.0.1:0",
        "--tls-cert-file",
        "\{dir}/cert.pem",
        "--tls-key-file",
        "\{dir}/key.pem",
        "--max-sessions=2",
        "--insecure-dev-cert",
      ][:],
    )
    is Ok(opts) else {
    fail("valid TLS options rejected")
  }
  @async.with_timeout(12000, () => {
    @async.with_task_group(group => {
      let mut bound : @socket.Addr? = None
      let server = group.spawn(() => {
        run_ingest_server(opts, on_ready=a => bound = Some(a))
      })
      while bound is None {
        @async.sleep(1)
      }
      let early = @socket.Tcp::connect(bound.unwrap())
      early.close()
      let socket = @socket.Tcp::connect(bound.unwrap())
      defer socket.close()
      let tls = @async_tls.Tls::client(
        socket,
        host="localhost",
        trust=CustomPemFile(dir + "/cert.pem"),
      )
      defer tls.close()
      let hello = @rtmp.build_rtmp_c0_c1()
      tls.write(hello[:])
      let response = tls.read_exactly(3073)
      assert_eq(response[1537:].to_owned(), hello[1:].to_owned())
      tls.write(response[1:1537])
      tls.shutdown()
      server.wait()
    })
  })
}
