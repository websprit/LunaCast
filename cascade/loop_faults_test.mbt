///|
async fn with_loop_pair(f : async (@socket.Tcp, @socket.Tcp) -> Unit) -> Unit {
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  let sender = @socket.Tcp::connect(listener.addr)
  defer sender.close()
  let (receiver, _) = listener.accept()
  defer receiver.close()
  f(sender, receiver)
}

///|
async test "short loop frames identify the interrupted section" {
  let frame = @cascade.encode_loop_frame(
    loop_test_header(0),
    b"props"[:],
    b"media"[:],
  )
  for (len, section) in [(31, "LoopHeader"), (34, "props"), (39, "payload")] {
    with_loop_pair((sender, receiver) => {
      sender.write(frame[:len].to_owned())
      sender.close()
      ignore(@cascade.read_loop_frame(receiver)) catch {
        @cascade.IoClosed(why) => {
          assert_true(why.contains(section))
          return
        }
        e => raise e
      }
      fail("short frame accepted")
    })
  }
}

///|
async fn expect_handshake_failure(
  f : async () -> Byte,
  reason : String,
) -> Unit {
  ignore(f()) catch {
    @cascade.HandshakeFailed(why) => {
      assert_true(why.contains(reason), msg=why)
      return
    }
    e => raise e
  }
  fail("expected handshake failure")
}

///|
async test "loop peers report configuration and unexpected handshaking frames separately" {
  let key = Bytes::make(32, 7)
  let placeholder = @cascade.encode_loop_frame(
    loop_test_header(0),
    b""[:],
    b"data"[:],
  )
  with_loop_pair((a, b) => {
    expect_handshake_failure(
      () => @cascade.perform_loop_client_handshake(a, 0, b"short"[:]),
      "16 bytes",
    )
    expect_handshake_failure(
      () => @cascade.perform_loop_server_handshake(b, 1, b"short"[:]),
      "16 bytes",
    )
    b.write(placeholder)
    expect_handshake_failure(
      () => @cascade.perform_loop_client_handshake(a, 0, key[:]),
      "malformed AuthChallenge",
    )
    a.write(placeholder)
    expect_handshake_failure(
      () => @cascade.perform_loop_server_handshake(b, 1, key[:]),
      "unexpected AuthResponse",
    )
    expect_handshake_failure(
      () => @cascade.perform_loop_server_handshake(b, 1, key[:], timeout_ms=15),
      "reading AuthResponse",
    )
  })
  with_loop_pair((a, b) => {
    let challenge = @cascade.encode_loop_frame(
      { ..loop_test_header(0), op: @cascade.loop_op_auth_challenge, },
      b""[:],
      Bytes::make(32, 1)[:],
    )
    b.write(challenge + placeholder)
    expect_handshake_failure(
      () => @cascade.perform_loop_client_handshake(a, 0, key[:]),
      "malformed AuthAccept",
    )
  })
}

///|
test "loop reassembly evicts only the oldest unfinished object at the 1024 entry cap" {
  let rx = @cascade.LoopRxStreamTracker::new()
  let tid = @relay.TrackId::invalid()
  let flags = @cascade.loop_flag_first_piece | @cascade.loop_flag_large_total
  for i in 1..<=1025 {
    let hdr = loop_test_header(flags, slot=i.reinterpret_as_uint())
    ignore(rx.decode_to_fast_object(tid, hdr, b"\x00\x00\x00\x02", b"x", 10UL))
  }
  let finish = loop_test_header(@cascade.loop_flag_last_piece)
  let gone = (Some(rx.decode_to_fast_object(tid, finish, b"", b"y", 11UL)) catch {
      _ => None
    })
    is None
  assert_true(gone)
  for slot in [2U, 1025U] {
    let last = rx.decode_to_fast_object(
      tid,
      { ..finish, track_slot: slot, },
      b"",
      b"y",
      11UL,
    )
    assert_eq(last.offset, 1)
    assert_true(last.is_last_piece())
  }
}
