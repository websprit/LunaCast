///|
test "status datagrams reject payload and marker conflicts" {
  let dg : DatagramObject = {
    track_alias: 3UL,
    group_id: 2UL,
    object_id: 5UL,
    priority: None,
    end_of_group: false,
    status: Some(obj_status_end_of_group),
    properties: b""[:],
    payload: b""[:],
  }
  let buf = Buffer()
  encode_object_datagram(buf, dg)
  guard parse_object_datagram(buf.to_bytes()) is Some(parsed) else {
    fail("missing status")
  }
  assert_eq(
    (parsed.group_id, parsed.object_id, parsed.status),
    (2UL, 5UL, obj_status_end_of_group),
  )
  for bad in [{ ..dg, end_of_group: true, }, { ..dg, payload: b"x"[:], }] {
    rejects_wire(err_internal_error, () => encode_object_datagram(Buffer(), bad))
  }
}

///|
test "subgroup prefix failures are atomic and FIN is terminal" {
  let hdr : SubgroupHeader = {
    has_properties: false,
    subgroup_id_mode: Zero,
    end_of_group: false,
    default_priority: true,
    first_object: false,
    track_alias: 2UL,
    group_id: 9UL,
    subgroup_id: 0UL,
    priority: b'\x80',
  }
  let writer = SubgroupWriter::new(hdr)
  let header = Buffer()
  writer.write_header(header)
  guard parse_uni_stream_header(header.to_bytes()) is Some((Subgroup(h), n)) else {
    fail("missing subgroup")
  }
  assert_true(h.default_priority)
  assert_eq(n, header.length())
  let b = Buffer()
  rejects_wire(err_internal_error, () => {
    writer.write_object_prefix(b, 1UL, b"", -1)
  })
  rejects_wire(err_internal_error, () => {
    writer.write_object_prefix(b, 1UL, b"x", 0)
  })
  rejects_wire(err_internal_error, () => {
    writer.write_object_prefix(b, 1UL, b"", 1, status=obj_status_end_of_group)
  })
  assert_eq(b.length(), 0)
  writer.write_object(b, 1UL, b"", b"x")
  let len = b.length()
  rejects_wire(err_internal_error, () => {
    writer.write_object_prefix(b, 1UL, b"", 0)
  })
  assert_eq(b.length(), len)
  let reader = SubgroupReader::new(h)
  let ids = []
  reader.feed(b.to_bytes(), true, c => ids.push(c.object_id))
  reader.feed(b"", true, c => ids.push(c.object_id))
  rejects_wire(err_protocol_violation, () => {
    reader.feed(b"z", false, c => ids.push(c.object_id))
  })
  assert_eq(ids, [1UL])
}

///|
test "fetch delta transitions preserve IDs in both directions across fragmented input" {
  for descending in [true, false] {
    let w = FetchWriter::new(descending~)
    let b = Buffer()
    let next = if descending { 3UL } else { 5UL }
    let wrong = if descending { 5UL } else { 3UL }
    let marker = fetch_end_of_unknown_range
    rejects_wire(err_internal_error, () => w.write_end(b, false))
    rejects_wire(err_internal_error, () => {
      w.write_end_of_range(b, 1UL, 4UL, 3UL)
    })
    w.write_object(b, 4UL, Some(0UL), 3UL, b'\x10', b"", b"x")
    rejects_wire(err_internal_error, () => {
      w.write_object(b, 4UL, None, 3UL, 0, b"", b"")
    })
    rejects_wire(err_internal_error, () => {
      w.write_object(b, wrong, None, 3UL, 0, b"", b"")
    })
    rejects_wire(err_internal_error, () => {
      w.write_end_of_range(b, marker, 4UL, 3UL)
    })
    rejects_wire(err_internal_error, () => {
      w.write_end_of_range(b, marker, wrong, 4UL)
    })
    w.write_object(b, next, Some(0UL), 4UL, b'\x10', b"", b"y")
    w.write_end_of_range(b, marker, next, 7UL)
    let raw = b.to_bytes()
    let ids = []
    let r = FetchReader::new(2UL, descending~)
    for i in 0..<raw.length() {
      r.feed(raw[i:i + 1], i + 1 == raw.length(), c => {
        ids.push((c.group_id, c.object_id, c.status))
      })
    }
    assert_eq(ids, [
      (4UL, 3UL, obj_status_normal),
      (next, 4UL, obj_status_normal),
      (next, 7UL, marker),
    ])
    assert_eq(r.buffered(), 0)
    r.feed(b"", true, _ => ())
    rejects_wire(err_protocol_violation, () => r.feed(b"x", false, _ => ()))
  }
}

///|
test "fetch refuses missing history, over-budget properties, and wrapped identifiers" {
  rejects_wire(err_malformed_object, () => {
    FetchReader::new(2UL).feed(b"\x1d\x01", false, _ => ())
  })
  rejects_wire(err_field_length_exceeded, () => {
    FetchReader::new(2UL, max_properties=1).feed(
      b"\x3c\x01\x00\x80\x02",
      false,
      _ => (),
    )
  })
  for descending in [true, false] {
    let b = Buffer()
    let w = FetchWriter::new()
    let group = if descending { 0UL } else { 0xffffffffffffffffUL }
    w.write_object(b, group, None, 0UL, 0, b"", b"x")
    let reader = FetchReader::new(2UL, descending~)
    reader.feed(b.to_bytes(), false, _ => ())
    rejects_wire(err_delta_encoding_overflow, () => {
      reader.feed(b"\x08\x00\x00", true, _ => ())
    })
  }
}

///|
test "parameter deltas and absolute range endpoints cannot wrap" {
  let buf = Buffer()
  buf.write_bytesview(b"\x02\x02\x00")
  write_varint(buf, 0xffffffffffffffffUL)
  buf.write_byte(0)
  rejects_wire(err_delta_encoding_overflow, () => {
    ignore(
      Cursor::new(buf.to_bytes(), err_malformed_message).params(msg_subscribe),
    )
  })
  let range = Buffer()
  range.write_bytesview(b"\x01\x21")
  write_varint(range, loc_filter_absolute_range)
  write_varint(range, 0xffffffffffffffffUL)
  range.write_bytesview(b"\x00\x01\x00")
  rejects_wire(err_delta_encoding_overflow, () => {
    ignore(
      Cursor::new(range.to_bytes(), err_malformed_message).params(msg_subscribe),
    )
  })
}
