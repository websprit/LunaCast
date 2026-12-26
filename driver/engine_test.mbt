///|
test "listener names are stable, case insensitive and never file paths" {
  for name in ["MoonQUIC", "MsQuic", "quiche", "picoquic"] {
    assert_eq(@driver.QuicEngine::parse(name).name(), name.to_lower())
  }
  assert_true(
    (Some(@driver.QuicEngine::parse("../quiche")) catch { _ => None }) is None,
  )
}

///|
async test "public transport binds a real port and invokes shutdown once" {
  let engines : Array[@driver.QuicEngine] = [MoonQuic]
  if @env.get_env_var("LUNACAST_TEST_QUIC_PLUGINS") == Some("1") {
    engines.push(MsQuic)
    engines.push(Quiche)
    engines.push(PicoQuic)
  }
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  let rotated = @driver.generate_ephemeral_cert(host="localhost", valid_days=5)
  for engine in engines {
    for bind_addr in ["127.0.0.1:0", "[::1]:0"] {
      let cfg = @driver.QuicServerConfig::default(bind_addr~)
      let mut port = 0
      let mut stop = false
      let mut reload_ok = false
      let mut shutdowns = 0
      @driver.run_server_transport(
        cfg,
        cert,
        engine~,
        congestion=Bbr,
        on_ready=bound => port = bound.port(),
        on_session=(_, _) => (),
        on_drain=(_, reload, _) => {
          if !stop {
            reload_ok = reload(rotated)
          }
          stop = true
        },
        should_stop=() => stop,
        on_shutdown=_ => shutdowns += 1,
      )
      assert_true(port > 0)
      assert_true(reload_ok)
      assert_eq(shutdowns, 1)
    }
  }
}

///|
async test "foreign listener rejects proxy routing before binding" {
  let cfg : @driver.QuicServerConfig = {
    ..@driver.QuicServerConfig::default(bind_addr="127.0.0.1:0"),
    proxy_return_addr: Some(@socket.Addr::parse("127.0.0.1:4433")),
  }
  let cert = @driver.generate_ephemeral_cert(host="localhost")
  let mut ready = false
  let result = Some(
    @driver.run_server_transport(
      cfg,
      cert,
      engine=Quiche,
      on_ready=_ => ready = true,
      on_session=(_, _) => (),
      on_drain=(_, _, _) => (),
      should_stop=() => true,
    ),
  ) catch {
    _ => None
  }
  assert_true(result is None)
  assert_false(ready)
}

///|
async test "a worker and its listener share one monotonic time origin" {
  let cfg = @driver.QuicServerConfig::default(bind_addr="127.0.0.1:0")
  let cert = @driver.generate_ephemeral_cert(host="localhost")
  let clock = @driver.MonotonicClock::start()
  @async.sleep(20)
  let started_us = clock.now_us()
  let mut callback_us = 0L
  let mut observed_us = 0L
  @driver.run_server_transport(
    cfg,
    cert,
    clock~,
    on_ready=_ => (),
    on_session=(_, _) => (),
    on_drain=(_, _, now_us) => {
      callback_us = now_us
      observed_us = clock.now_us()
    },
    should_stop=() => callback_us > 0L,
  )
  assert_true(callback_us >= started_us)
  assert_true(observed_us >= callback_us)
}
