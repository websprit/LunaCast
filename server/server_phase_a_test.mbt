///|
/// Stage A3 End-to-End Verification Tests (`server`):
/// 1. Upstream `FETCH` cache-miss proxy (`UpstreamFetchProxy`) end-to-end streaming
/// 2. `FILL_PARAMETERS (0x23)` Fill Fetch Streams (`FETCH_HEADER` unidirectional delivery)
/// 3. L2 cross-worker `Track Properties` pass-through + immediate zombie `sibling_sinks` cleanup

///|
async test "Stage A3: FETCH cache miss proxies upstream to publisher and streams FETCH_HEADER objects" {
  let cfg = @server.LunaCastConfig::default().with_overrides(
    role=Standalone,
    listen_udp="127.0.0.1:0",
    loop_listen_tcp="127.0.0.1:0",
    allow_unauthenticated=true,
    cluster_secret=Bytes::make(32, b'\x51'),
    cert_seed=Bytes::make(32, b'\x61'),
  )
  let rt = @server.WorkerRuntime::new(cfg)
  let mut ready_opt : @server.WorkerReadyInfo? = None

  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      rt.run(on_ready=info => ready_opt = Some(info))
    })
    while ready_opt is None {
      @async.sleep(2)
    }
    let info = ready_opt.unwrap()
    let ep = info.quic_addr.to_string()

    let pub_cli = @testkit.MoqtNetClient::connect(ep, info.cert_der)
    assert_true(pub_cli.wait_established())
    let sub_cli = @testkit.MoqtNetClient::connect(ep, info.cert_der)
    assert_true(sub_cli.wait_established())

    let track = mk_track([b"stagea3", b"vod"], b"video")
    // Publisher serves historical Group 100..101 on upstream FETCH even though relay cache is empty!
    pub_cli.set_fetch_responder((_, _) => {
      [(100UL, 0UL, b"upstream-hist-100"), (101UL, 0UL, b"upstream-hist-101")]
    })
    assert_true(pub_cli.publish_track(track, 0UL))
    for _i = 0; _i < 15 && pub_cli.pub_ok_count() == 0; _i = _i + 1 {
      pub_cli.pump_once(wait_ms=6)
    }
    assert_eq(pub_cli.pub_ok_count(), 1)

    // Subscriber issues FETCH for uncached range [100..101].
    let fetch_params : Array[@wire.MessageParam] = [
      {
        ptype: @wire.param_location_filter,
        value: @wire.LocFilter({
          filter_type: @wire.loc_filter_absolute_range,
          start_group: 100UL,
          start_object: 0UL,
          end_group_delta: 1UL,
          end_object: 0UL,
        }),
      },
    ]
    assert_true(sub_cli.send_fetch(track, fetch_params) is Some(_))
    // The FETCH stream FIN and REQUEST_OK travel on independent QUIC
    // streams. Either can arrive first, including on loopback.
    for _i in 0..<40 {
      if sub_cli.fetch_finished_count() > 0 && sub_cli.req_ok_count() > 0 {
        break
      }
      sub_cli.pump_once(wait_ms=5)
      pub_cli.pump_once(wait_ms=5)
    }
    assert_eq(sub_cli.req_ok_count(), 1)
    assert_eq(sub_cli.fetch_finished_count(), 1)
    let objs = sub_cli.take_received_objects()
    assert_eq(objs.length(), 2)
    assert_eq(objs[0], (100UL, 0UL, b"upstream-hist-100"))
    assert_eq(objs[1], (101UL, 0UL, b"upstream-hist-101"))

    pub_cli.close()
    sub_cli.close()
    rt.stop()
  })
}

