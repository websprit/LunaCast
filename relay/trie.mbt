///|
/// Bounded control-plane `NamespaceTrie` for MOQT prefix routing (`PUBLISH_NAMESPACE`,
/// `SUBSCRIBE_NAMESPACE`, `SUBSCRIBE_TRACKS`, and `SUBSCRIBE` publisher lookup).
///
/// Cold-path only: never touched during media object fan-out. Enforces hard entry caps,
/// rejects the reserved `[b"."]` namespace (`draft-23` §2.4.3), and prunes empty branches.

///|
#valtype
#derive(Eq, Debug)
pub(all) struct NsSubscriber {
  peer : PeerId
  request_id : UInt64
  is_subscribe_tracks : Bool
}

///|
priv struct TrieNode {
  children : Map[Bytes, TrieNode]
  publishers : Array[PeerId]
  subscribers : Array[NsSubscriber]
}

///|
fn TrieNode::new() -> TrieNode {
  { children: Map([]), publishers: [], subscribers: [], }
}

///|
fn TrieNode::is_empty(self : TrieNode) -> Bool {
  self.children.is_empty() &&
  self.publishers.is_empty() &&
  self.subscribers.is_empty()
}

///|
/// Prefix tree indexed by `TrackNamespace.parts` (`Array[Bytes]`) with bounded capacity.
pub struct NamespaceTrie {
  priv root : TrieNode
  priv max_entries : Int32
  priv mut pub_count : Int32
  priv mut sub_count : Int32
}

///|
pub fn NamespaceTrie::new(max_entries~ : Int32 = 4_096) -> NamespaceTrie {
  let cap = if max_entries <= 0 { 1 } else { max_entries }
  { root: TrieNode::new(), max_entries: cap, pub_count: 0, sub_count: 0, }
}

///|
pub fn NamespaceTrie::publisher_count(self : NamespaceTrie) -> Int32 {
  self.pub_count
}

///|
pub fn NamespaceTrie::subscriber_count(self : NamespaceTrie) -> Int32 {
  self.sub_count
}

///|
fn NamespaceTrie::descend_or_create(
  self : NamespaceTrie,
  prefix : @wire.TrackNamespace,
) -> TrieNode? {
  if prefix.parts.length() > @wire.max_namespace_fields {
    return None
  }
  let mut cur = self.root
  for i = 0; i < prefix.parts.length(); i = i + 1 {
    let seg = prefix.parts[i]
    match cur.children.get(seg) {
      Some(next) => cur = next
      None => {
        let next = TrieNode::new()
        cur.children.set(seg, next)
        cur = next
      }
    }
  }
  Some(cur)
}

///|
/// Register a publisher namespace announcement (`PUBLISH_NAMESPACE`).
/// Rejects reserved `[b"."]`, duplicates, and entries exceeding `max_entries`.
pub fn NamespaceTrie::register_publisher(
  self : NamespaceTrie,
  prefix : @wire.TrackNamespace,
  peer : PeerId,
) -> Bool {
  if @wire.is_reserved_dot_namespace(prefix) {
    return false
  }
  if self.pub_count + self.sub_count >= self.max_entries {
    return false
  }
  guard self.descend_or_create(prefix) is Some(node) else { return false }
  for i = 0; i < node.publishers.length(); i = i + 1 {
    if node.publishers[i] == peer {
      return false
    }
  }
  node.publishers.push(peer)
  self.pub_count += 1
  true
}

///|
/// Remove a publisher namespace announcement and prune now-empty branches.
pub fn NamespaceTrie::unregister_publisher(
  self : NamespaceTrie,
  prefix : @wire.TrackNamespace,
  peer : PeerId,
) -> Bool {
  let removed = remove_pub_rec(self.root, prefix.parts, 0, peer)
  if removed {
    self.pub_count -= 1
  }
  removed
}

