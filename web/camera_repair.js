// Exact-object repair for encrypted WebTransport cameras. Cache the original
// SFrame wire bytes; never re-encrypt a previous frame or reuse a counter.
import {decodeSFrameHeader} from "./e2ee_crypto.js";
import {REFERENCE_LIMIT_US} from "./video_reorder.js";

const MAX_FRAME = 16 * 1024;
const MAX_PENDING = 8;
const RETAIN_MS = 1000;
const TIMEOUT_MS = 500;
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
  constructor({session, room, uid, deliver, onRecovered, delayMs, refreshMs = 0}) {
    if (session.transportKind !== "webtransport" || !Number.isInteger(delayMs) ||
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
    if (!frame || frame.until <= performance.now() || frame.payload.length > this.credit ||
        this.session.mediaSendOccupancy >= 25 / 32 || this.closed) {
      this.stats.missed++;
      return null;
    }
    this.credit -= frame.payload.length;
    this.stats.servedBytes += frame.payload.length;
    this.stats.served++;
    return frame;
  }

  request(ev, objectId, previous = -1n) {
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
    const state = this.lastRequest.get(lane) ?? {at: -Infinity, roundTrip: 0, misses: 0};
    const interval = Math.min(1600, Math.max(400, state.roundTrip * 2) * (1 + state.misses));
    if ([...this.pending.values()].some(p => p.key === key)) return;
    if (now - state.at < interval) return interval - (now - state.at);
    const sid = this.session.client.requestRepair(track.namespace, track.name, groupId, objectId);
    if (sid == null) return 50;
    this.lastRequest.delete(lane);
    if (this.lastRequest.size >= 64) this.lastRequest.delete(this.lastRequest.keys().next().value);
    state.at = now;
    this.lastRequest.set(lane, state);
    const timer = setTimeout(() => {
      this.pending.delete(sid);
      this.stats.timedOut++;
      if (state.at === now) state.misses = Math.min(3, state.misses + 1);
      this.session.client.cancelRepair(sid);
      this.session.flushActions().catch(() => {});
    }, TIMEOUT_MS);
    this.pending.set(sid, {key, lane, sframeKid, previous, newest: ev.timestampUs, timer, state, at: now, until: now + TIMEOUT_MS});
    this.stats.requests++;
    this.session.flushActions().catch(() => {});
  }

  retire(sid) {
    const req = this.pending.get(sid);
    if (!req) return;
    clearTimeout(req.timer);
    this.pending.delete(sid);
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
    const state = req.state;
    state.roundTrip = state.roundTrip ? (3 * state.roundTrip + now - req.at) / 4 : now - req.at;
    if (state.at === req.at) state.misses = 0;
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
    if (!ev.fetched && ![...this.pending.values()].some(r => r.key === key)) return;
    remember(this.completed, key, {payload: ev.payload, fetched: ev.fetched}, 3000);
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
