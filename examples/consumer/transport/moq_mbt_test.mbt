///|
/// Exercise the transition between each pair of vi64 widths, including
/// both endpoints. The two drafts use different session handshakes.
fn boundary_ids() -> Array[UInt64] {
  let ids = [0UL]
  for width in [7, 14, 21, 28, 35, 42, 49, 56] {
    let n = 1UL << width
    ids.push(n - 1UL)
    ids.push(n)
  }
  ids.push(0xffff_ffff_ffff_ffffUL)
  ids
}

///|
test "object datagrams between two independent MoonBit codecs" {
  let mut cases = 0
  for id in boundary_ids() {
    for priority in [None, Some(b'\x00'), Some(b'\xff')] {
      for props in [b"", b"\x02\x0b"] {
        for end_of_group in [false, true] {
          let payload = b"\x00frame\x80\xff"
          let expected : @moq22.ObjectDatagram = {
            track_alias: id,
            group_id: id,
            object_id: id,
            publisher_priority: priority,
            end_of_group,
            properties: props,
            payload,
            status: Normal,
          }
          let buf = @buffer.Buffer()
          @wire.encode_object_datagram(buf, {
            track_alias: id,
            group_id: id,
            object_id: id,
            priority,
            end_of_group,
            status: None,
            properties: props[:],
            payload: payload[:],
          })
          let raw = buf.to_bytes()
          guard @moq22.decode_object_datagram(raw) is Complete(got, n) else {
            fail("decode at \{id}")
          }
          assert_eq(n, raw.length())
          assert_eq(got, expected)
          let bytes = @moq22.encode_object_datagram(expected).unwrap()
          assert_eq(raw, bytes)
          let o = @wire.parse_object_datagram(bytes[:]).unwrap()
          assert_eq(o.track_alias, id)
          assert_eq(o.group_id, id)
          assert_eq(o.object_id, id)
          assert_eq(o.default_priority, priority is None)
          assert_eq(o.priority, priority.unwrap_or(b'\x00'))
          assert_eq(o.end_of_group, end_of_group)
          assert_eq(o.status, @wire.obj_status_normal)
          assert_eq(o.properties, props[:])
          assert_eq(o.data, payload[:])
          cases += 1
        }
      }
    }
  }
  assert_eq(cases, 216)
  println("DATAGRAM_INTEROP \{cases}")
}

///|
test "subgroup headers and partial reads between two independent MoonBit codecs" {
  let mut cases = 0
  let mut truncated = 0
  for id in boundary_ids() {
    for
      (mode, subgroup_id_mode, subgroup_id) in [
        (@moq22.SubgroupIdMode::Zero, @wire.SubgroupIdMode::Zero, 0UL),
        (FirstObject, FirstObjectId, 0UL),
        (Explicit(id), Explicit, id),
      ] {
      for priority in [None, Some(b'\x00'), Some(b'\xff')] {
        for flags in 0..<8 {
          let first_object = (flags & 1) != 0
          let has_properties = (flags & 2) != 0
          let end_of_group = (flags & 4) != 0
          let expected : @moq22.SubgroupHeader = {
            track_alias: id,
            group_id: id,
            subgroup_id_mode: mode,
            publisher_priority: priority,
            first_object,
            has_properties,
            end_of_group,
          }
          let header : @wire.SubgroupHeader = {
            track_alias: id,
            group_id: id,
            subgroup_id_mode,
            subgroup_id,
            priority: priority.unwrap_or(b'\x00'),
            default_priority: priority is None,
            first_object,
            has_properties,
            end_of_group,
          }
          let buf = @buffer.Buffer()
          @wire.encode_subgroup_header(buf, header)
          let raw = buf.to_bytes()
          guard @moq22.decode_subgroup_header(raw) is Complete(got, n) else {
            fail("decode at \{id}")
          }
          assert_eq(n, raw.length())
          assert_eq(got, expected)
          let bytes = @moq22.encode_subgroup_header(expected)
          assert_eq(bytes, raw)
          guard @wire.parse_uni_stream_header(bytes[:])
            is Some((Subgroup(h), consumed)) else {
            fail("missing subgroup header")
          }
          assert_eq(h, header)
          assert_eq(consumed, bytes.length())
          for cut in 0..<bytes.length() {
            assert_true(
              @moq22.decode_subgroup_header_view(raw[:cut]) is Incomplete(_),
            )
            assert_eq(@wire.parse_uni_stream_header(bytes[:cut]), None)
            truncated += 1
          }
          cases += 1
        }
      }
    }
  }
  assert_eq(cases, 1296)
  assert_eq(truncated, 17280)
  println("SUBGROUP_INTEROP \{cases} TRUNCATED \{truncated}")
}

///|
/// OJII3/moq-mbt encodes and decodes. LunaCast owns the relay and rewrites
/// the publisher's track alias for each independent subscription.
test "moq-mbt writes datagrams and reads both alias-remapped relay outputs" {
  let engine = @relay.RelayEngine::new()
  let source = engine.add_peer().unwrap()
  let track : @wire.FullTrackName = {
    track_ns: { parts: [b"interop"], },
    name: b"frames",
  }
  let source_alias = 16384UL
  assert_true(engine.register_publisher(source, track, source_alias) is Some(_))
  let viewers = [engine.add_peer().unwrap(), engine.add_peer().unwrap()]
  let outgoing = viewers.map(viewer => {
    guard engine.subscribe(viewer, 0UL, track) is Ok(tx_alias~, ..) else {
      fail("subscription refused")
    }
    assert_true(tx_alias != source_alias)
    tx_alias
  })
  let mut delivered = 0
  for seq in 0..<8 {
    let chunk : @moq22.ObjectDatagram = {
      track_alias: source_alias,
      group_id: 128UL,
      object_id: seq.to_uint64(),
      publisher_priority: Some(b'\x31'),
      end_of_group: seq == 7,
      properties: b"\x02\x0b",
      payload: Bytes::make(900 + seq, seq.to_byte()),
      status: Normal,
    }
    let input = @moq22.encode_object_datagram(chunk).unwrap()
    let obj = @wire.parse_object_datagram(input[:]).unwrap()
    let now = 1_000UL + seq.to_uint64() * 20UL
    assert_eq(engine.on_object_chunk(source, obj, now), 2)
    for index, viewer in viewers {
      guard engine.poll_peer_next(viewer, now + 1UL) is SendDatagram(raw) else {
        fail("missing forwarded datagram")
      }
      guard @moq22.decode_object_datagram_view(raw) is Complete(got, n) else {
        fail("cannot decode forwarded datagram")
      }
      assert_eq(n, raw.length())
      assert_eq(got, { ..chunk, track_alias: outgoing[index], })
      delivered += 1
    }
  }
  for viewer in viewers {
    assert_true(engine.poll_peer_next(viewer, 2000UL) is Idle)
  }
  assert_eq(delivered, 16)
  println("RELAY_INTEROP \{delivered}")
}
