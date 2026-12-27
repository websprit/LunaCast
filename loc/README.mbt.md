# `websprit/lunacast/loc`

Zero-allocation Low Overhead Media Container (`draft-ietf-moq-loc-05`) metadata encoder/scanner (`#valtype LocFastMeta`, RFC 9626 Video Frame Marking `0x09`, RFC 6464 Audio Level `0x0C`, `IMMUTABLE_PROPERTIES 0x0B`, and Private Properties `0x0A`).

- **Targets**: `native`, `wasm-gc` (100% Sans-I/O)

## Example

```mbt check
///|
test "build and inspect LOC FastMeta without payload decryption" {
  let mark = @loc.frame_marking_byte0(
    start_of_frame=true,
    end_of_frame=true,
    independent=true,
    discardable=false,
    temporal_id=b'\x00',
  )
  let meta = @loc.LocFastMeta::build(
    timescale=90_000UL,
    timestamp=180_000UL,
    marking=Bytes::make(1, mark)[:],
    audio_level=b'\x94',
  )
  assert_true(meta.is_independent())
  assert_false(meta.is_discardable())
  assert_true(meta.voice_activity())
  assert_eq(meta.timestamp_us(), Some(2_000_000UL))
}
```
