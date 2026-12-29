///|
async test "ingest CLI reports usage, bad options and missing certificates with distinct exit codes" {
  for
    (args, status, part) in [
      (["-h"], 0, "--rtmp-listen"),
      (["--help"], 0, "--relay-addr"),
      ([], 2, "--relay-addr"),
      (
        [
          "--relay-addr=127.0.0.1:9", "--ca-cert=moon.mod/missing", "--rtmp-listen=127.0.0.1:0",
        ],
        1,
        "error",
      ),
    ] {
    let messages = []
    assert_eq(run_ingest_cli(args[:], s => messages.push(s)), status)
    assert_eq(messages.length(), 1)
    assert_true(messages[0].contains(part))
  }
}

///|
async test "ingest CLI waits for both clients at the address limit and rejects a missing stream key" {
  let listener = [
    "--relay-addr=127.0.0.1:9", "--rtmp-listen=127.0.0.1:0", "--max-sessions=2",
    "--max-conns-per-ip=2", "--insecure-dev-cert",
  ]
  @async.with_timeout(8000, () => {
    @async.with_task_group(group => {
      let mut addr : @socket.Addr? = None
      let output = []
      let server = group.spawn(() => {
        run_ingest_cli(listener[:], s => output.push(s), on_ready=a => {
          addr = Some(a)
        })
      })
      while addr is None && output.is_empty() {
        @async.sleep(1)
      }
      assert_true(output.is_empty())
      let first = @socket.Tcp::connect(addr.unwrap())
      defer first.close()
      first.write(@rtmp.build_rtmp_c0_c1())
      let reply = first.read_exactly(3073)
      let second = @socket.Tcp::connect(addr.unwrap())
      defer second.close()
      second.write(Bytes::make(1537, 0))
      assert_true(read_exact_bytes(second, 1) is None)
      first.write(reply[1:1537])
      first.write(rtmp_command([]) + rtmp_command([Str("publish")]))
      assert_true(read_exact_bytes(first, 1) is None)
      assert_eq(server.wait(), 0)
    })
  })
}

///|
priv struct IngestStream {
  reader : @io.MemoryReader
  mut writes : Int32
  fail_after : Int32
}

///|
impl @io.Reader for IngestStream with fn _get_internal_buffer(self) {
  @io.Reader::_get_internal_buffer(self.reader)
}

///|
impl @io.Reader for IngestStream with fn _direct_read(
  self,
  buf,
  offset~,
  max_len~,
) {
  @io.Reader::_direct_read(self.reader, buf, offset~, max_len~)
}

///|
impl @io.Writer for IngestStream with fn write_once(self, data, offset~, len~) {
  if self.writes >= self.fail_after {
    raise @io.ReaderClosed
  }
  self.writes += 1
  data[offset:offset + len].length()
}

///|
async test "RTMP handshake and command responses stop on a closed writer" {
  guard parse_ingest_opts(
      [
        "--relay-addr=127.0.0.1:9", "--rtmp-listen=127.0.0.1:0", "--insecure-dev-cert",
      ][:],
    )
    is Ok(opts) else {
    fail("fixture options")
  }
  let hs = @rtmp.build_rtmp_c0_c1() + Bytes::make(1536, 0)
  for
    (input, limit, expected) in [
      (hs, 0, 0),
      (hs, 2, 1),
      (hs + rtmp_command([Str("connect")]), 1, 1),
      (hs + rtmp_command([Str("connect")]), 4, 4),
      (hs + rtmp_command([Str("createStream")]), 1, 1),
      (hs + rtmp_command([Str("_checkbw"), Number(5.0)]), 1, 1),
      (hs + rtmp_command([Str("publish"), Null, Null, Number(1.0)]), 2, 1),
      (
        hs + rtmp_command([Str("deleteStream"), Number(2.0), Null, Number(1.0)]),
        2,
        1,
      ),
      (hs + b"\xc3", 2, 1),
    ] {
    let stream : IngestStream = {
      reader: @io.MemoryReader(w => w.write(input)),
      writes: 0,
      fail_after: limit,
    }
    defer stream.reader.close()
    handle_rtmp_stream(stream, "127.0.0.1", opts, [], "")
    assert_eq(stream.writes, expected)
  }
}

///|
async test "no publish success is sent for a stream key with an unavailable relay" {
  guard parse_ingest_opts(
      ["--relay-addr=invalid", "--rtmp-listen=127.0.0.1:0"][:],
    )
    is Ok(opts) else {
    fail("fixture options")
  }
  let cmd = rtmp_command([
    Str("publish"),
    Number(0.0),
    Null,
    Str("live/camera?jwt=fixture"),
  ])
  let input = @rtmp.build_rtmp_c0_c1() + Bytes::make(1536, 0) + cmd
  let stream : IngestStream = {
    reader: @io.MemoryReader(w => w.write(input)),
    writes: 0,
    fail_after: 8,
  }
  defer stream.reader.close()
  handle_rtmp_stream(stream, "127.0.0.1", opts, [], "")
  assert_eq(stream.writes, 1)
}