///|
fn remove_pub_rec(
  node : TrieNode,
  parts : Array[Bytes],
  depth : Int32,
  peer : PeerId,
) -> Bool {
  if depth == parts.length() {
    for i = 0; i < node.publishers.length(); i = i + 1 {
      if node.publishers[i] == peer {
        ignore(node.publishers.remove(i))
        return true
      }
    }
    return false
  }
  let seg = parts[depth]
  match node.children.get(seg) {
    None => false
    Some(child) => {
      let removed = remove_pub_rec(child, parts, depth + 1, peer)
      if removed && child.is_empty() {
        node.children.remove(seg)
      }
      removed
    }
  }
}

///|
/// Register a namespace prefix subscriber (`SUBSCRIBE_NAMESPACE` or `SUBSCRIBE_TRACKS`).
pub fn NamespaceTrie::register_subscriber(
  self : NamespaceTrie,
  prefix : @wire.TrackNamespace,
  peer : PeerId,
  request_id : UInt64,
  is_subscribe_tracks~ : Bool = false,
) -> Bool {
  if @wire.is_reserved_dot_namespace(prefix) {
    return false
  }
  if self.pub_count + self.sub_count >= self.max_entries {
    return false
  }
  guard self.descend_or_create(prefix) is Some(node) else { return false }
  for i = 0; i < node.subscribers.length(); i = i + 1 {
    let cur = node.subscribers[i]
    if cur.peer == peer && cur.request_id == request_id {
      return false
    }
  }
  node.subscribers.push({ peer, request_id, is_subscribe_tracks, })
  self.sub_count += 1
  true
}

///|
/// Unregister a namespace subscriber and prune empty branches.
pub fn NamespaceTrie::unregister_subscriber(
  self : NamespaceTrie,
  prefix : @wire.TrackNamespace,
  peer : PeerId,
  request_id : UInt64,
) -> Bool {
  let removed = remove_sub_rec(self.root, prefix.parts, 0, peer, request_id)
  if removed {
    self.sub_count -= 1
  }
  removed
}

///|
fn remove_sub_rec(
  node : TrieNode,
  parts : Array[Bytes],
  depth : Int32,
  peer : PeerId,
  request_id : UInt64,
) -> Bool {
  if depth == parts.length() {
    for i = 0; i < node.subscribers.length(); i = i + 1 {
      let cur = node.subscribers[i]
      if cur.peer == peer && cur.request_id == request_id {
        ignore(node.subscribers.remove(i))
        return true
      }
    }
    return false
  }
  let seg = parts[depth]
  match node.children.get(seg) {
    None => false
    Some(child) => {
      let removed = remove_sub_rec(child, parts, depth + 1, peer, request_id)
      if removed && child.is_empty() {
        node.children.remove(seg)
      }
      removed
    }
  }
}

///|
/// Find all publishers matching `track_ns`, ordered from longest-prefix match to root.
pub fn NamespaceTrie::match_publishers(
  self : NamespaceTrie,
  track_ns : @wire.TrackNamespace,
) -> Array[PeerId] {
  if @wire.is_reserved_dot_namespace(track_ns) {
    return []
  }
  let chain : Array[TrieNode] = [self.root]
  let mut cur = self.root
  for i = 0; i < track_ns.parts.length(); i = i + 1 {
    match cur.children.get(track_ns.parts[i]) {
      Some(next) => {
        chain.push(next)
        cur = next
      }
      None => break
    }
  }
  let out : Array[PeerId] = []
  let mut d = chain.length() - 1
  while d >= 0 {
    let pubs = chain[d].publishers
    for i = 0; i < pubs.length(); i = i + 1 {
      let p = pubs[i]
      let mut seen = false
      for j = 0; j < out.length(); j = j + 1 {
        if out[j] == p {
          seen = true
          break
        }
      }
      if !seen {
        out.push(p)
      }
    }
    d -= 1
  }
  out
}

