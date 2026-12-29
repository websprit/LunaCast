///|
fn expect_feed_error(
  reader : @rtmp.RtmpChunkReader,
  input : Bytes,
  reason : String,
) -> Unit raise {
  let mut messages = 0
  let error = try {
    reader.feed(input[:], _ => messages += 1)
    ""
  } catch {
    @rtmp.RtmpError(msg) => msg
  }
  assert_eq(messages, 0)
  assert_eq(error, reason)
}

///|
test "fragmented extended CSIDs retain their own stream id, type and timestamp deltas" {
  // Basic headers use little endian CSID-64 for the three-byte encoding.
  let long = b"\x01\x01\x02"
  let short = b"\x00\xff"
  let init = b"\x00\x00\x0a\x00\x00\x01\x09\x01\x00\x00\x00A"
  let next = b"\x00\x00\x02\x00\x00\x02\x08BC"
  let ext = b"\xff\xff\xff\x00\x00\x01\x09\x01\x00\x00\x00D"
  let input = long +
    init +
    short +
    init +
    b"\x41\x01\x02" +
    next +
    b"\x40\xff" +
    ext
  let r = @rtmp.RtmpChunkReader::new()
  let messages : Array[@rtmp.RtmpMessage] = []
  for i in 0..<input.length() {
    r.feed(input[i:i + 1], msg => messages.push(msg))
  }
  assert_eq(messages, [
    {
      csid: 577,
      msg_type_id: 9,
      timestamp: 10U,
      msg_stream_id: 1,
      payload: b"A",
    },
    {
      csid: 319,
      msg_type_id: 9,
      timestamp: 10U,
      msg_stream_id: 1,
      payload: b"A",
    },
    {
      csid: 577,
      msg_type_id: 8,
      timestamp: 12U,
      msg_stream_id: 1,
      payload: b"BC",
    },
    {
      csid: 319,
      msg_type_id: 9,
      timestamp: 0x100000aU,
      msg_stream_id: 1,
      payload: b"D",
    },
  ])
}

///|
test "compressed headers require a preceding type 0 and empty messages still have one header" {
  for i, header in [b"\x43", b"\x83", b"\xc3"] {
    expect_feed_error(
      @rtmp.RtmpChunkReader::new(),
      header,
      "RTMP Type \{i+1} chunk before Type 0",
    )
  }
  let r = @rtmp.RtmpChunkReader::new()
  let msg = @rtmp.encode_rtmp_chunks(4, @rtmp.rtmp_msg_video, 1U, 1, b""[:])
  assert_eq(msg.length(), 12)
  let seen = []
  r.feed(msg[:], v => seen.push(v))
  assert_true(seen is [{ csid: 4, payload: b"", timestamp: 1U, .. }])
  for n in [1535, 1537] {
    let err = try {
      ignore(@rtmp.build_rtmp_s0_s1_s2(Bytes::make(n, 0)[:]))
      ""
    } catch {
      @rtmp.RtmpError(reason) => reason
    }
    assert_eq(err, "RTMP C1 must be 1536 bytes")
  }
}

///|
test "ABORT discards an incomplete message without touching another chunk stream" {
  let r = @rtmp.RtmpChunkReader::new()
  let seen = []
  let consume = fn(msg : @rtmp.RtmpMessage) { seen.push(msg) }
  let data = Bytes::make(129, 1)
  let a = @rtmp.encode_rtmp_chunks(5, 9, 1U, 1, data[:], chunk_size=128)
  let b = @rtmp.encode_rtmp_chunks(6, 8, 2U, 1, data[:], chunk_size=128)
  r.feed(a[:140], consume)
  r.feed(b[:140], consume)
  let stop = @rtmp.encode_rtmp_chunks(
    2,
    @rtmp.rtmp_msg_abort,
    0U,
    0,
    b"\x00\x00\x00\x05"[:],
  )
  r.feed(stop[:], consume)
  assert_true(seen.is_empty())
  let replace = @rtmp.encode_rtmp_chunks(5, 9, 3U, 1, b"v"[:])
  r.feed(replace[:], consume)
  r.feed(b[140:], consume)
  assert_true(
    seen is [{ csid: 5, payload: b"v", .. }, { csid: 6, payload, .. }] &&
    payload == data,
  )
}

