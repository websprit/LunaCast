// Exact-object repair for encrypted WebTransport cameras. Cache the original
// SFrame wire bytes; never re-encrypt a previous frame or reuse a counter.
import {decodeSFrameHeader} from "./e2ee_crypto.js";
import {REFERENCE_LIMIT_US} from "./video_reorder.js";

const MAX_FRAME = 16 * 1024;
const MAX_PENDING = 8;
const RETAIN_MS = 1000;
const TIMEOUT_MS = 500;
const BUSY = 11 / 32;
const CRITICAL = 17 / 32;
const camera = /^video-(180|360|720|1080)p(-h265)?-sframe$/;
const laneId = track => JSON.stringify([track.namespace, track.name]);
// A new KID can restart both counters. FETCH itself has no KID, so only
// publisher lookups use the unqualified MOQT location.
const id = ({track, groupId, objectId}, kid = null) =>
  JSON.stringify([track.namespace, track.name, String(groupId), String(objectId), kid?.toString()]);
const same = (a, b) => a.length === b.length && a.every((v, i) => v === b[i]);

function remember(map, key, frame, ttl) {
  if (map.has(key)) clearTimeout(map.get(key).timer);
  map.delete(key);
  if (map.size >= 64) {
    const oldest = map.keys().next().value;
    clearTimeout(map.get(oldest).timer);
    map.delete(oldest);
  }
  map.set(key, {...frame, until: performance.now() + ttl, timer: setTimeout(() => map.delete(key), ttl)});
}

// Keep the playhead untouched. A successful repair can still be too late
// for display or even for reference use.
function schedule(session, pts, now, offset) {
  const target = pts + (offset ?? session.clockOffsetUs()) + BigInt(session.targetBufferMs * 1000);
  const lateByUs = BigInt(Math.floor(now * 1000)) - target;
  if (lateByUs > 120000n) return {kind: "DropLate", lateByUs};
  return {kind: "RenderAt", presentAtUs: target, delayUs: lateByUs > 0n ? 0n : -lateByUs};
}

export class CameraRepair {
  constructor({session, room, uid, deliver, onRecovered, delayMs, refreshMs = 0,
    selective = false, adaptive = false, keyframeBusy = () => false}) {
    if (session.transportKind !== "webtransport" || !Number.isInteger(delayMs) ||
        typeof selective !== "boolean" || typeof adaptive !== "boolean" ||
        (adaptive && !selective) || typeof keyframeBusy !== "function" ||
        delayMs < 40 || delayMs > 240 || !Number.isInteger(refreshMs) ||
        (refreshMs && (refreshMs <= delayMs || refreshMs > 320))) {
      throw new RangeError("Invalid camera repair configuration");
    }
    this.session = session;
    this.namespace = ["room", room, uid];
    this.deliver = deliver;
    this.onRecovered = onRecovered;
    this.delayMs = delayMs;
    this.refreshMs = refreshMs;
    this.selective = selective;
    this.adaptive = adaptive;
    this.keyframeBusy = keyframeBusy;
    this.cache = new Map();
    this.pending = new Map();
    this.completed = new Map();
    this.seen = new Map();
    this.lastRequest = new Map();
    this.credit = 0;
    this.stats = {
      requests: 0, timedOut: 0, responses: 0, recovered: 0, duplicates: 0, late: 0, invalid: 0,
      served: 0, missed: 0, videoBytes: 0, servedBytes: 0, receivedBytes: 0, receivedVideoBytes: 0,
      targeted: 0, merged: 0, earlyRefresh: 0, fallback: 0,
      useful: 0, cancelled: 0, lowYieldSkipped: 0, deadlineSkipped: 0, pressureSkipped: 0,
      adaptiveEarly: 0, adaptiveDeferred: 0, singleSuccessor: 0,
      multiRefresh: 0, referenceRefresh: 0,
    };
  }

  source(name, frame) {
    if (this.closed || !camera.test(name)) return;
    const size = frame.payload.length;
    this.stats.videoBytes += size;
    // Limit cache-miss uplink repair to 10% of admitted camera ciphertext.
    this.credit = Math.min(2 * MAX_FRAME, this.credit + size / 10);
    if (frame.isKeyframe || !size || size > MAX_FRAME || frame.objectId <= 0n) return;
    const key = id({...frame, track: {namespace: this.namespace, name}});
    remember(this.cache, key, {payload: frame.payload.slice(), timestampUs: frame.timestampUs}, RETAIN_MS);
  }

