///|
/// Replay the public LC_QUIC_V1 event ordering after the FFI has copied
/// borrowed bytes. A detached listener cannot perform native sends.
test "plugin batches each peer once and forgets late events after close" {
  let plugin : Plugin = { raw: 0UL, peers: {}, bbr: true, max_connections: 1, }
  let ready = []
  let enqueue = fn(kind, conn, sid, code, bytes) raise {
    plugin.enqueue_event(ready, kind, conn, sid, code, bytes)
  }
  assert_false(enqueue(1, 4UL, 0UL, 0UL, b"unsupported"))
  assert_true(ready.is_empty())
  assert_true(enqueue(1, 4UL, 0UL, 0UL, b"h3"))
  assert_false(enqueue(1, 5UL, 0UL, 0UL, b"moqt-23"))
  assert_true(enqueue(2, 4UL, 6UL, 0UL, b"start"))
  assert_true(enqueue(2, 4UL, 6UL, 1UL, b"end"))
  assert_true(enqueue(5, 4UL, 0UL, 0UL, b"ping"))
  assert_eq(ready.length(), 1)
  let peer = ready[0]
  assert_eq(peer.cid, 4UL.to_be_bytes())
  assert_eq(peer.alpn(), Some("h3"))
  assert_eq(peer.max_server_bidi(), 64UL)
  assert_eq(peer.open_uni(), 3UL)
  assert_eq(peer.open_uni(), 7UL)
  let events = []
  let stamps = []
  assert_true(
    notify_ready_peers(ready, 500L, (p, now) => {
      stamps.push(now)
      p.drain_events_into(events)
    }),
  )
  assert_eq(stamps, [500L])
  assert_true(
    events
    is [
      Connected,
      Readable(6UL, b"start", false),
      Readable(6UL, b"end", true),
      Datagram(b"ping"),
    ],
  )
  ready.clear()
  assert_true(enqueue(3, 4UL, 6UL, 42UL, b""))
  assert_true(enqueue(4, 4UL, 8UL, 43UL, b""))
  assert_true(enqueue(6, 4UL, 0UL, 44UL, b""))
  assert_true(enqueue(2, 4UL, 6UL, 1UL, b"late"))
  assert_eq(ready.length(), 1)
  assert_true(plugin.peers.is_empty())
  assert_true(
    peer.take_events() is [Reset(6UL, 42UL), Stopped(8UL, 43UL), Closed(44UL)],
  )
  assert_false(peer.is_active())
  assert_eq(peer.buffered(6UL), 0UL)
  assert_true(peer.take_events().is_empty())
  assert_false(peer.send_datagram(b"late"))
  assert_eq(peer.probe_activity(1000L), None)
  assert_true(peer.keepalive(1000L))
  let sample = peer.sample()
  assert_true(sample.bbr)
  assert_eq(sample.rtt_us, 0L)
  assert_eq(sample.pto_count, 0)
  assert_eq(sample.in_flight_bytes, 0L)
  peer.reset(6UL, 0UL)
  peer.stop(6UL, 0UL)
  peer.write(8UL, b"late", fin=true)
  assert_false(peer.is_active())
  ready.clear()
  assert_false(notify_ready_peers(ready, 600L, (_, _) => ()))
  assert_true(enqueue(1, 5UL, 0UL, 0UL, b"moqt-23"))
  let next = ready[0]
  assert_true(notify_ready_peers(ready, 700L, (_, _) => ()))
  assert_true(next.take_events().is_empty())
  assert_eq(next.alpn(), Some("moqt-23"))
  assert_false(plugin.reload(generate_ephemeral_cert()))
}

///|
async test "foreign engine discovery returns an explicit startup error or shuts down a bound listener" {
  let cert = generate_ephemeral_cert()
  let cases : Array[(QuicEngine, QuicCongestion?, String)] = [
    (MsQuic, None, "127.0.0.1:0"),
    (Quiche, Some(NewReno), "[::1]:0"),
    (PicoQuic, Some(Bbr), "127.0.0.1:0"),
  ]
  for (engine, congestion, bind_addr) in cases {
    let cfg = QuicServerConfig::default(bind_addr~)
    let mut bound = false
    let mut done = false
    let mut stops = 0
    let error = try {
      run_server_transport(
        cfg,
        cert,
        engine~,
        congestion?,
        on_ready=addr => bound = addr.port() > 0,
        on_session=(_, _) => (),
        on_drain=(_, _, _) => done = true,
        on_shutdown=_ => stops += 1,
        should_stop=() => done,
      )
      None
    } catch {
      Failure::Failure(reason) => Some(reason)
      e => raise e
    }
    match error {
      None => {
        assert_true(bound && done)
        assert_eq(stops, 1)
      }
      Some(message) => {
        assert_false(bound)
        assert_eq(stops, 0)
        if native_io_supported {
          assert_true(
            message.has_prefix("cannot start \{engine.name()} QUIC listener:"),
          )
        } else {
          assert_true(message.contains("pure MoonBit"))
        }
      }
    }
  }
}
