///|
/// Only the QMUX session's writer drains its action list. Cross-transport
/// callbacks enqueue a wakeup, never an overlapping send.
fn ActiveWsPeer::fail_pull(
  self : ActiveWsPeer,
  rt : WorkerRuntime,
  pull : UpstreamPull,
  now_us : Int64,
  code : UInt64,
  reason : Bytes,
  details~ : Array[@wire.KeyValuePair] = [],
) -> Unit {
  let find = fn(peer : @relay.PeerId) { rt.find_conn_by_peer(peer) }
  if retryable_pull_error(code) &&
    pull.retry(self.peer_id, rt.ws_peers, rt.relay, now_us, find, refusal=code) {
    return
  }
  fail_upstream_pull(
    pull,
    code,
    reason,
    rt.relay,
    now_us,
    find,
    ws_peers=rt.ws_peers,
    details~,
    on_ws_pull_err=(peer, sid, c, msg, d) => {
      rt.deliver_pull_err_any(peer, sid, c, msg, d)
    },
  )
}

///|
fn ActiveWsPeer::end_pending_pull(
  self : ActiveWsPeer,
  rt : WorkerRuntime,
  sid : UInt64,
  now_us : Int64,
  code~ : UInt64 = @wire.req_err_unavailable,
  reason~ : Bytes = b"upstream request closed",
  details~ : Array[@wire.KeyValuePair] = [],
) -> Unit {
  for i, pull in self.upstream_pulls {
    if pull.srv_bsid == sid {
      ignore(self.upstream_pulls.remove(i))
      self.fail_pull(rt, pull, now_us, code, reason, details~)
      return
    }
  }
}

///|
fn ActiveWsPeer::tick_pulls(
  self : ActiveWsPeer,
  rt : WorkerRuntime,
  now_us : Int64,
) -> Unit {
  if self.upstream_pulls.is_empty() {
    return
  }
  let find = fn(peer : @relay.PeerId) { rt.find_conn_by_peer(peer) }
  let now_ms = (now_us / 1000L).reinterpret_as_uint64()
  let mut i = 0
  while i < self.upstream_pulls.length() {
    let pull = self.upstream_pulls[i]
    if pull.routes.primary == self.peer_id {
      pull.expire_waiters(rt.relay, now_us, find, rt.ws_peers)
      if pull.orphaned(rt.relay) {
        ignore(self.upstream_pulls.remove(i))
        ignore(self.moqt.cancel_request(pull.srv_bsid))
        pull.cancel_remaining(now_us, find, rt.ws_peers)
        continue
      }
    }
    if now_ms >= pull.deadline_ms {
      ignore(self.upstream_pulls.remove(i))
      ignore(self.moqt.cancel_request(pull.srv_bsid))
      self.fail_pull(
        rt, pull, now_us, @wire.req_err_timeout, b"upstream subscribe timed out",
      )
    } else if now_ms >= pull.routes.retry_ms &&
      pull.retry(self.peer_id, rt.ws_peers, rt.relay, now_us, find, silent=true) {
      ignore(self.upstream_pulls.remove(i))
      ignore(self.moqt.cancel_request(pull.srv_bsid))
    } else {
      i += 1
    }
  }
}