  lookup(ev) {
    const frame = this.cache.get(id(ev));
    if (!frame || frame.until <= performance.now() || frame.payload.length > this.credit || this.closed) {
      this.stats.missed++;
      return null;
    }
    // Serving a cache miss uses the publisher's uplink. Let a pending IDR
    // drain first, without spending any of the retransmission allowance.
    if (this.selective ? this.session.mediaSendOccupancy >= CRITICAL || this.keyframeBusy()
        : this.session.mediaSendOccupancy >= 25 / 32) {
      this.stats.missed++;
      if (this.selective) this.stats.pressureSkipped++;
      return null;
    }
    this.credit -= frame.payload.length;
    this.stats.servedBytes += frame.payload.length;
    this.stats.served++;
    return frame;
  }

  // One immediate successor can arrive far ahead of the next one. Give
  // normal reordering a full interval and don't spend a retry on weak
  // evidence when this lane is busy or recent repairs haven't helped.
  allowSingle(track, now) {
    if (this.session.mediaSendOccupancy >= BUSY) return false;
    const state = this.lastRequest.get(laneId(track));
    return !state || now - state.at >= 3000 ||
      (!state.misses && !state.dry && state.roundTrip <= this.delayMs);
  }

  // Soft deadline for waiting on the original or FETCH alone. Race an
  // IDR after that, but leave any still-useful references in the decoder
  // queue. A new request must not make a stale RTT measurement fresh.
  referenceWait(track, now, multiple, displayMs) {
    const state = this.lastRequest.get(laneId(track));
    const rtt = state && now - state.measuredAt < 3000 ? Math.ceil(state.roundTrip) : 100;
    if (multiple) return Math.max(80, Math.min(120, rtt));
    // Budget one FETCH and 20 ms for auth and dispatch. Reserve 10 ms
    // before the closest successor's display cutoff, subject to the floor.
    return Math.max(160, Math.min(260, this.delayMs + rtt + 20, Math.floor(displayMs - 10)));
  }

  // Return an age measured from the original gap, never a new waiting
  // interval. A single FETCH can unlock only the contiguous successors.
  gapDelay(track, start, run, displayUntil, expires, now) {
    const base = this.delayMs;
    const state = this.lastRequest.get(laneId(track));
    const recent = state && now - state.at < 3000;
    // Leave low-yield lanes to the existing backoff and single retry.
    if (recent && state.dry >= 3) return base;
    const rtt = Math.min(300, Math.max(40, (recent && state.roundTrip) || 100));
    const margin = Math.round(rtt / 4);
    // Reserve the same 10 ms for authentication and submission as request().
    const last = Math.floor(expires - start - rtt - 10) - 1;
    if (this.session.mediaSendOccupancy >= BUSY || run < 2 || (recent && state.misses)) {
      // Don't compete with outgoing media or rush a chain with a second hole.
      return Math.max(base, Math.min(240, base + Math.min(40, margin), last));
    }
    const visible = Math.min(last, Math.floor(displayUntil - start - rtt - 10));
    const earliest = Math.max(40, base - 40);
    if (visible < earliest) return base; // Still potentially useful as a reference.
    // Two successors alone do not prove a large stall. Advance their
    // request only under deadline pressure or after a useful repair.
    if (run === 2 && !(recent && state.dry === 0)) return Math.min(base, visible);
    return Math.max(earliest, Math.min(visible, base - margin - 5 * (run - 3)));
  }

