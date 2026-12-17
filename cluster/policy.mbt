///|
/// Cluster-wide participant revocation (`kick` / `revoke_below_gen`) and data-plane track mute
/// governance records synchronized across `StandaloneDirectory`, `EtcdDirectory`, `RedisDirectory`,
/// and `StaticGossipDirectory`.

///|
/// Default cluster governance policy retention (24 hours, covering room JWT lifetimes).
pub let default_policy_ttl_ms : UInt64 = 86_400_000UL

///|
pub let default_max_policies : Int32 = 16_384

///|
let record_magic_revoke : UInt16 = 0x4C56 // "LV"

///|
let record_magic_mute : UInt16 = 0x4C54 // "LT"

///|
let max_subject_utf8_bytes : Int32 = 256

///|
let max_track_name_bytes : Int32 = 512

///|
/// Monotonic cluster-wide JWT generation floor for `subject`: any session or token for `subject`
/// with `generation < revoke_below_gen` is immediately disconnected and rejected on every node.
#derive(Eq, Debug)
pub(all) struct SubjectRevocation {
  subject : String
  revoke_below_gen : Int64
  revision : UInt64
  lease_until_ms : UInt64
}

///|
/// LWW cluster-wide data-plane mute state for `track` (either a concrete `FullTrackName` or a
/// participant role wildcard `name = "@role:<role>"` under `["room", room_id, uid]`).
#derive(Eq, Debug)
pub(all) struct TrackMuteRecord {
  track : @wire.FullTrackName
  muted : Bool
  revision : UInt64
  lease_until_ms : UInt64
}

///|
pub fn encode_subject_revocation(
  rec : SubjectRevocation,
) -> Bytes raise ClusterError {
  if rec.revoke_below_gen <= 0L {
    raise InvalidConfig("SubjectRevocation revoke_below_gen must be > 0")
  }
  let sub_b = string_to_utf8_bytes(rec.subject)
  if sub_b.is_empty() || sub_b.length() > max_subject_utf8_bytes {
    raise InvalidConfig("SubjectRevocation subject must be 1..256 UTF-8 bytes")
  }
  let buf = Buffer(capacity=28 + sub_b.length())
  write_u16_be(buf, record_magic_revoke)
  write_u64_be(buf, rec.revoke_below_gen.reinterpret_as_uint64())
  write_u64_be(buf, rec.revision)
  write_u64_be(buf, rec.lease_until_ms)
  write_u16_be(buf, sub_b.length().to_uint16())
  buf.write_bytesview(sub_b[:])
  buf.to_bytes()
}

///|
pub fn decode_subject_revocation(
  raw : BytesView,
) -> SubjectRevocation raise ClusterError {
  if raw.length() < 29 {
    raise WireMalformed("SubjectRevocation shorter than 29 bytes")
  }
  if read_u16_be(raw, 0) != record_magic_revoke {
    raise WireMalformed("SubjectRevocation magic mismatch")
  }
  let gen_i = read_u64_be(raw, 2).reinterpret_as_int64()
  if gen_i <= 0L {
    raise WireMalformed("SubjectRevocation revoke_below_gen must be > 0")
  }
  let revision = read_u64_be(raw, 10)
  let lease_until_ms = read_u64_be(raw, 18)
  let slen = read_u16_be(raw, 26).to_int()
  if slen <= 0 || slen > max_subject_utf8_bytes || 28 + slen != raw.length() {
    raise WireMalformed("SubjectRevocation subject length out of bounds")
  }
  let subject = decode_utf8_strict(raw[28:28 + slen])
  { subject, revoke_below_gen: gen_i, revision, lease_until_ms, }
}

