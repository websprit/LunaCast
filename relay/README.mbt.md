# `websprit/lunacast/relay`

Zero-copy Sans-I/O MoQ Relay core: generational `SlotMap` routing, `NamespaceTrie` prefix matching, bounded LRU+TTL `TrackCache`, two-level `PeerPacer` congestion shedding (with SVC `LID+TID` & `altGroup` atomic track rebinding), and Range Filter evaluation.

- **Targets**: `native`, `wasm-gc` (100% Sans-I/O)

## Example

```mbt check
///|
test "RelayEngine peer lifecycle and generational SlotMap" {
  let engine = @relay.RelayEngine::new()
  let pub_peer = engine.add_peer()
  let sub_peer = engine.add_peer()
  assert_true(pub_peer is Some(_))
  assert_true(sub_peer is Some(_))
  assert_eq(engine.stats().active_peers, 2)

  let range = @relay.ResolvedRange::all()
  assert_true(range.matches(1UL, 0UL))
  let budget = @relay.GlobalCacheBudget::new(1_048_576L)
  assert_eq(budget.cap_bytes(), 1_048_576L)
}
```
