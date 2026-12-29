///|
async test "phase 2 echo and unidirectional downlink preserve a partial final chunk" {
  let cert = @driver.generate_ephemeral_cert(host="localhost", valid_days=10)
  @async.with_timeout(15000, () => {
    bench_inproc_echo(cert, 32769)
    bench_inproc_uni_downlink(cert, 32771)
  })
}

///|
async test "phase 2 standalone client downloads from a dedicated server with its pinned certificate" {
  let total = 49157
  @async.with_timeout(15000, () => {
    @async.with_task_group(group => {
      let mut port : Int32? = None
      group.spawn_bg(no_wait=true, () => {
        run_dedicated_server("0", total, on_ready=addr => {
          port = Some(addr.port())
        })
      })
      while port is None {
        @async.pause()
      }
      assert_true(port.unwrap() > 0)
      run_dedicated_client(port.unwrap().to_string(), total)
    })
  })
}