///|
pub fn encode_track_mute_record(
  rec : TrackMuteRecord,
) -> Bytes raise ClusterError {
  let parts = rec.track.track_ns.parts
  if parts.is_empty() || parts.length() > 32 {
    raise InvalidConfig("TrackMuteRecord namespace must have 1..32 parts")
  }
  let name = rec.track.name
  if name.is_empty() || name.length() > max_track_name_bytes {
    raise InvalidConfig("TrackMuteRecord track name must be 1..512 bytes")
  }
  let buf = Buffer(capacity=64)
  write_u16_be(buf, record_magic_mute)
  buf.write_byte(if rec.muted { b'\x01' } else { b'\x00' })
  buf.write_byte(parts.length().to_byte())
  write_u64_be(buf, rec.revision)
  write_u64_be(buf, rec.lease_until_ms)
  let mut total_ns = 0
  for i = 0; i < parts.length(); i = i + 1 {
    let p = parts[i]
    if p.is_empty() || total_ns + p.length() > 4096 {
      raise InvalidConfig("invalid TrackMuteRecord namespace tuple length")
    }
    total_ns += p.length()
    write_u16_be(buf, p.length().to_uint16())
    buf.write_bytesview(p[:])
  }
  write_u16_be(buf, name.length().to_uint16())
  buf.write_bytesview(name[:])
  buf.to_bytes()
}

///|
pub fn decode_track_mute_record(
  raw : BytesView,
) -> TrackMuteRecord raise ClusterError {
  if raw.length() < 23 {
    raise WireMalformed("TrackMuteRecord shorter than 23 bytes")
  }
  if read_u16_be(raw, 0) != record_magic_mute {
    raise WireMalformed("TrackMuteRecord magic mismatch")
  }
  let mbyte = raw.unsafe_get(2)
  if mbyte != b'\x00' && mbyte != b'\x01' {
    raise WireMalformed("TrackMuteRecord invalid muted byte")
  }
  let muted = mbyte == b'\x01'
  let part_cnt = raw.unsafe_get(3).to_int()
  if part_cnt <= 0 || part_cnt > 32 {
    raise WireMalformed("TrackMuteRecord namespace must have 1..32 tuples")
  }
  let revision = read_u64_be(raw, 4)
  let lease_until_ms = read_u64_be(raw, 12)
  let parts : Array[Bytes] = Array(capacity=part_cnt)
  let mut off = 20
  let mut total_ns = 0
  for i = 0; i < part_cnt; i = i + 1 {
    let plen = read_u16_be(raw, off).to_int()
    off += 2
    if plen <= 0 || total_ns + plen > 4096 || off + plen > raw.length() {
      raise WireMalformed("TrackMuteRecord tuple out of bounds")
    }
    total_ns += plen
    parts.push(raw[off:off + plen].to_owned())
    off += plen
  }
  let nlen = read_u16_be(raw, off).to_int()
  off += 2
  if nlen <= 0 || nlen > max_track_name_bytes || off + nlen != raw.length() {
    raise WireMalformed("TrackMuteRecord name out of bounds")
  }
  let name = raw[off:off + nlen].to_owned()
  { track: { track_ns: { parts, }, name, }, muted, revision, lease_until_ms, }
}

///|
fn write_hex_bytes_sb(sb : StringBuilder, b : BytesView) -> Unit {
  let hex_chars = b"0123456789abcdef"
  for i = 0; i < b.length(); i = i + 1 {
    let v = b.unsafe_get(i).to_int()
    sb.write_char(hex_chars.unsafe_get(v >> 4).to_int().unsafe_to_char())
    sb.write_char(hex_chars.unsafe_get(v & 0x0F).to_int().unsafe_to_char())
  }
}

///|
/// Canonical collision-free hex KV key suffix for a `subject` string.
pub fn subject_kv_suffix(subject : String) -> String {
  let raw = string_to_utf8_bytes(subject)
  let sb = StringBuilder::StringBuilder(capacity=raw.length() * 2)
  write_hex_bytes_sb(sb, raw[:])
  sb.to_string()
}

///|
/// Canonical collision-free hex KV key suffix for a `FullTrackName`.
pub fn track_kv_suffix(tr : @wire.FullTrackName) -> String {
  let sb = StringBuilder::StringBuilder(capacity=48)
  for i = 0; i < tr.track_ns.parts.length(); i = i + 1 {
    if i > 0 {
      sb.write_char('.')
    }
    write_hex_bytes_sb(sb, tr.track_ns.parts[i][:])
  }
  sb.write_char('~')
  write_hex_bytes_sb(sb, tr.name[:])
  sb.to_string()
}