///|
async test "Stage A3: SUBSCRIBE with FILL_PARAMETERS emits Fill Fetch Stream alongside SUBSCRIBE_OK" {
  let cfg = @server.LunaCastConfig::default().with_overrides(
    role=Standalone,
    listen_udp="127.0.0.1:0",
    loop_listen_tcp="127.0.0.1:0",
    allow_unauthenticated=true,
    cluster_secret=Bytes::make(32, b'\x52'),
    cert_seed=Bytes::make(32, b'\x62'),
  )
  let rt = @server.WorkerRuntime::new(cfg)
  let mut ready_opt : @server.WorkerReadyInfo? = None

  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      rt.run(on_ready=info => ready_opt = Some(info))
    })
    while ready_opt is None {
      @async.sleep(2)
    }
    let info = ready_opt.unwrap()
    let ep = info.quic_addr.to_string()

    let pub_cli = @testkit.MoqtNetClient::connect(ep, info.cert_der)
    assert_true(pub_cli.wait_established())
    let sub_cli = @testkit.MoqtNetClient::connect(ep, info.cert_der)
    assert_true(sub_cli.wait_established())

    let track = mk_track([b"stagea3", b"fill"], b"cam")
    let kf_props = mk_kf_props()
    let cache_props : Array[@wire.KeyValuePair] = [
      @wire.IntPair(@wire.prop_max_cache_duration, 10_000UL),
    ]
    assert_true(
      pub_cli.publish_track_with_props(track, 0UL, cache_props) is Some(_),
    )
    for _i = 0; _i < 15 && pub_cli.pub_ok_count() == 0; _i = _i + 1 {
      pub_cli.pump_once(wait_ms=6)
    }
    // Publish Groups 1 and 2 into local TrackCache before subscriber joins.
    pub_cli.send_subgroup_object(0UL, 1UL, 0UL, kf_props[:], b"fill-g1"[:])
    pub_cli.send_subgroup_object(0UL, 2UL, 0UL, kf_props[:], b"fill-g2"[:])
    for _i = 0; _i < 8; _i = _i + 1 {
      pub_cli.pump_once(wait_ms=5)
    }
    @async.sleep(15)

    // Subscribe with `FILL_PARAMETERS` requesting RelativeStart=2 groups back!
    let fill_inner : Array[@wire.MessageParam] = [
      {
        ptype: @wire.param_location_filter,
        value: @wire.LocFilter({
          filter_type: @wire.loc_filter_relative_start,
          start_group: 2UL,
          start_object: 0UL,
          end_group_delta: 0UL,
          end_object: 0UL,
        }),
      },
    ]
    let sub_params : Array[@wire.MessageParam] = [
      { ptype: @wire.param_fill_parameters, value: @wire.Nested(fill_inner), },
    ]
    assert_true(
      sub_cli.subscribe_track_with_params(track, sub_params) is Some(_),
    )
    // The fill stream can finish before SUBSCRIBE_OK on the request
    // stream. Pump until both independently ordered events have arrived.
    for _i = 0; _i < 35; _i = _i + 1 {
      if sub_cli.fetch_finished_count() > 0 && sub_cli.sub_ok_count() > 0 {
        break
      }
      sub_cli.pump_once(wait_ms=6)
      pub_cli.pump_once(wait_ms=2)
    }
    assert_eq(sub_cli.sub_ok_count(), 1)
    assert_eq(sub_cli.fetch_finished_count(), 1)
    let objs = sub_cli.take_received_objects()
    assert_eq(objs.length(), 2)
    assert_eq(objs[0], (1UL, 0UL, b"fill-g1"))
    assert_eq(objs[1], (2UL, 0UL, b"fill-g2"))

    pub_cli.close()
    sub_cli.close()
    rt.stop()
  })
}

