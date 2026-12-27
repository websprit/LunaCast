# `websprit/lunacast/msf`

MOQ Streaming Format (`draft-ietf-moq-msf-02`) catalog codec, strict validator, `deltaUpdate` engine, `CatalogAggregator`, GZIP (`0x78`), and `eventtimeline` / `mediatimeline` codecs.

- **Targets**: `native`, `wasm-gc` (100% Sans-I/O)

## Example

```mbt check
///|
test "create, validate, and round-trip an MSF draft-02 catalog" {
  let video = @msf.MsfTrack::video(
    "video-720p",
    codec="avc1.42001f",
    bitrate=1_500_000L,
    framerate=30.0,
    track_ns="room/demo/alice",
    width=1280L,
    height=720L,
    alt_group=1L,
  )
  let catalog = @msf.MsfCatalog::new([video], generated_at_ms=1_000L)
  assert_true(@msf.validate_catalog(catalog) is Ok(_))

  let json = @msf.encode_catalog(catalog)
  match @msf.decode_catalog(json) {
    @msf.Independent(decoded) => assert_eq(decoded.tracks().length(), 1)
    @msf.Delta(_) => fail("expected independent catalog")
  }
}
```
