# `websprit/lunacast/cid`

8-byte two-level encrypted routing Connection ID (`SplitMix64`, bit-for-bit isomorphic with `bpf/cid_reuseport.c`) for stateless L4 Node + Worker routing and QUIC connection migration.

- **Targets**: `native`, `wasm-gc` (100% Sans-I/O)
- **Layout**: `Rot(3b) | Chk5(5b) | ObfNodeId(16b) | ObfWorkerSlot(8b) | Nonce(32b)`

## Example

```mbt check
///|
test "encode and decode an 8-byte routing CID" {
  let secret = @cid.CidSecret::new(
    0x1234_5678_9ABC_DEF0UL,
    config_rotation=b'\x01',
  )
  let cid = @cid.try_encode_cid(42, b'\x03', secret, b"\x11\x22\x33\x44"[:])
  assert_eq(cid.length(), @cid.cid_len)
  match @cid.decode_cid(cid[:], secret) {
    Some(target) => {
      assert_eq(target.node_id, 42)
      assert_eq(target.worker_slot, b'\x03')
      assert_eq(target.config_rotation, b'\x01')
    }
    None => fail("expected valid CID")
  }
}
```