  request(ev, objectId, previous = -1n, gap = null) {
    const {track, groupId, sframeKid} = ev;
    if (!camera.test(track.name) || this.closed || sframeKid == null || objectId <= 0n ||
        objectId >= ev.objectId) return;
    if (this.pending.size >= MAX_PENDING) return 50;
    const key = id({track, groupId, objectId}, sframeKid);
    const now = performance.now();
    // The reorder queue may have discarded an authenticated delta before
    // its IDR arrived. Fetching it again would replay an SFrame counter.
    // Let the normal refresh timer repair this chain with a new group.
    if (now < (this.seen.get(key) ?? 0)) return;
    const lane = laneId(track);
    // The browser doesn't expose a portable QUIC loss counter. Use only
    // measured FETCH round trips and unanswered requests from this lane.
    // Back off during a path outage without delaying the first request.
    const state = this.lastRequest.get(lane) ?? {at: -Infinity, roundTrip: 0, misses: 0, dry: 0};
    const interval = Math.min(1600, Math.max(400, state.roundTrip * 2) * (1 + state.misses));
    if ([...this.pending.values()].some(p => p.key === key)) return;
    let retry = interval - (now - state.at);
    let timeout = TIMEOUT_MS;
    // Authenticated deltas of the next group imply a new IDR is
    // already on its way. Avoid adding a second response to that path.
    if (this.selective && (gap?.newer || this.session.mediaSendOccupancy >= CRITICAL)) {
      this.stats.pressureSkipped++;
      return;
    }
    if (this.selective && gap) {
      // Give naturally reordered originals one short extra interval only
      // after three requests have failed to advance this decoder chain.
      // A persistent gap can still retry once; do not move IDR feedback.
      if (state.dry >= 3 && now - state.at < 3000) {
        const extra = Math.min(45, Math.max(20, (state.roundTrip || 100) * 0.3));
        const wait = this.delayMs + extra - gap.age;
        if (wait > 0 && wait > retry) {
          this.stats.lowYieldSkipped++;
          retry = wait;
        }
      }
      // The oldest waiting successor sets an absolute upper bound on
      // useful arrival. Include time for auth and decoder submission.
      timeout = Math.min(timeout, gap.deadline - now);
      const estimate = Math.min(300, Math.max(40, state.roundTrip)) + 10;
      if (timeout <= Math.max(0, retry) + estimate) {
        this.stats.deadlineSkipped++;
        return;
      }
    }
    if (retry > 0) return retry;
    const sid = this.session.client.requestRepair(track.namespace, track.name, groupId, objectId);
    if (sid == null) return 50;
    this.lastRequest.delete(lane);
    if (this.lastRequest.size >= 64) this.lastRequest.delete(this.lastRequest.keys().next().value);
    if (this.selective) {
      // A FETCH response alone is not evidence of a useful repair.
      state.dry = now - state.at >= 3000 ? 1 : Math.min(3, state.dry + 1);
      state.sid = sid;
    }
    state.at = now;
    this.lastRequest.set(lane, state);
    const timer = setTimeout(() => {
      this.pending.delete(sid);
      this.stats.timedOut++;
      if (state.at === now) state.misses = Math.min(3, state.misses + 1);
      this.session.client.cancelRepair(sid);
      this.session.flushActions().catch(() => {});
    }, Math.ceil(timeout));
    this.pending.set(sid, {key, lane, groupId, sframeKid, previous, newest: ev.timestampUs,
      timer, state, at: now, until: now + timeout});
    this.stats.requests++;
    if (this.adaptive && gap) {
      // Count admitted requests, not timer re-arms or event-loop jitter.
      if (gap.single) this.stats.singleSuccessor++;
      if (gap.age < this.delayMs) this.stats.adaptiveEarly++;
      else if (gap.triggerMs > this.delayMs) this.stats.adaptiveDeferred++;
    }
    this.session.flushActions().catch(() => {});
  }

  retire(sid) {
    const req = this.pending.get(sid);
    if (!req) return;
    clearTimeout(req.timer);
    this.pending.delete(sid);
  }

  cancel(sid) {
    this.retire(sid);
    // Wasm can already have consumed the FETCH FIN while the copy
    // waits for WebCrypto. Retiring it above still drops the queued copy.
    if (this.session.client.cancelRepair(sid) === false) return;
    this.stats.cancelled++;
    this.session.flushActions().catch(() => {});
  }

  submitted(ev) {
    if (this.closed) return;
    if (ev.isKeyframe) {
      if (!this.selective || !this.pending.size) return;
      const lane = laneId(ev.track);
      for (const [sid, req] of this.pending) {
        if (req.lane === lane && (req.sframeKid !== ev.sframeKid || req.groupId < ev.groupId)) {
          this.cancel(sid);
        }
      }
      return;
    }
    const copy = this.completed.get(id(ev, ev.sframeKid));
    if (!copy?.fetched || copy.submitted || copy.sid !== ev.streamId) return;
    copy.submitted = true;
    this.stats.useful++;
    const state = this.lastRequest.get(laneId(ev.track));
    if (this.selective && state && state.sid === ev.streamId) state.dry = 0;
  }

