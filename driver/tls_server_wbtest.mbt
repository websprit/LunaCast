///|
async test "TlsServerStream interoperates with native TLS client (OpenSSL / Schannel)" {
  let tmp = @fs.tmpdir(prefix="lunacast-tls-srv-")
  defer @fs.rmdir(tmp, recursive=true)
  let (cert_pem, key_pem) = generate_self_signed_tls_pem(host="localhost")
  let cert_path = tmp + "/cert.pem"
  let key_path = tmp + "/key.pem"
  @fs.write_file(cert_path, cert_pem)
  @fs.write_file(key_path, key_pem)

  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  @async.with_timeout(10000, () => {
    @async.with_task_group(group => {
      let srv_task = group.spawn(() => {
        let (tcp, _) = listener.accept()
        defer tcp.close()
        let srv = TlsServerStream::accept(
          tcp,
          cert_file=cert_path,
          key_file=key_path,
        )
        defer srv.close()
        let req = @io.Reader::read_exactly(srv, 11)
        assert_eq(req, b"hello-moqt!")
        @io.Writer::write(srv, b"ack-tls13-ok"[:])
        srv.shutdown()
      })
      let tcp = @socket.Tcp::connect(listener.addr)
      defer tcp.close()
      let cli = @async_tls.Tls::client(
        tcp,
        host="localhost",
        trust=CustomPemFile(cert_path),
      )
      defer cli.close()
      cli.write(b"hello-moqt!"[:])
      let resp = cli.read_exactly(12)
      assert_eq(resp, b"ack-tls13-ok")
      cli.shutdown()
      srv_task.wait()
    })
  })
}
