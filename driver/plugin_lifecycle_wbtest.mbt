///|
/// Build the listener alongside its test, including in a plain native run.
/// Published packages omit the test engine. Windows has no dlopen backend.
async test "v1 listener bridges ordered events, writes, reload, draining and poll failures" {
  if @env.get_env_var("OS") == Some("Windows_NT") {
    return
  }
  let src = "engines/plugin_fixture.c"
  if !@fs.exists(src) {
    assert_false(
      @env.get_env_var("LUNACAST_TEST_REQUIRE_PLUGIN") == Some("1"),
      msg="Missing test listener \{src}",
    )
    return
  }
  let dir = @fs.tmpdir(prefix="lunacast-plugin-")
  defer @fs.rmdir(dir, recursive=true)
  @fs.mkdir(dir + "/msquic")
  @shell.Cmd("cc", [
    "-std=c11",
    "-shared",
    "-fPIC",
    "-Wall",
    "-Wextra",
    "-Werror",
    src,
    "-o",
    dir + "/msquic/liblc_msquic.so",
  ]).run()
  // Restore the normal plugin path before yielding to the event loop.
  let path = "LUNACAST_QUIC_PLUGIN_DIR"
  let old = @env.get_env_var(path)
  let restore = fn() {
    match old {
      Some(v) => @env.set_env_var(path, v)
      None => @env.unset_env_var(path)
    }
  }
  let cfg = QuicServerConfig::{
    ..QuicServerConfig::default(bind_addr="127.0.0.1:0"),
    max_connections: 1,
    drain_grace_ms: 250,
  }
  let cert = generate_ephemeral_cert()
  let replacement = generate_ephemeral_cert()
  for cc in [Bbr, NewReno] {
    let mut port = 0
    let mut accepted = false
    let mut buffered = 0UL
    let mut reloaded = false
    let mut drained = false
    let mut stopped = 0
    let mut done = false
    let mut after_close = false
    let mut calls = 0
    @env.set_env_var(path, dir)
    defer restore()
    let msg = try {
      run_server_transport(
        cfg,
        cert,
        engine=MsQuic,
        congestion=cc,
        on_ready=addr => {
          port = addr.port()
          restore()
        },
        on_session=(peer, _) => {
          calls += 1
          match peer.take_events() {
            [Connected, Readable(6UL, b"request", true)] => {
              let stats = peer.sample()
              accepted = peer.alpn() == Some("moqt-23") &&
                stats.bbr &&
                stats.rtt_us == 10L &&
                stats.cwnd_bytes == 20L &&
                stats.in_flight_bytes == 30L &&
                stats.pacing_rate_bps == 40L &&
                stats.pto_count == 50
              let sid = peer.open_uni()
              peer.write(sid, b"reply", fin=true)
              buffered = peer.buffered(sid)
            }
            [Datagram(b"ack")] => {
              drained = peer.buffered(3UL) == 0UL
              done = true
            }
            [Closed(42UL)] => after_close = stopped == 1 && !peer.is_active()
            _ => ()
          }
        },
        on_drain=(lookup, reload, _) => {
          if !reloaded {
            reloaded = lookup(1UL.to_be_bytes()) is Some(_) &&
              lookup(2UL.to_be_bytes()) is None &&
              reload(replacement)
          }
        },
        should_stop=() => done,
        on_shutdown=_ => stopped += 1,
      )
      ""
    } catch {
      Failure::Failure(reason) => reason
      e => raise e
    }
    assert_true(port > 0, msg~)
    assert_eq(stopped, 1)
    if cc == Bbr {
      assert_eq(msg, "")
      assert_true(accepted && drained && after_close && reloaded)
      assert_eq(buffered, 5UL)
      assert_eq(calls, 3)
    } else {
      assert_eq(msg, "QUIC plugin poll failed")
      assert_eq(calls, 0)
    }
  }
}