///|
test "input, per-message and concurrent RTMP chunk stream limits are independent" {
  let cap = @rtmp.max_rtmp_incomplete_bytes
  expect_feed_error(
    @rtmp.RtmpChunkReader::new(),
    Bytes::make(2 * cap + 1, 0),
    "RTMP input buffer exceeds 4 MiB cap",
  )
  expect_feed_error(
    @rtmp.RtmpChunkReader::new(),
    b"\x03\x00\x00\x00\x20\x00\x01\x09\x01\x00\x00\x00",
    "RTMP message length exceeds 2 MiB cap",
  )
  let many = @rtmp.RtmpChunkReader::new()
  let mut count = 0
  for i in 0..<64 {
    let msg = b"\x00" +
      Bytes::make(1, i.to_byte()) +
      b"\x00\x00\x00\x00\x00\x00\x09\x01\x00\x00\x00"
    many.feed(msg[:], _ => count += 1)
  }
  assert_eq(count, 64)
  expect_feed_error(
    many,
    @rtmp.encode_rtmp_chunks(3, 9, 0U, 1, b""[:]),
    "RTMP active chunk stream count exceeds 64",
  )
  let partial = @rtmp.RtmpChunkReader::new()
  let chunk = @rtmp.max_rtmp_chunk_size
  partial.feed(@rtmp.build_set_chunk_size(chunk)[:], _ => count += 1)
  let data = Bytes::make(chunk + 1, 0x41)
  for i in 0..<(cap / chunk) {
    let msg = @rtmp.encode_rtmp_chunks(
      i + 3,
      9,
      0U,
      1,
      data[:],
      chunk_size=chunk,
    )
    partial.feed(msg[:12 + chunk], _ => count += 1)
  }
  assert_eq(count, 64)
  expect_feed_error(
    partial, b"\xc3z", "RTMP total incomplete message buffer exceeds 2 MiB cap",
  )
}

///|
test "server replies preserve control byte order and AMF transaction ids at a small negotiated chunk size" {
  let r = @rtmp.RtmpChunkReader::new()
  let received : Array[@rtmp.RtmpMessage] = []
  for
    packet in [
      @rtmp.build_window_ack_size(0x12345678),
      @rtmp.build_set_peer_bandwidth(0x01020304, limit_type=1),
      @rtmp.build_stream_begin(0x10203040),
      @rtmp.build_set_chunk_size(8),
      @rtmp.build_connect_result(1.0, chunk_size=8),
      @rtmp.build_create_stream_result(2.0, 42, chunk_size=8),
      @rtmp.build_on_status_publish_start(42, chunk_size=8),
    ] {
    r.feed(packet[:], m => received.push(m))
  }
  assert_eq(received.length(), 6)
  assert_true(
    received[0] is { csid: 2, msg_type_id: 5, payload: b"\x12\x34\x56\x78", .. },
  )
  assert_true(
    received[1]
    is { csid: 2, msg_type_id: 6, payload: b"\x01\x02\x03\x04\x01", .. },
  )
  assert_true(
    received[2]
    is { csid: 2, msg_type_id: 4, payload: b"\x00\x00\x10\x20\x30\x40", .. },
  )
  let connect = @rtmp.decode_amf0_values(received[3].payload[:])
  guard connect is [Str("_result"), Number(1.0), Obj(_), Obj(info)] else {
    fail("connect response")
  }
  assert_eq(info.get("code"), Some(Str("NetConnection.Connect.Success")))
  assert_eq(@rtmp.decode_amf0_values(received[4].payload[:]), [
    Str("_result"),
    Number(2.0),
    Null,
    Number(42.0),
  ])
  assert_eq(received[5].msg_stream_id, 42)
  let status = @rtmp.decode_amf0_values(received[5].payload[:])
  guard status is [Str("onStatus"), Number(0.0), Null, Obj(publish)] else {
    fail("publish response")
  }
  assert_eq(publish.get("code"), Some(Str("NetStream.Publish.Start")))
}
