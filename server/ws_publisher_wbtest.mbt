///|
/// Exercise both transport roles with two loopback QMUX adapters.
/// A direct publisher on the same adapter is the positive control.
async test "QMUX namespace owner receives an upstream SUBSCRIBE" {
  for mode in ["direct", "pull", "denied", "missing", "silent"] {
    let direct = mode == "direct"
    let negative = mode == "denied" || mode == "missing"
    let rt = fetch_test_worker(b'\x00')
    let ctx = new_mirror_ctx()
    let tr = repair_test_track
    let req_pub = @wire.encode_control_msg(
      if direct {
        Publish(request_id=0UL, track=tr, track_alias=1UL, params=[], track_properties=[])
      } else {
        PublishNamespace(request_id=0UL, prefix=tr.track_ns, params=[])
      },
    )
    let req_sub = @wire.encode_control_msg(
      Subscribe(request_id=0UL, track=tr, params=[
        { ptype: @wire.param_rendezvous_timeout, value: VarInt(900UL), },
      ]),
    )
    let q1 : @async.Queue[WsRxEvent] = @async.Queue(kind=Blocking(12))
    let q2 : @async.Queue[WsRxEvent] = @async.Queue(kind=Blocking(12))
    let mut accepted = false
    let mut pulls = 0
    let mut asked = false
    let mut code = -1
    let mut cancelled = false
    let got = Buffer()
    let src = Buffer()
    let writer = @wire.SubgroupWriter::new({
      has_properties: false,
      subgroup_id_mode: Zero,
      end_of_group: true,
      default_priority: false,
      first_object: true,
      track_alias: 1UL,
      group_id: 39UL,
      subgroup_id: 0UL,
      priority: b'\x40',
    })
    writer.write_header(src)
    writer.write_object(src, 0UL, b""[:], b"qmux-media"[:])
    let feed = fn(q : @async.Queue[WsRxEvent], f : QmuxFrame) {
      ignore(q.try_put(Frame(encode_qmux_frame(f))) catch { _ => false })
    }
    let adapter = fn(
      q : @async.Queue[WsRxEvent],
      owner : Bool,
    ) -> WsTransportAdapter {
      let client = @session.MoqtSession::new(Client, transport=WebTransport)
      feed(
        q,
        StreamData(stream_id=2UL, fin=false, data=try! client.build_setup()),
      )
      {
        recv_ev: () => q.get(),
        send_binary: buf => {
          match decode_qmux_frame(buf) {
            Some(StreamData(stream_id=3UL, ..)) => {
              if !owner {
                asked = true
              }
              feed(
                q,
                StreamData(
                  stream_id=0UL,
                  fin=false,
                  data=if owner { req_pub } else { req_sub },
                ),
              )
            }
            Some(ResetStream(stream_id=1UL, ..))
            | Some(StopSending(stream_id=1UL, ..)) if owner => cancelled = true
            Some(StreamData(stream_id=7UL, data~, ..)) if !owner =>
              got.write_bytesview(data[:])
            Some(StreamData(stream_id~, data~, ..)) if !data.is_empty() =>
              match @wire.decode_control_msg(data[:]) {
                Some((RequestOk(..), _)) if owner => accepted = true
                Some((Subscribe(..), _)) if owner => {
                  pulls += 1
                  if mode == "silent" {
                    return true
                  }
                  let response : @wire.ControlMsg = if negative {
                    RequestError(
                      error_code=if mode == "denied" {
                        @wire.req_err_unauthorized
                      } else {
                        @wire.req_err_does_not_exist
                      },
                      retry_interval_ms=0UL,
                      reason=b"",
                      details=[],
                    )
                  } else {
                    SubscribeOk(track_alias=1UL, params=[], track_properties=[])
                  }
                  feed(
                    q,
                    StreamData(
                      stream_id~,
                      fin=negative,
                      data=@wire.encode_control_msg(response),
                    ),
                  )
                }
                Some((SubscribeOk(..), _)) if !owner => code = 0
                Some((RequestError(error_code~, ..), _)) if !owner =>
                  code = error_code.to_int()
                _ => ()
              }
            _ => ()
          }
          true
        },
        send_close: (_, _) => (),
        ping: () => true,
        close: () => (),
      }
    }
    @async.with_timeout(3200, () => {
      @async.with_task_group(group => {
        group.spawn_bg(() => {
          handle_ws_qmux_session_core(rt, ctx, adapter(q1, true))
        })
        for _ in 0..<100 {
          if accepted {
            break
          }
          @async.sleep(5)
        }
        assert_true(accepted)
        group.spawn_bg(() => {
          handle_ws_qmux_session_core(rt, ctx, adapter(q2, false))
        })
        for _ in 0..<260 {
          if code >= 0 {
            break
          }
          @async.sleep(5)
        }
        assert_true(asked)
        assert_eq(pulls, if direct { 0 } else { 1 })
        if negative || mode == "silent" {
          let expected = if mode == "denied" {
            @wire.req_err_unauthorized
          } else {
            @wire.req_err_timeout
          }
          assert_eq(code, expected.to_int())
          assert_eq(got.length(), 0)
          assert_false(rt.relay.is_publisher_bound(tr))
          if mode == "silent" {
            for _ in 0..<100 {
              if cancelled {
                break
              }
              @async.sleep(5)
            }
            assert_true(cancelled)
          }
        } else {
          assert_eq(code, 0)
          feed(q1, StreamData(stream_id=6UL, fin=true, data=src.to_bytes()))
          for _ in 0..<120 {
            if got.length() >= 10 {
              break
            }
            @async.sleep(5)
          }
          let bytes = got.to_bytes()
          guard @wire.parse_uni_stream_header(bytes[:])
            is Some((Subgroup(hdr), n)) else {
            fail("missing QMUX subgroup")
          }
          assert_eq(hdr.group_id, 39UL)
          let received = Buffer()
          @wire.SubgroupReader::new(hdr).feed(bytes[n:], true, ch => {
            received.write_bytesview(ch.data)
          })
          assert_eq(received.to_bytes(), b"qmux-media")
          feed(q2, ResetStream(stream_id=0UL, code=@wire.reset_cancelled))
          if !direct {
            for _ in 0..<100 {
              if cancelled {
                break
              }
              @async.sleep(5)
            }
            assert_true(cancelled)
            assert_false(rt.relay.is_publisher_bound(tr))
          }
        }
        feed(q2, ResetStream(stream_id=2UL, code=@wire.reset_cancelled))
        feed(q1, ResetStream(stream_id=2UL, code=@wire.reset_cancelled))
      })
    })
    assert_true(rt.ws_peers.is_empty())
  }
}
