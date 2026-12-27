# `websprit/lunacast/wasm_sdk`

Zero-host-import Wasm-GC browser SDK (`web/lunacast_wasm.wasm`) reusing `moqt/wire`, `moqt/session`, `loc`, and `msf`, with a 500 ppm `SlewClock`, `SharedSyncPlayhead`, `EventTimeline`, `SubgroupAborted`, and scalar ABI bridge.

- **Targets**: `native`, `wasm-gc` (100% Sans-I/O)

## Example

```mbt check
///|
test "LunaClient handshake and 500 ppm SlewClock playhead" {
  let client = @wasm_sdk.LunaClient::new(target_buffer_ms=40L)
  let setup_bytes = client.start_handshake()
  assert_true(setup_bytes.length() > 0)

  let playhead = @wasm_sdk.SharedSyncPlayhead::new(target_buffer_ms=40L)
  let sched = playhead.schedule_frame(
    1_000_000L,
    1_000_000L,
    is_audio=true,
    is_keyframe=true,
  )
  assert_true(sched is @wasm_sdk.RenderAt(..))
}
```