///|
fn evict_earliest_revocation(arr : Array[SubjectRevocation]) -> Unit {
  if arr.is_empty() {
    return
  }
  let mut victim = 0
  let mut min_exp = arr[0].lease_until_ms
  for i = 1; i < arr.length(); i = i + 1 {
    let exp = arr[i].lease_until_ms
    if exp > 0UL && (min_exp == 0UL || exp < min_exp) {
      min_exp = exp
      victim = i
    }
  }
  ignore(arr.remove(victim))
}

///|
fn evict_earliest_mute(arr : Array[TrackMuteRecord]) -> Unit {
  if arr.is_empty() {
    return
  }
  let mut victim = 0
  let mut min_exp = arr[0].lease_until_ms
  for i = 1; i < arr.length(); i = i + 1 {
    let exp = arr[i].lease_until_ms
    if exp > 0UL && (min_exp == 0UL || exp < min_exp) {
      min_exp = exp
      victim = i
    }
  }
  ignore(arr.remove(victim))
}

///|
/// Upsert a `SubjectRevocation` using a monotonic max-generation semilattice: never downgrades
/// `revoke_below_gen`, and emits `SubjectRevoked` whenever a subject's floor increases.
pub fn ClusterStateStore::upsert_revocation(
  self : ClusterStateStore,
  rec : SubjectRevocation,
) -> Bool raise ClusterError {
  if rec.revoke_below_gen <= 0L {
    raise InvalidConfig("SubjectRevocation revoke_below_gen must be > 0")
  }
  let sub_b = string_to_utf8_bytes(rec.subject)
  if sub_b.is_empty() || sub_b.length() > max_subject_utf8_bytes {
    raise InvalidConfig("SubjectRevocation subject must be 1..256 UTF-8 bytes")
  }
  for i = 0; i < self.revocations.length(); i = i + 1 {
    let cur = self.revocations[i]
    if cur.subject == rec.subject {
      if rec.revoke_below_gen < cur.revoke_below_gen {
        return false
      }
      if rec.revoke_below_gen == cur.revoke_below_gen &&
        rec.revision <= cur.revision &&
        rec.lease_until_ms <= cur.lease_until_ms {
        return false
      }
      let next_rev = if rec.revision > cur.revision {
        rec.revision
      } else {
        cur.revision
      }
      let next_exp = if rec.lease_until_ms == 0UL || cur.lease_until_ms == 0UL {
        0UL
      } else if rec.lease_until_ms > cur.lease_until_ms {
        rec.lease_until_ms
      } else {
        cur.lease_until_ms
      }
      let updated : SubjectRevocation = {
        subject: rec.subject,
        revoke_below_gen: rec.revoke_below_gen,
        revision: next_rev,
        lease_until_ms: next_exp,
      }
      let floor_raised = rec.revoke_below_gen > cur.revoke_below_gen
      self.revocations[i] = updated
      if floor_raised {
        self.push_delta(SubjectRevoked(updated))
      }
      return floor_raised
    }
  }
  if self.revocations.length() >= self.max_policies {
    evict_earliest_revocation(self.revocations)
  }
  self.revocations.push(rec)
  self.push_delta(SubjectRevoked(rec))
  true
}

///|
/// Upsert a `TrackMuteRecord` using Last-Writer-Wins (`revision`) ordering.
pub fn ClusterStateStore::upsert_track_mute(
  self : ClusterStateStore,
  rec : TrackMuteRecord,
) -> Bool raise ClusterError {
  if rec.track.track_ns.parts.is_empty() ||
    rec.track.track_ns.parts.length() > 32 ||
    rec.track.name.is_empty() ||
    rec.track.name.length() > max_track_name_bytes {
    raise InvalidConfig("invalid TrackMuteRecord track name")
  }
  for i = 0; i < self.mutes.length(); i = i + 1 {
    let cur = self.mutes[i]
    if cur.track == rec.track {
      if rec.revision < cur.revision {
        return false
      }
      if rec.revision == cur.revision &&
        cur.muted == rec.muted &&
        rec.lease_until_ms <= cur.lease_until_ms {
        return false
      }
      let changed = cur.muted != rec.muted
      self.mutes[i] = rec
      if changed {
        self.push_delta(TrackMuteChanged(rec))
      }
      return changed
    }
  }
  if self.mutes.length() >= self.max_policies {
    evict_earliest_mute(self.mutes)
  }
  self.mutes.push(rec)
  self.push_delta(TrackMuteChanged(rec))
  true
}

