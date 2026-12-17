///|
/// Pre-create the private journal once. Never turn missing or corrupted state
/// into an empty denylist on a subsequent boot. The checksum detects torn writes,
/// permissions on the containing directory protect against replacement.
let revocation_header : Bytes = b"lunacast-revocations-v1\n"

///|
let revocation_size_limit : Int64 = 64L * 1024L * 1024L

///|
fn revocation_record(subject : String, generation : Int64) -> Bytes raise {
  let key = @cluster.string_to_utf8_bytes(subject)
  if key.is_empty() ||
    key.length() > 256 ||
    generation <= 0L ||
    generation > 9_007_199_254_740_991L {
    raise Failure::Failure("invalid revocation record")
  }
  let payload = "\{generation} \{encode_hex_bytes(key[:])}"
  let digest = @sha2.hash(
    @cluster.string_to_utf8_bytes(payload)[:],
    kind=@sha2.Sha256,
  )
  @cluster.string_to_utf8_bytes("\{payload} \{encode_hex_bytes(digest[:])}\n")
}

///|
async fn checked_journal_size(file : @fs.File) -> Int64 {
  let n = file.size()
  if file.kind() != Regular ||
    n < revocation_header.length().to_int64() ||
    n > revocation_size_limit ||
    file.read_exactly_at(revocation_header.length(), position=0L) !=
    revocation_header ||
    file.read_exactly_at(1, position=n - 1L) != b"\n" {
    raise Failure::Failure("missing, truncated or oversized revocation journal")
  }
  n
}

///|
async fn persist_revocation(
  path : String,
  subject : String,
  generation : Int64,
) -> Unit {
  let row = revocation_record(subject, generation)
  let file = @fs.open(
    path,
    mode=ReadWrite,
    create_mode=OpenExisting,
    append=true,
  )
  defer file.close()
  file.lock(Exclusive)
  defer file.unlock()
  if checked_journal_size(file) + row.length().to_int64() >
    revocation_size_limit {
    raise Failure::Failure("revocation journal full")
  }
  file.write(row)
  file.sync()
}

///|
async fn AuthVerifier::restore_revocations(
  self : AuthVerifier,
  path : String,
) -> Unit {
  let file = @fs.open(path, mode=ReadWrite, create_mode=OpenExisting)
  defer file.close()
  file.lock(Shared)
  defer file.unlock()
  let size = checked_journal_size(file)
  let body = file.read_exactly_at(
    size.to_int() - revocation_header.length(),
    position=revocation_header.length().to_int64(),
  )
  let data = @cluster.decode_utf8_strict(body[:])
  for row in data.split("\n") {
    if row.is_empty() {
      continue
    }
    let parts = row.split(" ").collect()
    guard parts.length() == 3 &&
      parse_u64_decimal(parts[0]) is Some(gen) &&
      decode_hex_bytes(parts[1]) is Some(key) else {
      raise Failure::Failure("invalid revocation journal entry")
    }
    let subject = @cluster.decode_utf8_strict(key[:])
    let floor = gen.reinterpret_as_int64()
    if revocation_record(subject, floor) !=
      @cluster.string_to_utf8_bytes("\{row}\n") {
      raise Failure::Failure("corrupted revocation journal entry")
    }
    self.revoke_subject_below(subject, floor)
  }
}

///|
/// Run before binding any public listener. A configured remote directory must
/// answer before a worker can accept grants. Routes are already in its cache.
async fn WorkerRuntime::restore_security_state(
  self : WorkerRuntime,
  dir : &@cluster.ClusterDirectory,
  now_ms : UInt64,
) -> Unit {
  if !self.cfg.revocation_file.is_empty() {
    self.auth.restore_revocations(self.cfg.revocation_file)
  }
  if self.cfg.cluster_kind is (EtcdDir | RedisDir) {
    let changes = dir.sync(now_ms~)
    guard dir.policy_snapshot_complete() else {
      raise Failure::Failure("directory policy scan did not complete")
    }
    for delta in changes {
      match delta {
        SubjectRevoked(rv) => {
          self.remember_remote_revocation(rv)
          self.auth.revoke_subject_below(rv.subject, rv.revoke_below_gen)
        }
        TrackMuteChanged(mt) =>
          self.apply_local_track_or_role_mute(mt.track, mt.muted)
        _ => ()
      }
    }
    self.flush_pending_revocations()
  }
}

///|
fn WorkerRuntime::remember_remote_revocation(
  self : WorkerRuntime,
  rv : @cluster.SubjectRevocation,
) -> Unit {
  if !self.cfg.revocation_file.is_empty() &&
    self.auth.min_gen_by_subject.get(rv.subject).unwrap_or(0L) <
    rv.revoke_below_gen {
    self.pending_revocations[rv.subject] = self.pending_revocations
      .get(rv.subject)
      .unwrap_or(0L)
      .max(rv.revoke_below_gen)
  }
}

///|
async fn WorkerRuntime::flush_pending_revocations(self : WorkerRuntime) -> Unit {
  if self.pending_revocations.is_empty() {
    return
  }
  for subject, floor in self.pending_revocations {
    persist_revocation(self.cfg.revocation_file, subject, floor)
  }
  self.pending_revocations.clear()
}

///|
fn WorkerRuntime::set_directory_ready(
  self : WorkerRuntime,
  ready : Bool,
) -> Unit {
  if self.cfg.cluster_kind is (EtcdDir | RedisDir) && self.cfg.meeting_mode() {
    if self.auth.policy_unavailable == ready {
      if ready {
        log_event(
          self.cfg.log_format,
          "info",
          "directory",
          "meeting authorization resumed",
        )
      } else {
        log_event(
          self.cfg.log_format,
          "error",
          "directory",
          "directory or journal unavailable, new meeting grants paused",
        )
      }
    }
    self.auth.policy_unavailable = !ready
  }
  self.directory_ready = ready
}

///|
/// An explicit floor makes retries idempotent. Neither a retry nor a stale
/// directory snapshot can lower the floor or leave a live generation valid.
fn WorkerRuntime::kick_floor(
  self : WorkerRuntime,
  dir : &@cluster.ClusterDirectory,
  key : String,
  minimum : Int64,
  now_ms : UInt64,
  requested~ : Int64? = None,
) -> Int64 {
  let prev = self.auth.min_gen_by_subject
    .get(key)
    .unwrap_or(0L)
    .max(dir.lookup_revocation(key, now_ms~))
  minimum
  .max(self.max_live_generation_for(key) + 1L)
  .max(prev)
  .max(requested.unwrap_or(prev.min(9_007_199_254_740_990L) + 1L))
}
