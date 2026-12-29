///|
async test "seek on mixed audio and video group spaces retains target video" {
  let dir = @fs.tmpdir(prefix="lunacast-archive-seek")
  defer @fs.rmdir(dir, recursive=true, allow_missing=true)
  let path = "\{dir}/mixed.moqa"
  let w = @archive.MoqaFileWriter::create(path)
  let v : @archive.MoqaRecord = {
    track_key: "room/demo/alice/video",
    group_id: 1UL,
    subgroup_id: 0UL,
    object_id: 0UL,
    arrival_ms: 1000UL,
    properties: b"",
    payload: b"first video frame",
  }
  let a = {
    ..v,
    track_key: "room/demo/alice/audio",
    group_id: 101UL,
    arrival_ms: 1020UL,
    payload: b"a1",
  }
  w.append_record(v)
  w.append_record(a)
  w.append_record({
    ..v,
    group_id: 2UL,
    arrival_ms: 2000UL,
    payload: b"second video frame",
  })
  w.append_record({ ..a, group_id: 151UL, arrival_ms: 2020UL, payload: b"a2", })
  w.append_record({
    ..v,
    group_id: 3UL,
    arrival_ms: 3000UL,
    payload: b"third video frame",
  })
  let tl_path = w.close_and_finalize()
  let mt = @archive.read_media_timeline_file(tl_path)
  let start_group = mt.seek_by_media_time_ms(1050L).unwrap().group_id
  let rows = @archive.filter_moqa_records_from_group(
    @archive.read_moqa_file(path),
    start_group~,
  )
  let video : Array[UInt64] = []
  for r in rows {
    if r.track_key == v.track_key {
      video.push(r.group_id)
    }
  }
  assert_eq(start_group, 2UL)
  assert_eq(video, [2UL, 3UL])
  let timelines = @archive.moqa_track_timelines(@archive.read_moqa_file(path))
  assert_eq(timelines[v.track_key], mt)
  assert_eq(
    timelines[a.track_key].seek_by_media_time_ms(1050L).unwrap().group_id,
    151UL,
  )
  assert_eq(
    timelines[v.track_key].seek_by_media_time_ms(1050L).unwrap().group_id,
    2UL,
  )
  assert_eq(timelines[a.track_key].seek_by_media_time_ms(19L), None)
}

///|
async test "a late object survives in arrival order without moving the seek index backwards" {
  let dir = @fs.tmpdir(prefix="lunacast-archive-late")
  defer @fs.rmdir(dir, recursive=true)
  let path = dir + "/late.moqa"
  let writer = @archive.MoqaFileWriter::create(path)
  let first : @archive.MoqaRecord = {
    track_key: "live/alice/video",
    group_id: 10UL,
    subgroup_id: 0UL,
    object_id: 0UL,
    arrival_ms: 1000UL,
    properties: b"",
    payload: b"IDR 10",
  }
  let arrivals = [
    first,
    { ..first, group_id: 11UL, arrival_ms: 1100UL, payload: b"IDR 11", },
    {
      ..first,
      subgroup_id: 1UL,
      object_id: 1UL,
      arrival_ms: 1180UL,
      payload: b"late delta 10",
    },
    { ..first, group_id: 12UL, arrival_ms: 1200UL, payload: b"IDR 12", },
  ]
  for record in arrivals {
    writer.append_record(record)
  }
  let index = writer.close_and_finalize()
  let records = @archive.read_moqa_file(path)
  assert_eq(records, arrivals)
  assert_eq(writer.timeline_entries(), 3UL)
  let timeline = @archive.read_media_timeline_file(index)
  assert_eq(timeline, @archive.moqa_track_timelines(records)[first.track_key])
  for (ms, group) in [(99L, 10UL), (100L, 11UL), (180L, 11UL), (200L, 12UL)] {
    assert_eq(timeline.seek_by_media_time_ms(ms).unwrap().group_id, group)
  }
}