///|
pub fn ClusterStateStore::lookup_revocation(
  self : ClusterStateStore,
  subject : String,
  now_ms : UInt64,
) -> Int64 {
  for i = 0; i < self.revocations.length(); i = i + 1 {
    let r = self.revocations[i]
    if r.subject == subject &&
      (r.lease_until_ms == 0UL || r.lease_until_ms > now_ms) {
      return r.revoke_below_gen
    }
  }
  0L
}

///|
pub fn ClusterStateStore::is_track_muted(
  self : ClusterStateStore,
  track : @wire.FullTrackName,
  now_ms : UInt64,
) -> Bool {
  for i = 0; i < self.mutes.length(); i = i + 1 {
    let m = self.mutes[i]
    if m.track == track &&
      (m.lease_until_ms == 0UL || m.lease_until_ms > now_ms) {
      return m.muted
    }
  }
  false
}

///|
fn ClusterStateStore::expire_stale_policies(
  self : ClusterStateStore,
  now_ms : UInt64,
) -> Unit {
  let mut i = 0
  while i < self.revocations.length() {
    let r = self.revocations[i]
    if r.lease_until_ms > 0UL && r.lease_until_ms <= now_ms {
      ignore(self.revocations.remove(i))
    } else {
      i += 1
    }
  }
  let mut j = 0
  while j < self.mutes.length() {
    let m = self.mutes[j]
    if m.lease_until_ms > 0UL && m.lease_until_ms <= now_ms {
      let expired = self.mutes.remove(j)
      if expired.muted {
        self.push_delta(TrackMuteChanged({ ..expired, muted: false, }))
      }
    } else {
      j += 1
    }
  }
}

///|
pub fn ClusterStateStore::merge_remote_policies(
  self : ClusterStateStore,
  remote_revocations : Array[SubjectRevocation],
  remote_mutes : Array[TrackMuteRecord],
  complete : Bool,
  now_ms : UInt64,
) -> Unit raise ClusterError {
  if remote_revocations.length() > self.max_policies ||
    remote_mutes.length() > self.max_policies {
    raise WireMalformed("security policy snapshot exceeds directory capacity")
  }
  if complete {
    let seen_rev : Map[String, Bool] = Map(
      [],
      capacity=remote_revocations.length(),
    )
    for i = 0; i < remote_revocations.length(); i = i + 1 {
      let r = remote_revocations[i]
      if r.lease_until_ms == 0UL || r.lease_until_ms > now_ms {
        seen_rev[r.subject] = true
      }
    }
    let mut ri = 0
    while ri < self.revocations.length() {
      if !seen_rev.contains(self.revocations[ri].subject) {
        ignore(self.revocations.remove(ri))
      } else {
        ri += 1
      }
    }

    let seen_mute : Map[String, Bool] = Map([], capacity=remote_mutes.length())
    for i = 0; i < remote_mutes.length(); i = i + 1 {
      let m = remote_mutes[i]
      if m.lease_until_ms == 0UL || m.lease_until_ms > now_ms {
        seen_mute[track_kv_suffix(m.track)] = true
      }
    }
    let mut mi = 0
    while mi < self.mutes.length() {
      let cur = self.mutes[mi]
      if !seen_mute.contains(track_kv_suffix(cur.track)) {
        let removed = self.mutes.remove(mi)
        if removed.muted {
          self.push_delta(TrackMuteChanged({ ..removed, muted: false, }))
        }
      } else {
        mi += 1
      }
    }
  }
  for i = 0; i < remote_revocations.length(); i = i + 1 {
    let r = remote_revocations[i]
    if r.lease_until_ms == 0UL || r.lease_until_ms > now_ms {
      ignore(self.upsert_revocation(r))
    }
  }
  for i = 0; i < remote_mutes.length(); i = i + 1 {
    let m = remote_mutes[i]
    if m.lease_until_ms == 0UL || m.lease_until_ms > now_ms {
      ignore(self.upsert_track_mute(m))
    }
  }
}
