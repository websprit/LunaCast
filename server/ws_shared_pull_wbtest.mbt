///|
async test "two QMUX viewers share one upstream request and keep independent rendezvous deadlines" {
  let rt = fetch_test_worker(b'\x00')
  let ctx = new_mirror_ctx()
  let owner = QmuxTestSocket::new()
  let first = QmuxTestSocket::new()
  let second = QmuxTestSocket::new()
  let track = repair_test_track
  @async.with_task_group(group => {
    let source = owner.open(rt, ctx, group)
    owner.request(
      PublishNamespace(request_id=0UL, prefix=track.track_ns, params=[]),
    )
    assert_true(owner.response() is RequestOk(..))
    let a = first.open(rt, ctx, group)
    let b = second.open(rt, ctx, group)
    let wait = fn(duration) {
      @wire.Subscribe(request_id=0UL, track~, params=[
        { ptype: @wire.param_rendezvous_timeout, value: VarInt(duration), },
      ])
    }
    first.request(wait(10000UL))
    assert_true(owner.response(sid=1UL) is Subscribe(..))
    let pull = source.upstream_pulls[0]
    second.request(wait(20000UL))
    @async.with_timeout(2000, () => {
      while pull.waiters.length() < 2 {
        @async.sleep(1)
      }
    })
    assert_eq(source.upstream_pulls.length(), 1)
    assert_eq(pull.waiters.length(), 2)
    let deadline = pull.waiters[0].retry.unwrap().wait.deadline_ms
    pull.expire_waiters(
      rt.relay,
      deadline.reinterpret_as_int64() * 1000L,
      peer => rt.find_conn_by_peer(peer),
      rt.ws_peers,
    )
    assert_true(
      first.response() is RequestError(error_code~, ..) &&
      error_code == @wire.req_err_timeout,
    )
    assert_true(rt.relay.subscription_track(a.peer_id, 0UL) is None)
    assert_eq(rt.relay.subscription_track(b.peer_id, 0UL), Some(track))
    owner.request(
      SubscribeOk(track_alias=5UL, params=[], track_properties=[]),
      sid=1UL,
    )
    assert_true(second.response() is SubscribeOk(..))
    assert_true(source.upstream_pulls.is_empty())
    assert_true(a.req_streams.is_empty())
    assert_eq(rt.relay.track_subscriber_count(pull.track_id), 1)
    first.finish()
    second.finish()
    owner.finish()
  })
  assert_eq(rt.relay.external_peer_count(), 0)
}