///|
async test "Stage A3: L2 sibling ACK forwards Track Properties and publisher stop tears down sibling sink" {
  let cluster_secret = Bytes::make(32, b'\x53')
  let cert_seed = Bytes::make(32, b'\x63')
  let w0 = @server.WorkerRuntime::new(
    @server.LunaCastConfig::default().with_overrides(
      role=Worker,
      node_id=1,
      workers=2,
      worker_slot=b'\x00',
      listen_udp="127.0.0.1:0",
      loop_listen_tcp="127.0.0.1:0",
      allow_unauthenticated=true,
      cluster_secret~,
      cert_seed~,
    ),
  )
  let w1 = @server.WorkerRuntime::new(
    @server.LunaCastConfig::default().with_overrides(
      role=Worker,
      node_id=1,
      workers=2,
      worker_slot=b'\x01',
      listen_udp="127.0.0.1:0",
      loop_listen_tcp="127.0.0.1:0",
      allow_unauthenticated=true,
      cluster_secret~,
      cert_seed~,
    ),
  )
  let mut r0_opt : @server.WorkerReadyInfo? = None
  let mut r1_opt : @server.WorkerReadyInfo? = None

  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => w0.run(on_ready=i => r0_opt = Some(i)))
    group.spawn_bg(no_wait=true, () => w1.run(on_ready=i => r1_opt = Some(i)))
    while r0_opt is None || r1_opt is None {
      @async.sleep(2)
    }
    let r0 = r0_opt.unwrap()
    let r1 = r1_opt.unwrap()
    w0.register_sibling_loop(b'\x01', r1.loop_addr.to_string())
    w1.register_sibling_loop(b'\x00', r0.loop_addr.to_string())

    let pub_cli = @testkit.MoqtNetClient::connect(
      r0.quic_addr.to_string(),
      r0.cert_der,
    )
    assert_true(pub_cli.wait_established())
    let sub_cli = @testkit.MoqtNetClient::connect(
      r1.quic_addr.to_string(),
      r1.cert_der,
    )
    assert_true(sub_cli.wait_established())

    let track = mk_track([b"stagea3", b"l2"], b"props")
    let tprops : Array[@wire.KeyValuePair] = [
      @wire.IntPair(@wire.prop_max_cache_duration, 15_000UL),
      @wire.IntPair(@wire.prop_default_pub_priority, 42UL),
    ]
    let pub_bsid = pub_cli.publish_track_with_props(track, 0UL, tprops).unwrap()
    for _i = 0; _i < 15 && pub_cli.pub_ok_count() == 0; _i = _i + 1 {
      pub_cli.pump_once(wait_ms=6)
    }
    assert_eq(pub_cli.pub_ok_count(), 1)
    @async.sleep(35)

    // Subscribe on Worker 1 (with rendezvous wait so L2 `PubNs` broadcast never races under CI load)
    // -> L2 pulls from Worker 0 and MUST forward `tprops`!
    assert_true(sub_cli.subscribe_track(track, rendezvous_timeout_ms=2_000UL))
    let sub_deadline = @async.now() + 2_000L
    while sub_cli.sub_ok_count() == 0 && @async.now() < sub_deadline {
      sub_cli.pump_once(wait_ms=10)
      pub_cli.pump_once(wait_ms=2)
      if sub_cli.sub_ok_count() == 0 {
        @async.sleep(10)
      }
    }
    assert_eq(sub_cli.sub_ok_count(), 1)
    assert_eq(sub_cli.last_track_properties(), tprops)

    // Publisher ends track via `PUBLISH_DONE` -> Worker 0 closes sibling sink -> Worker 1 delivers
    // `PUBLISH_DONE` to downstream subscriber with zero zombie pull left behind!
    assert_true(pub_cli.send_publish_done(pub_bsid))
    let done_deadline = @async.now() + 2_000L
    while sub_cli.publish_done_count() == 0 && @async.now() < done_deadline {
      pub_cli.pump_once(wait_ms=5)
      sub_cli.pump_once(wait_ms=10)
      if sub_cli.publish_done_count() == 0 {
        @async.sleep(10)
      }
    }
    assert_eq(sub_cli.publish_done_count(), 1)
    assert_eq(w1.active_cascade_pull_count(), 0)

    pub_cli.close()
    sub_cli.close()
    w0.stop()
    w1.stop()
  })
}
