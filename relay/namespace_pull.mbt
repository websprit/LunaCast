///|
/// Check prefix availability without creating a TrackHub. A held SUBSCRIBE
/// can start an upstream request as soon as the namespace is announced.
///
/// ```mbt test
/// test {
///   let relay = @relay.RelayEngine::new()
///   let owner = relay.add_peer().unwrap()
///   let viewer = relay.add_peer().unwrap()
///   let prefix : @wire.TrackNamespace = { parts: [b"news"], }
///   let child : @wire.TrackNamespace = { parts: [b"news", b"live"], }
///   assert_false(relay.has_namespace_publisher(child, viewer))
///   assert_true(relay.publish_namespace(owner, prefix, _ => ()))
///   assert_true(relay.has_namespace_publisher(child, viewer))
///   assert_false(relay.has_namespace_publisher(child, owner))
///   assert_true(relay.unpublish_namespace(owner, prefix, _ => ()))
///   assert_false(relay.has_namespace_publisher(child, viewer))
/// }
/// ```
pub fn RelayEngine::has_namespace_publisher(
  self : RelayEngine,
  ns : @wire.TrackNamespace,
  exclude : PeerId,
) -> Bool {
  if self.ns_trie.pub_count == 0 || is_forbidden_relay_namespace(ns) {
    return false
  }
  let require_internal = is_system_lunacast_namespace(ns)
  let mut node = self.ns_trie.root
  let mut i = 0
  while true {
    for peer in node.publishers {
      if peer != exclude &&
        self.peers.get(peer.key) is Some(ps) &&
        (!require_internal || ps.is_internal) {
        return true
      }
    }
    guard i < ns.parts.length() && node.children.get(ns.parts[i]) is Some(child) else {
      return false
    }
    node = child
    i += 1
  } nobreak {
    false
  }
}

///|
/// Eligible upstream sources for an unbound, subscribed track. Exclude
/// viewers of the same track and deduplicate overlapping announcements.
/// Once a publisher is bound, another viewer reuses that subscription.
///
/// ```mbt test
/// test {
///   let engine = @relay.RelayEngine::new()
///   assert_eq(engine.pending_pull_publishers(@relay.TrackId::invalid()), [])
/// }
/// ```
pub fn RelayEngine::pending_pull_publishers(
  self : RelayEngine,
  id : TrackId,
) -> Array[PeerId] {
  guard self.tracks.get(id.key) is Some(hub) &&
    !hub.publisher_bound &&
    hub.upstream_subscribed &&
    !hub.subs.is_empty() else {
    return []
  }
  let ns = hub.full_name.track_ns
  let internal = is_system_lunacast_namespace(ns)
  let owners = self.ns_trie.match_publishers(ns)
  owners.retain(peer => {
    self.peers.get(peer.key) is Some(ps) &&
    (!internal || ps.is_internal) &&
    !hub.subs.any(sub => sub.peer_id == peer)
  })
  owners
}

///|
/// Shared helper finding the longest-prefix live upstream publisher other than `exclude_peer`.
fn RelayEngine::find_upstream_publisher(
  self : RelayEngine,
  track_ns : @wire.TrackNamespace,
  exclude_peer : PeerId,
) -> PeerId {
  let require_internal = is_system_lunacast_namespace(track_ns)
  let pubs = self.ns_trie.match_publishers(track_ns)
  for i = 0; i < pubs.length(); i = i + 1 {
    if pubs[i] != exclude_peer && self.peers.get(pubs[i].key) is Some(ps) {
      if !require_internal || ps.is_internal {
        return pubs[i]
      }
    }
  }
  PeerId::invalid()
}

///|
/// Ensure an upstream `SUBSCRIBE` is active when at least one non-paused subscriber exists.
fn RelayEngine::sync_upstream_subscription(
  self : RelayEngine,
  tid : TrackId,
  hub : TrackHub,
  exclude_peer : PeerId,
  preferred_filter : @wire.LocationFilter,
  on_upstream : (UpstreamAction) -> Unit,
) -> Bool {
  let mut has_active_sub = false
  for i = 0; i < hub.subs.length(); i = i + 1 {
    if !hub.subs[i].paused && !hub.subs[i].sfu_congestion_paused {
      has_active_sub = true
      break
    }
  }
  if !has_active_sub {
    return false
  }
  if hub.publisher_bound || hub.upstream_subscribed {
    return true
  }
  let upstream = if hub.publisher_peer.is_valid() {
    hub.publisher_peer
  } else {
    self.find_upstream_publisher(hub.full_name.track_ns, exclude_peer)
  }
  if upstream.is_valid() {
    hub.publisher_peer = upstream
    hub.upstream_subscribed = true
    on_upstream(
      SubscribeUpstream(
        peer=upstream,
        track_id=tid,
        track=hub.full_name,
        filter=preferred_filter,
      ),
    )
  }
  false
}
