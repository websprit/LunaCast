///|
async test "TLS accept reports an empty chain and a non-TLS peer cleanly" {
  let dir = @fs.tmpdir(prefix="lunacast-tls-input-")
  defer @fs.rmdir(dir, recursive=true)
  let cert_file = dir + "/cert.pem"
  let key_file = dir + "/key.pem"
  let (cert, key) = generate_self_signed_tls_pem(host="localhost")
  @fs.write_file(cert_file, b"")
  @fs.write_file(key_file, key, permission=0o600)
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  let peer = @socket.Tcp::connect(listener.addr)
  defer peer.close()
  let (tcp, _) = listener.accept()
  defer tcp.close()
  let error = try {
    TlsServerStream::accept(tcp, cert_file~, key_file~).close()
    ""
  } catch {
    Failure::Failure(s) => s
    e => raise e
  }
  assert_true(error.contains("no PEM CERTIFICATE"))
  @fs.write_file(cert_file, cert)
  peer.write(b"GET / HTTP/1.1\r\n\r\n")
  let result = @async.with_timeout(2000, () => {
    Some(TlsServerStream::accept(tcp, cert_file~, key_file~)) catch {
      _ => None
    }
  })
  assert_true(result is None)
}

///|
async fn check_closed_writer(stream : TlsServerStream) -> Unit {
  @io.Writer::write(stream, b"x") catch {
    @io.ReaderClosed => return
    e => raise e
  }
  fail("write after close")
}

///|
async test "TLS shutdown rejects an already waiting writer and handles a peer leaving without close-notify" {
  let dir = @fs.tmpdir(prefix="lunacast-tls-close-")
  defer @fs.rmdir(dir, recursive=true)
  let cert_file = dir + "/cert.pem"
  let key_file = dir + "/key.pem"
  let (cert, key) = generate_self_signed_tls_pem(host="localhost")
  @fs.write_file(cert_file, cert)
  @fs.write_file(key_file, key, permission=0o600)
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  @async.with_timeout(5000, () => {
    @async.with_task_group(group => {
      let accept = group.spawn(() => {
        let (conn, _) = listener.accept()
        errdefer conn.close()
        (conn, TlsServerStream::accept(conn, cert_file~, key_file~))
      })
      let tcp = @socket.Tcp::connect(listener.addr)
      defer tcp.close()
      let client = @async_tls.Tls::client(
        tcp,
        host="localhost",
        trust=CustomPemFile(cert_file),
      )
      defer client.close()
      let (conn, stream) = accept.wait()
      defer conn.close()
      defer stream.close()
      let buf = FixedArray::make(1, b'\x00')
      assert_eq(@io.Reader::_direct_read(stream, buf, offset=0, max_len=0), 0)
      assert_eq(@io.Writer::write_once(stream, b"", offset=0, len=0), 0)
      client.write(b"x")
      assert_eq(@io.Reader::read_exactly(stream, 1), b"x")
      stream.write_lock.acquire()
      let waiting = group.spawn(() => check_closed_writer(stream))
      @async.pause()
      client.close()
      tcp.close()
      assert_eq(@io.Reader::_direct_read(stream, buf, offset=0, max_len=1), 0)
      stream.write_lock.release()
      waiting.wait()
      assert_true(stream.closed)
      stream.shutdown()
      check_closed_writer(stream)
    })
  })
}
