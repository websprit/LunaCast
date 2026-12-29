///|
test "mesh pulls count viewers per origin and free capacity only at the final release" {
  let pulls = @cascade.MeshPullTable::new(max_entries=2)
  let tr = mk_track([b"studio"], b"camera")
  let mut next = 0UL
  let allocate = fn() {
    next += 2UL
    next
  }
  assert_eq(pulls.acquire(1, tr, allocate), Some((2UL, true)))
  assert_eq(pulls.acquire(2, tr, allocate), Some((4UL, true)))
  assert_eq(pulls.acquire(1, tr, allocate), Some((2UL, false)))
  assert_eq(pulls.release(1, tr), None)
  assert_eq(pulls.length(), 2)
  assert_eq(pulls.acquire(3, tr, allocate), None)
  assert_eq(next, 4UL)
  assert_eq(pulls.release(2, tr), Some(4UL))
  assert_eq(pulls.acquire(3, tr, allocate), Some((6UL, true)))
  assert_eq(pulls.release(1, tr), Some(2UL))
  assert_eq(pulls.release(1, tr), None)
  assert_eq(pulls.acquire(3, tr, allocate), Some((6UL, false)))
  assert_eq(pulls.force_remove(3, tr), Some(6UL))
  assert_eq(pulls.release(3, tr), None)
  assert_eq(pulls.length(), 0)
}
