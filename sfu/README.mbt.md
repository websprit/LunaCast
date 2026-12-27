# `websprit/lunacast/sfu`

Sans-I/O conferencing intelligence layer: `ActiveSpeakerObserver`, `DynacastController`, water-filling `PeerBandwidthAllocator`, keyframe-aligned `SimulcastSwitcher`, and `RoomManager` with automatic MSF catalog synthesis.

- **Targets**: `native`, `wasm-gc` (100% Sans-I/O)

## Example

```mbt check
///|
test "RoomManager participant lifecycle and simulcast profile inference" {
  let rooms = @sfu.RoomManager::new()
  assert_true(
    rooms.join_participant("standup", "alice", now_ms=1_000UL) is Ok(_),
  )
  assert_eq(rooms.participant_count("standup"), 1)
  assert_true(rooms.has_participant("standup", "alice"))

  let (bitrate, w, h, alt_group) = @sfu.infer_simulcast_video_profile(
    "video-1080p",
  )
  assert_eq(bitrate, 2_500_000L)
  assert_eq(w, 1920L)
  assert_eq(h, 1080L)
  assert_eq(alt_group, 1L)
}
```
