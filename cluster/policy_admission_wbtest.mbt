///|
test "route churn cannot displace a security delta needed for admission" {
  let store = ClusterStateStore::new(local_node=1, max_pending_deltas=16)
  for i = 0; i < 16; i = i + 1 {
    store.push_delta(
      RouteWithdrawn(namespace_prefix={ parts: [b"room"], }, origin_node=2),
    )
  }
  ignore(
    store.upsert_revocation({
      subject: "room/board/alice",
      revoke_below_gen: 2L,
      revision: 1UL,
      lease_until_ms: 2000UL,
    }),
  )
  let mut seen = false
  for delta in store.take_deltas() {
    if delta is SubjectRevoked(rv) && rv.revoke_below_gen == 2L {
      seen = true
    }
  }
  assert_true(seen)
  assert_true(store.take_deltas().is_empty())
}
