///|
/// Exercise the real session, writer queue and relay. Only the WebSocket
/// transport is replaced, so FIN and stream ids are checked on encoded frames.
async fn capture_qmux_object(
  size : Int32,
  fetch~ : Bool,
  late_fin_at? : Int32,
) -> Array[Int32] {
  let rt = fetch_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  let owner = rt.relay.add_peer().unwrap()
  let track = repair_test_track
  ignore(rt.relay.register_publisher(owner, track, 3UL, kind=Video).unwrap())
  let payload = Bytes::makei(size, i => (i % 251).to_byte())
  let chunk = { ..repair_test_chunk(), payload_len: size, data: payload[:], }
  let publish = fn() {
    rt.relay.on_subgroup_header(owner, {
      has_properties: true,
      subgroup_id_mode: Explicit,
      end_of_group: false,
      default_priority: false,
      first_object: true,
      track_alias: chunk.track_alias,
      group_id: chunk.group_id,
      subgroup_id: chunk.subgroup_id,
      priority: chunk.priority,
    })
    let now = (ctx.clock.now_us() / 1000L).reinterpret_as_uint64()
    ignore(rt.relay.on_object_chunk(owner, chunk, now))
  }
  let finish = fn() {
    rt.relay.on_subgroup_finished(
      owner,
      chunk.track_alias,
      chunk.group_id,
      false,
      subgroup_id=chunk.subgroup_id,
    )
  }
  if fetch {
    publish()
    finish()
  }
  let input : @async.Queue[WsRxEvent] = @async.Queue(kind=Blocking(8))
  let output : @async.Queue[QmuxFrame] = @async.Queue(kind=Blocking(16))
  let feed = fn(frame : QmuxFrame) raise {
    assert_true(input.try_put(Frame(encode_qmux_frame(frame))))
  }
  let mut closed = 0
  let adapter : WsTransportAdapter = {
    recv_ev: () => input.get(),
    send_binary: bytes => {
      guard decode_qmux_frame(bytes) is Some(frame) else {
        fail("invalid outbound QMUX")
      }
      output.put(frame)
      true
    },
    send_close: (_, reason) => fail(reason),
    ping: () => true,
    close: () => closed += 1,
  }
  let client = @session.MoqtSession::new(Client, transport=WebTransport)
  feed(StreamData(stream_id=2UL, fin=false, data=client.build_setup()))
  let request = @wire.encode_control_msg(
    if fetch {
      Fetch(request_id=0UL, track~, params=repair_test_params())
    } else {
      Subscribe(request_id=0UL, track~, params=[])
    },
  )
  feed(StreamData(stream_id=0UL, fin=false, data=request))
  let sizes = []
  let got = Buffer()
  let mut answered = false
  let mut sent_end = false
  @async.with_timeout(5000, () => {
    @async.with_task_group(group => {
      let server = group.spawn(() => {
        handle_ws_qmux_session_core(rt, ctx, adapter)
      })
      let mut ended = false
      while !ended || !answered {
        guard queue_get_timeout(output, 2000) is Some(frame) else {
          fail("timed out after \{sizes.length()} QMUX slices")
        }
        match frame {
          StreamData(stream_id=3UL, ..) => ()
          StreamData(stream_id=0UL, data~, ..) => {
            guard @wire.decode_control_msg(data[:]) is Some((reply, _)) else {
              fail("invalid response")
            }
            if fetch {
              assert_true(reply is RequestOk(..))
            } else {
              assert_true(reply is SubscribeOk(..))
              publish()
              if late_fin_at is None {
                finish()
              }
            }
            answered = true
          }
          StreamData(stream_id~, data~, fin~) => {
            assert_eq(stream_id, 7UL)
            assert_false(ended)
            assert_true(data.length() <= ws_qmux_tx_slice_bytes)
            got.write_bytesview(data[:])
            sizes.push(data.length())
            if late_fin_at is Some(at) {
              if sent_end {
                assert_true(fin)
                assert_true(data.is_empty())
              } else {
                assert_false(fin)
                assert_true(got.length() <= at)
                if got.length() == at {
                  finish()
                  sent_end = true
                }
              }
            }
            ended = fin
          }
          _ => fail("expected a QMUX stream data frame")
        }
      }
      input.put(Closed)
      server.wait()
      assert_true(output.try_get() is None)
    })
  })
  assert_eq(closed, 1)
  assert_true(rt.ws_peers.is_empty())
  assert_eq(rt.relay.external_peer_count(), 1)
  let bytes = got.to_bytes()
  let (header, n) = @wire.parse_uni_stream_header(bytes[:]).unwrap()
  let received = Buffer()
  if fetch {
    assert_eq(header, FetchStream(0UL))
    @wire.FetchReader::new(0UL).feed(bytes[n:], true, ch => {
      received.write_bytesview(ch.data)
    })
  } else {
    guard header is Subgroup(h) else { fail("missing subgroup header") }
    assert_eq(h.group_id, chunk.group_id)
    @wire.SubgroupReader::new(h).feed(bytes[n:], true, ch => {
      received.write_bytesview(ch.data)
    })
  }
  assert_true(received.to_bytes() == payload)
  sizes
}

///|
/// Calibrate with a payload in the same varint range. The slice limit includes
/// MOQT headers, which differ between live delivery and cached FETCH.
async fn check_qmux_boundaries(fetch~ : Bool) -> Unit {
  let limit = ws_qmux_tx_slice_bytes
  let probe = capture_qmux_object(limit, fetch~)
  guard probe is [first, overhead] else { fail("expected a two-slice probe") }
  assert_eq(first, limit)
  assert_true(overhead > 0 && overhead < 128)
  let single = limit - overhead
  assert_eq(capture_qmux_object(single - 1, fetch~), [limit - 1])
  assert_eq(capture_qmux_object(single, fetch~), [limit])
  assert_eq(capture_qmux_object(single + 1, fetch~), [limit, 1])
  assert_eq(capture_qmux_object(single + limit, fetch~), [limit, limit])
  assert_eq(capture_qmux_object(single + limit + 1, fetch~), [limit, limit, 1])
  if !fetch {
    assert_eq(capture_qmux_object(single + 1, fetch~, late_fin_at=limit + 1), [
      limit, 1, 0,
    ])
  }
}

///|
async test "QMUX live subgroup slices retain stream id and send a single inline or late FIN" {
  check_qmux_boundaries(fetch=false)
}

///|
async test "QMUX cached FETCH splits at the exact wire limit with FIN only on the last slice" {
  check_qmux_boundaries(fetch=true)
}
