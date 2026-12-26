///|
test "len32 accepts empty input, empty frames and arbitrary split points" {
  let empty = @client.FrameSplitter::new(Len32)
  assert_true(empty.flush().is_empty())
  assert_eq(empty.input_error(), None)
  let input = b"\x00\x00\x00\x03one\x00\x00\x00\x00\x00\x00\x00\x03two"
  for n in 0..<=input.length() {
    let reader = @client.FrameSplitter::new(Len32)
    let items = reader.feed(input[:n]) + reader.feed(input[n:])
    assert_true(reader.flush().is_empty())
    assert_eq(reader.input_error(), None)
    assert_eq(items.map(x => x.0), [b"one", b"", b"two"])
  }
}

///|
test "len32 rejects partial headers and payloads only at EOF" {
  let valid = b"\x00\x00\x00\x03one"
  for n in 1..<valid.length() {
    let reader = @client.FrameSplitter::new(Len32)
    let frames = reader.feed((valid + valid[:n].to_owned())[:])
    assert_eq(frames, [(b"one", true)])
    assert_eq(reader.input_error(), None)
    assert_true(reader.flush().is_empty())
    let message = reader.input_error().unwrap()
    assert_true(message.contains("byte 7"))
    if n < 4 {
      assert_true(message.contains("header"))
      assert_true(message.contains("expected 4 bytes, got \{n}"))
    } else {
      assert_true(message.contains("payload"))
      assert_true(message.contains("expected 3 bytes, got \{n - 4}"))
    }
    assert_true(reader.flush().is_empty())
    assert_eq(reader.input_error(), Some(message))
  }
}

///|
test "len32 refuses oversize and high-bit lengths without resynchronizing" {
  let good = b"\x00\x00\x00\x01a"
  for bad in [b"\x01\x00\x00\x01", b"\x80\x00\x00\x00", b"\xff\xff\xff\xff"] {
    let reader = @client.FrameSplitter::new(Len32)
    assert_eq(reader.feed((good + bad + good)[:]), [(b"a", true)])
    let error = reader.input_error().unwrap()
    assert_true(error.contains("length at byte 5"))
    assert_true(reader.feed(good[:]).is_empty())
    assert_true(reader.flush().is_empty())
    assert_eq(reader.input_error(), Some(error))
  }
}

///|
test "len32 accepts the 16 MiB limit split across CLI reads" {
  let reader = @client.FrameSplitter::new(Len32)
  assert_true(reader.feed(b"\x01\x00\x00\x00"[:]).is_empty())
  let block = Bytes::make(16_384, b'\x61')
  for _ in 0..<1023 {
    assert_true(reader.feed(block[:]).is_empty())
  }
  let last = reader.feed(block[:])
  assert_eq(last.length(), 1)
  assert_eq(last[0].0.length(), 16_777_216)
  assert_true(reader.flush().is_empty())
  assert_eq(reader.input_error(), None)
}
