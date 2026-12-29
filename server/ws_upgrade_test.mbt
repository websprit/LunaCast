///|
/// Exercise the HTTP upgrade adapter itself. One bounded session per frame
/// prevents an incomplete message from being reused after an error.
async test "WS upgrade rejects foreign origins and sends typed QMUX close codes" {
  let rt = @server.WorkerRuntime::new(
    @server.LunaCastConfig::default().with_overrides(
      role=Standalone,
      listen_udp="127.0.0.1:0",
      loop_listen_tcp="127.0.0.1:0",
      admin_http="127.0.0.1:0",
      allow_unauthenticated=true,
      allowed_origins=["https://viewer.test"],
      require_origin=true,
      cluster_secret=Bytes::make(32, b'\x41'),
      cert_seed=Bytes::make(32, b'\x42'),
    ),
  )
  @async.with_timeout(8000, () => {
    @async.with_task_group(group => {
      let mut ready : @server.WorkerReadyInfo? = None
      group.spawn_bg(no_wait=true, () => rt.run(on_ready=i => ready = Some(i)))
      while ready is None {
        @async.sleep(2)
      }
      let url = "ws://\{ready.unwrap().admin_addr.unwrap()}/ws"
      let denied = try {
        let bad = @websocket.Conn::connect(
          url,
          headers=Map([
            (@http.CaseInsensitiveString("origin"), "https://foreign.test"),
          ]),
        )
        bad.close()
        0
      } catch {
        @websocket.HandshakeRejected(_, response) => response.code
        e => raise e
      }
      assert_eq(denied, 403)
      for binary in [false, true] {
        let ws = @websocket.Conn::connect(
          url,
          headers=Map([
            (@http.CaseInsensitiveString("origin"), "https://viewer.test"),
          ]),
        )
        defer ws.close()
        let setup = ws.recv().read_all().binary()
        assert_true(
          @server.decode_qmux_frame(setup[:])
          is Some(StreamData(stream_id=3UL, fin=false, ..)),
        )
        if binary {
          ws.send_binary(Bytes::make(512 * 1024 + 1, b'\x00')[:])
        } else {
          ws.send_text("QMUX requires binary")
        }
        let result = try {
          ignore(ws.recv())
          None
        } catch {
          @websocket.ConnectionClosed(code, reason) => Some((code, reason))
          e => raise e
        }
        if binary {
          assert_true(
            result
            is Some((MessageTooBig, Some("qmux frame exceeds 512 KiB cap"))),
          )
        } else {
          assert_true(
            result
            is Some(
              (UnsupportedData, Some("qmux-v1 requires binary websocket frames")
              ),
            ),
          )
        }
      }
    })
  })
}