  releaseTrack(track) {
    // Wasm cancels the FETCH streams with their subscription. Retire
    // queued decrypts and backoff too, but keep authenticated history.
    const lane = laneId(track);
    for (const [sid, req] of this.pending) {
      if (req.lane === lane) this.retire(sid);
    }
    this.lastRequest.delete(lane);
  }

  receive(ev) {
    const req = this.pending.get(ev.streamId);
    if (!req || this.closed) return;
    // The original may already be awaiting WebCrypto. Leave its key in
    // pending until the fetched copy reaches the same serialized chain.
    const now = performance.now();
    this.stats.responses++;
    this.stats.receivedBytes += ev.payload.length;
    if (now >= req.until) { this.stats.late++; return; }
    try {
      if (id(ev, req.sframeKid) !== req.key || ev.timestampUs >= req.newest || ev.timestampUs < 0n ||
          ev.payload.length > MAX_FRAME || decodeSFrameHeader(ev.payload).kid !== req.sframeKid) {
        this.stats.invalid++;
        return;
      }
    } catch {
      this.stats.invalid++;
      return;
    }
    const state = req.state;
    state.roundTrip = state.roundTrip ? (3 * state.roundTrip + now - req.at) / 4 : now - req.at;
    state.measuredAt = now;
    if (state.at === req.at) state.misses = 0;
    const playout = schedule(this.session, ev.timestampUs, now, ev.clockOffsetUs);
    if (ev.timestampUs <= req.previous || playout.lateByUs > REFERENCE_LIMIT_US) {
      this.retire(ev.streamId);
      this.stats.late++;
      return;
    }
    this.deliver({...ev, type: "MediaFrame", isKeyframe: false, subgroupId: ev.objectId,
      schedule: playout, receivedAtMs: now, fetched: true});
  }

  // Executed on the serialized decrypt chain. Suppress only an exact
  // ciphertext match to an already authenticated copy of this object.
  duplicate(ev) {
    if (ev.fetched) {
      // The serialized decrypt chain may have been suspended past the
      // request deadline. Retired work cannot safely race the original.
      const pending = this.pending.get(ev.streamId);
      this.retire(ev.streamId);
      const now = performance.now();
      const lateUs = Number(ev.schedule.lateByUs ?? 0n) + (now - ev.receivedAtMs) * 1000;
      if (!pending || pending.until <= now || lateUs > REFERENCE_LIMIT_US) {
        this.stats.late++;
        return true;
      }
    }
    if (!this.completed.size || ev.isKeyframe || !camera.test(ev.track.name)) return false;
    let kid;
    try { kid = decodeSFrameHeader(ev.payload).kid; }
    catch { return false; } // Malformed wire bytes still go through normal authentication.
    const prev = this.completed.get(id(ev, kid));
    if (!prev || performance.now() >= prev.until || (!ev.fetched && !prev.fetched) ||
        !same(prev.payload, ev.payload)) return false;
    if (ev.fetched) this.stats.late++;
    else this.stats.duplicates++;
    return true;
  }

  authenticated(ev, kid = ev.sframeKid) {
    if (this.closed || !camera.test(ev.track.name)) return;
    if (!ev.fetched) this.stats.receivedVideoBytes += ev.payload.length;
    if (ev.isKeyframe) return;
    const key = id(ev, kid);
    // Keep only identifiers for frames outside a FETCH race. Bound the
    // history across all remote tracks, including participants who left.
    this.seen.delete(key);
    if (this.seen.size >= 2048) this.seen.delete(this.seen.keys().next().value);
    this.seen.set(key, performance.now() + 3000);
    if (!ev.fetched) {
      if (!this.pending.size) return;
      const match = [...this.pending].find(([, r]) => r.key === key);
      if (!match) return;
      if (this.selective) this.cancel(match[0]);
    }
    remember(this.completed, key, {payload: ev.payload, fetched: ev.fetched, sid: ev.streamId}, 3000);
    if (ev.fetched) {
      this.stats.recovered++;
      try {
        this.onRecovered?.({pts: Number(ev.timestampUs), at: performance.timeOrigin + performance.now()});
      } catch { /* Diagnostic listeners cannot interrupt the decode chain. */ }
    }
  }

  close() {
    this.closed = true;
    for (const map of [this.cache, this.pending, this.completed]) {
      for (const entry of map.values()) clearTimeout(entry.timer);
      map.clear();
    }
    this.lastRequest.clear();
    this.seen.clear();
  }
}
