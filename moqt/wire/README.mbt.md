# `websprit/lunacast/moqt/wire`

IETF MOQT `draft-23` wire codecs: full 64-bit `vi64` varints, control messages, Range Filters (`0x25–0x29`), Authorization Token codecs, zero-copy `SubgroupReader` / `FetchReader`, and Object Datagrams.

- **Targets**: `native`, `wasm-gc` (100% Sans-I/O)

## Example

```mbt check
///|
test "MOQT draft-23 varint and control message round-trip" {
  assert_eq(@wire.decode_varint(b"\x2a"[:]), Some((42UL, 1)))
  let setup = @wire.ControlMsg::Setup([
    @wire.KeyValuePair::BytesPair(
      @wire.setup_opt_moqt_implementation, b"lunacast-doc",
    ),
  ])
  let raw = @wire.encode_control_msg(setup)
  match @wire.decode_control_msg(raw[:]) {
    Some((decoded, consumed)) => {
      assert_eq(decoded, setup)
      assert_eq(consumed, raw.length())
    }
    None => fail("expected complete SETUP message")
  }
}
```
