///|
fn tiny_record() -> MoqaRecord {
  {
    track_key: "a",
    group_id: 3UL,
    subgroup_id: 1UL,
    object_id: 7UL,
    arrival_ms: 50UL,
    properties: b"",
    payload: b"",
  }
}

///|
fn expect_archive_error(
  f : () -> Unit raise ArchiveError,
  expected : String,
) -> Unit raise {
  f() catch {
    ArchiveError(why) => {
      assert_true(why.contains(expected))
      return
    }
  }
  fail("expected a rejection containing \{expected}")
}

///|
test "MOQA checks lengths within this record even when another record follows" {
  let body = encode_moqa_record(tiny_record())
  let first = moqa_magic + body
  assert_eq(decode_moqa_bytes(first[:]), [tiny_record()])
  for
    (bytes, reason) in [
      (b"MOQA", "truncated MOQA header"),
      (b"MOQA\x02\x00\x00\x00", "invalid MOQA magic"),
      (first + b"\x00", "record length"),
      (first[:first.length() - 1].to_owned(), "record body"),
      (moqa_magic + b"\xff\xff\xff\xff", "record body"),
    ] {
    expect_archive_error(() => ignore(decode_moqa_bytes(bytes[:])), reason)
  }
  // For the single ASCII-byte key, properties and payload lengths are at
  // offsets 39 and 43 respectively, relative to the outer length prefix.
  for
    (off, replacement, reason) in [
      (4, b"\x00\x02", "track_key overflows"),
      (6, b"\xff", "invalid UTF-8"),
      (39, b"\x00\x00\x00\x01", "properties length"),
      (39, b"\x7f\xff\xff\xff", "properties length"),
      (43, b"\x00\x00\x00\x01", "payload length"),
    ] {
    let bytes = moqa_magic +
      body[:off].to_owned() +
      replacement +
      body[off + replacement.length():].to_owned() +
      body
    expect_archive_error(() => ignore(decode_moqa_bytes(bytes[:])), reason)
  }
}

///|
test "MOQA uses UTF-8 byte lengths and bounds the complete serialized body" {
  let r = tiny_record()
  let last = { ..r, track_key: String::make(21_845, '音'), }
  let bytes = moqa_magic + encode_moqa_record(last)
  assert_eq(decode_moqa_bytes(bytes[:]), [last])
  expect_archive_error(
    () => {
      ignore(encode_moqa_record({ ..last, track_key: last.track_key + "0", }))
    },
    "65535",
  )
  let large = Bytes::make(max_moqa_record_bytes + 1, 0)
  expect_archive_error(
    () => ignore(encode_moqa_record({ ..r, properties: large, })),
    "component",
  )
  let smaller = Bytes::make(max_moqa_record_bytes / 2, 0)
  expect_archive_error(
    () => {
      ignore(
        encode_moqa_record({ ..r, properties: smaller, payload: smaller, }),
      )
    },
    "record exceeds",
  )
}

///|
test "timeline tolerates a backwards clock without mixing tracks or group bounds" {
  assert_true(moqa_track_timelines([]).is_empty())
  let r = tiny_record()
  let video = { ..r, track_key: "v", arrival_ms: 40UL, }
  let records = [r, video, { ..video, group_id: 4UL, arrival_ms: 60UL, }]
  let index = moqa_track_timelines(records)
  guard index["v"] is @msf.Explicit(entries) else { fail("no timeline") }
  assert_eq(entries.map(e => e.media_pts_ms), [0L, 10L])
  assert_eq(
    filter_moqa_records_from_group(records, track_key_filter="v", end_group=3UL),
    [video],
  )
}

///|
async test "finalizing an index trims blank lines and a split last line and closes the writer once" {
  let dir = @fs.tmpdir(prefix="lunacast-index-")
  defer @fs.rmdir(dir, recursive=true)
  let path = "\{dir}/track.moqa"
  let writer = MoqaFileWriter::create(path)
  assert_eq(writer.moqa_path(), path)
  let sidecar = "\{path}.timeline.ndjson"
  let padding = String::make(16_383, ' ')
  @fs.write_file(sidecar, "\t \r\n\n\{padding}{}\t\r\n\t{} \r")
  let index = writer.close_and_finalize()
  assert_eq(writer.timeline_json_path(), index)
  assert_eq(@fs.read_file(index).text(), "[{},{}]")
  assert_eq(writer.close_and_finalize(), index)
  writer.append_record(tiny_record()) catch {
    ArchiveError(why) => {
      assert_true(why.contains("closed"))
      assert_eq(writer.records_written(), 0UL)
      return
    }
    e => raise e
  }
  fail("append after close succeeded")
}

///|
async test "a directory at the index path makes creation fail and permits retry" {
  let dir = @fs.tmpdir(prefix="lunacast-index-retry-")
  defer @fs.rmdir(dir, recursive=true)
  let path = "\{dir}/retry.moqa"
  let sidecar = "\{path}.timeline.ndjson"
  @fs.mkdir(sidecar)
  let rejected = (Some(MoqaFileWriter::create(path)) catch { _ => None })
    is None
  assert_true(rejected)
  @fs.rmdir(sidecar)
  let writer = MoqaFileWriter::create(path)
  assert_eq(@fs.read_file(writer.close_and_finalize()).text(), "[]")
}

///|
test "BMFF box bounds and CMAF flushing for a zero sample cap" {
  let box = b"\x00\x00\x00\x08free"
  for
    (raw, reason) in [
      (box + b"\x00", "truncated"),
      (box + b"\x00\x00\x00\x07free", "invalid"),
      (box + b"\x7f\xff\xff\xfffree", "invalid"),
    ] {
    expect_archive_error(() => ignore(parse_bmff_top_boxes(raw[:])), reason)
  }
  assert_eq(split_annexb_nalus(b""[:]), [])
  assert_eq(split_annexb_nalus(b"\x65frame"[:]), [b"\x65frame"])
  let muxer = CmafGopMuxer::new(max_samples=0)
  assert_true(muxer.flush_segment() is None)
  let sample : CmafSample = { duration: 1U, data: b"x", is_keyframe: false, }
  assert_true(muxer.push_sample(sample) is None)
  assert_true(muxer.push_sample(sample) is Some(_))
  assert_true(muxer.flush_segment() is Some(_))
  assert_true(muxer.flush_segment() is None)
}
