///|
test "explicit 180ms expiry of a partial live keyframe requests one replacement per track" {
  let relay = @relay.RelayEngine::new()
  let publisher = relay.add_peer().unwrap()
  let peers = [relay.add_peer().unwrap(), relay.add_peer().unwrap()]
  let track = mk_track([b"room", b"test", b"publisher"], b"video")
  ignore(
    relay
    .register_publisher(publisher, track, 3UL, kind=Video, track_properties=[
      IntPair(@wire.prop_dynamic_groups, 1UL),
    ])
    .unwrap(),
  )
  for peer in peers {
    assert_true(
      relay.subscribe(peer, 8UL, track, params=[
        { ptype: @wire.param_object_delivery_timeout, value: VarInt(180UL), },
      ])
      is Ok(..),
    )
  }
  let mark = mk_loc_video_props(100UL, true, false, b'\x00')
  for (gid, at) in [(11UL, 100UL), (12UL, 300UL), (13UL, 850UL)] {
    let key = mk_chunk(3UL, gid, 0UL, 0UL, mark, b"abc")
    ignore(relay.on_object_chunk(publisher, { ..key, payload_len: 6, }, at))
    for peer in peers {
      assert_true(relay.poll_peer_next(peer, at) is SendSubgroupObject(..))
      assert_true(relay.poll_peer_next(peer, at + 179UL) is Idle)
    }
    assert_true(relay.poll_keyframe_recovery(at + 179UL) is None)
    for peer in peers {
      assert_true(relay.poll_peer_next(peer, at + 180UL) is ResetStream(..))
    }
    let request = relay.poll_keyframe_recovery(at + 180UL)
    if gid == 12UL {
      assert_true(request is None)
    } else {
      assert_true(
        request is Some(RequestNewGroupUpstream(peer~, requested_group~, ..)) &&
        peer == publisher &&
        requested_group == gid + 1UL,
      )
    }
    assert_true(relay.poll_keyframe_recovery(at + 180UL) is None)
  }
}

///|
test "expiry never requests for a complete keyframe, dependent picture, audio or replaced group" {
  for
    scenario in [
      "complete", "delta", "audio", "replaced", "raced", "disabled", "duplicate",
      "no-timeout",
    ] {
    let relay = @relay.RelayEngine::new()
    let publisher = relay.add_peer().unwrap()
    let peer = relay.add_peer().unwrap()
    let track = mk_track([b"room", b"test", b"publisher"], b"source")
    let kind : @relay.TrackKind = if scenario == "audio" {
      Audio
    } else {
      Video
    }
    let dynamic = if scenario == "disabled" { 0UL } else { 1UL }
    ignore(
      relay
      .register_publisher(publisher, track, 3UL, kind~, track_properties=[
        IntPair(@wire.prop_dynamic_groups, dynamic),
      ])
      .unwrap(),
    )
    let timeout = if scenario == "no-timeout" { 0UL } else { 180UL }
    assert_true(
      relay.subscribe(peer, 8UL, track, params=[
        { ptype: @wire.param_object_delivery_timeout, value: VarInt(timeout), },
      ])
      is Ok(..),
    )
    let props = mk_loc_video_props(100UL, scenario != "delta", false, b'\x00')
    let chunk = mk_chunk(3UL, 11UL, 0UL, 0UL, props, b"abc")
    ignore(
      relay.on_object_chunk(publisher, { ..chunk, payload_len: 6, }, 100UL),
    )
    assert_true(relay.poll_peer_next(peer, 100UL) is SendSubgroupObject(..))
    if scenario == "complete" {
      ignore(
        relay.on_object_chunk(
          publisher,
          {
            ..chunk,
            properties: b""[:],
            payload_len: 6,
            offset: 3,
            data: b"def"[:],
          },
          105UL,
        ),
      )
      assert_true(relay.poll_peer_next(peer, 105UL) is SendSubgroupObject(..))
    } else if scenario == "replaced" {
      ignore(
        relay.on_object_chunk(publisher, { ..chunk, group_id: 12UL, }, 120UL),
      )
    } else if scenario == "duplicate" {
      let actions : Array[@relay.UpstreamAction] = []
      assert_true(
        relay.update_subscription(
          peer,
          8UL,
          [{ ptype: @wire.param_new_group_request, value: VarInt(12UL), }],
          on_upstream=a => actions.push(a),
        ),
      )
      assert_eq(actions.length(), 1)
    }
    let result = relay.poll_peer_next(peer, 280UL)
    if scenario != "audio" && scenario != "no-timeout" {
      assert_true(result is ResetStream(..))
    }
    if scenario == "raced" {
      ignore(
        relay.on_object_chunk(publisher, { ..chunk, group_id: 12UL, }, 281UL),
      )
    }
    assert_true(relay.poll_keyframe_recovery(282UL) is None)
  }
}