///|
/// Find all namespace subscribers whose subscribed prefix covers `announced_ns`.
/// Invokes `on_match(subscriber, suffix)` with the suffix relative to the subscriber's prefix.
pub fn NamespaceTrie::match_subscribers(
  self : NamespaceTrie,
  announced_ns : @wire.TrackNamespace,
  on_match : (NsSubscriber, @wire.TrackNamespace) -> Unit,
) -> Unit {
  if @wire.is_reserved_dot_namespace(announced_ns) {
    return
  }
  let mut cur = self.root
  let parts = announced_ns.parts
  for i = 0; i < cur.subscribers.length(); i = i + 1 {
    on_match(cur.subscribers[i], announced_ns)
  }
  for depth = 0; depth < parts.length(); depth = depth + 1 {
    match cur.children.get(parts[depth]) {
      None => break
      Some(next) => {
        cur = next
        if !cur.subscribers.is_empty() {
          let suffix_parts : Array[Bytes] = []
          for k = depth + 1; k < parts.length(); k = k + 1 {
            suffix_parts.push(parts[k])
          }
          let suffix : @wire.TrackNamespace = { parts: suffix_parts, }
          for i = 0; i < cur.subscribers.length(); i = i + 1 {
            on_match(cur.subscribers[i], suffix)
          }
        }
      }
    }
  }
}

///|
/// List every existing announced namespace under `prefix`, emitting `(suffix, peer)`.
pub fn NamespaceTrie::each_published_under(
  self : NamespaceTrie,
  prefix : @wire.TrackNamespace,
  on_found : (@wire.TrackNamespace, PeerId) -> Unit,
) -> Unit {
  if @wire.is_reserved_dot_namespace(prefix) {
    return
  }
  let mut cur = self.root
  for i = 0; i < prefix.parts.length(); i = i + 1 {
    match cur.children.get(prefix.parts[i]) {
      Some(next) => cur = next
      None => return
    }
  }
  let path : Array[Bytes] = []
  collect_subtree_pubs(cur, path, on_found)
}

///|
fn collect_subtree_pubs(
  node : TrieNode,
  path : Array[Bytes],
  on_found : (@wire.TrackNamespace, PeerId) -> Unit,
) -> Unit {
  if !node.publishers.is_empty() {
    let suffix : @wire.TrackNamespace = { parts: path.copy(), }
    for i = 0; i < node.publishers.length(); i = i + 1 {
      on_found(suffix, node.publishers[i])
    }
  }
  node.children.each(fn(seg, child) {
    path.push(seg)
    collect_subtree_pubs(child, path, on_found)
    ignore(path.pop())
  })
}

///|
/// Remove every publisher and subscriber entry belonging to `peer` and prune empty branches.
pub fn NamespaceTrie::remove_peer(
  self : NamespaceTrie,
  peer : PeerId,
  on_unpublished : (@wire.TrackNamespace) -> Unit,
) -> Unit {
  let path : Array[Bytes] = []
  let (removed_pubs, removed_subs) = prune_peer_rec(
    self.root,
    path,
    peer,
    on_unpublished,
  )
  self.pub_count -= removed_pubs
  self.sub_count -= removed_subs
}

///|
fn prune_peer_rec(
  node : TrieNode,
  path : Array[Bytes],
  peer : PeerId,
  on_unpublished : (@wire.TrackNamespace) -> Unit,
) -> (Int32, Int32) {
  let mut rp = 0
  let mut rs = 0
  let mut i = 0
  while i < node.publishers.length() {
    if node.publishers[i] == peer {
      ignore(node.publishers.remove(i))
      rp += 1
      on_unpublished({ parts: path.copy(), })
    } else {
      i += 1
    }
  }
  let mut j = 0
  while j < node.subscribers.length() {
    if node.subscribers[j].peer == peer {
      ignore(node.subscribers.remove(j))
      rs += 1
    } else {
      j += 1
    }
  }
  let empty_keys : Array[Bytes] = []
  node.children.each(fn(seg, child) {
    path.push(seg)
    let (cp, cs) = prune_peer_rec(child, path, peer, on_unpublished)
    rp += cp
    rs += cs
    ignore(path.pop())
    if child.is_empty() {
      empty_keys.push(seg)
    }
  })
  for k = 0; k < empty_keys.length(); k = k + 1 {
    node.children.remove(empty_keys[k])
  }
  (rp, rs)
}
