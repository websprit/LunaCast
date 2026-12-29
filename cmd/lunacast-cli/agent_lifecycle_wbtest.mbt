///|
async test "agent-stdio CLI dispatch separates command headers and encrypted audio payloads" {
  with_fixture_passphrase(flags => {
    with_cli_relay((common, _, rt) => {
      let args = ["agent-stdio", ..common, ..flags, "--media-kind=audio"]
      let opts = cli_options(args[1:].to_owned())
      let tx = AgentHost::new()
      defer tx.close()
      let rx = AgentHost::new()
      defer rx.close()
      @async.with_task_group(group => {
        let writer = group.spawn(() => {
          run_cli(args[:], stdin=tx.input, stdout=tx.output)
        })
        let reader = group.spawn(() => {
          run_cli(args[:], stdin=rx.input, stdout=rx.output)
        })
        tx.ready(opts)
        rx.ready(opts)
        ignore(bind_agent_track(rt, tx, rx, "audio", 1, "audio"))
        let frame = b"\x00\xffchunk\n"
        for i in [1, 2] {
          ignore(
            tx.command(
              "send_object",
              fields={
                "alias": Json::number(1),
                "group_id": Json::number(i.to_double()),
                "timestamp_us": Json::number(10_000.0 * i.to_double()),
              },
              payload=frame,
            ),
          )
          let (head, body) = rx.receive("rx_object")
          assert_eq(body, frame)
          assert_eq(json_get_i64(head, "group_id", 0L), i.to_int64())
        }
        ignore(rx.command("close"))
        ignore(tx.command("close"))
        assert_eq(reader.wait(), 0)
        assert_eq(writer.wait(), 0)
      })
    })
  })
}

///|
async test "agent-stdio compacts consumed frames without losing the next partial header" {
  with_cli_relay((common, _, _) => {
    let host = AgentHost::new()
    defer host.close()
    let opts = cli_options(common)
    @async.with_task_group(group => {
      let runner = group.spawn(() => host.serve(opts))
      host.ready(opts)
      let head = b"{\"op\":\"unsupported\"}"
      let first = Buffer()
      write_u32_be_buf(first, 65_536)
      write_u32_be_buf(first, head.length())
      first.write_bytesview(head[:])
      first.write_bytesview(Bytes::make(65_536 - 4 - head.length(), 0)[:])
      first.write_bytesview(b"\x00\x00"[:])
      host.send.write(first.to_bytes())
      let (ack, _) = host.receive("ack")
      assert_eq(json_get_str(ack, "error"), "unknown op: unsupported")
      assert_eq(json_get_i64(ack, "seq", -1L), 0L)
      let finish = b"{\"op\":\"close\",\"seq\":7}"
      let last = Buffer()
      write_u32_be_buf(last, 4 + finish.length())
      write_u32_be_buf(last, finish.length())
      last.write_bytesview(finish[:])
      host.send.write(last.to_bytes()[2:].to_owned())
      let (closed, _) = host.receive("ack")
      assert_eq(json_get_i64(closed, "seq", -1L), 7L)
      runner.wait()
    })
  })
}

///|
test "capture accounts for property bytes and rejects sequence gaps beyond its retained budget" {
  let large = Bytes::make(8 * 1024 * 1024, 0)
  let obj = capture_object(2UL, payload=large, properties=b"x")
  let ordinary = SubscriptionOrder::new()
  assert_eq(ordinary.take([obj], remaining=Some(3)).length(), 1)
  let sequence = SubscriptionOrder::new(sequence=true)
  ignore(sequence.take([obj], remaining=Some(3))) catch {
    Failure::Failure(why) => {
      assert_true(why.contains("missing data group 1"))
      assert_true(sequence.pending.is_empty())
      return
    }
    e => raise e
  }
  fail("gap exceeded the byte limit")
}
