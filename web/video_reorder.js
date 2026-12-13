// A large IDR may finish after several later QUIC streams in the same GOP.
// Hold only out-of-order deltas. Contiguous frames incur no additional delay.
const IDR_WAIT_MS = 200;
const GAP_WAIT_MS = 120;
const MAX_FRAMES = 8;
const MAX_BYTES = 512 * 1024;
// The SDK stops displaying deltas after 120 ms of lateness. A decoder
// may still need one to produce the next on-time frame in the same GOP.
const DISPLAY_LIMIT_US = 120_000;
const REFERENCE_LIMIT_US = 480_000;
const REPAIR_WAIT_MS = 320;
const REPAIR_FRAMES = 12;
const MAX_REPAIR_WAIT_MS = 460;
// Less than 16 frame intervals at 24 fps. The existing frame/byte caps
// still apply if the sender runs faster or a second group appears.
const ACTIVE_REPAIR_LIMIT_MS = 600;
const KEYFRAME_INTERVAL_MS = 400;
const SCHEDULED_FRAMES = 16;
// A reordered burst can contain several pictures for a single paint.
// Keep the reference chain, but prefer a ready successor when the older
// picture has accumulated more than this much *additional* transit time.
const CATCH_UP_MS = REPAIR_WAIT_MS;
const TRANSIT_WINDOW_MS = 4000;
// Four seconds at 30 fps plus headroom. Bound even a burst of frames
// with successively larger offsets and identical arrival timestamps.
const MAX_TRANSIT_SAMPLES = 128;
// An arriving reference can release every buffered delta in this turn,
// before WebCodecs has a chance to drain decodeQueueSize.
export const MAX_VIDEO_DECODE_QUEUE = SCHEDULED_FRAMES + 1;

// Share one request budget per track across gap expiry, decode errors and
// retries. An absent timestamp must not suppress a request on a new page.
export function takeKeyframeSlot(lastSent, trackKey, now = performance.now()) {
  const previous = lastSent.get(trackKey);
  if (previous !== undefined && now - previous < KEYFRAME_INTERVAL_MS) return false;
  lastSent.set(trackKey, now);
  return true;
}

function sameStream(a, b) {
  return a.track.name === b.track.name && a.sframeKid === b.sframeKid;
}

function sameGroup(a, b) {
  return sameStream(a, b) && a.groupId === b.groupId;
}

// Both the SDK's local clock and WebCrypto arrival stamps use performance.now().
// Time spent authenticating and reordering consumes the original frame budget.
function lateUs(ev, now = performance.now()) {
  if (ev.schedule?.kind === "DropLate") {
    return Number(ev.schedule.lateByUs) + (now - (ev.receivedAtMs ?? now)) * 1000;
  }
  if (ev.schedule?.presentAtUs == null) return 0;
  return Math.max(0, now * 1000 - Number(ev.schedule.presentAtUs));
}

export class VideoFrameOrder {
  constructor(submit, requestKeyframe) {
    this.submit = submit;
    this.requestKeyframe = requestKeyframe;
    // An active group and the next IDR's deltas share the same two caps.
    this.pending = new Set();
    this.transit = [];
    this.refreshTimer = null;
    this.bytes = 0;
    this.reset();
  }

  remove(entry) {
    clearTimeout(entry.timer);
    this.pending.delete(entry);
    if (this.pending.size < 2 && this.refreshTimer !== null) {
      clearTimeout(this.refreshTimer);
      this.refreshTimer = null;
    }
    this.bytes -= entry.ev.payload.byteLength;
  }

  interrupt() {
    for (const entry of this.pending) this.remove(entry);
    this.next = null;
    this.transit.length = 0;
    this.refreshAfter = Infinity;
  }

  reset() {
    this.interrupt();
    this.current = null;
    this.repairUntil = 0;
  }

  dropped(ev, overflow = false) {
    if (ev.isKeyframe) return;
    // Authentication failures can lack a trusted KID. Do not decode past
    // a missing reference on the affected rendition.
    const affected = group => group && group.track.name === ev.track.name &&
      group.groupId === ev.groupId && (ev.sframeKid == null || ev.sframeKid === group.sframeKid);
    const active = affected(this.current);
    if (active && (this.next === null || ev.objectId < this.next)) return;
    let pending = false;
    for (const entry of this.pending) {
      if (affected(entry.ev)) {
        this.remove(entry);
        pending = true;
      }
    }
    if (active) {
      this.next = null;
      if (ev.objectId > this.lastObjectId) this.lastObjectId = ev.objectId;
    }
    if (active || pending || overflow) this.requestKeyframe(ev);
  }

  armTimer(entry, ms, requestFirst = false) {
    clearTimeout(entry.timer);
    // A delayed IDR must not give its pending deltas another full budget.
    const remaining = Math.max(0, entry.deadline - performance.now());
    entry.timer = setTimeout(() => {
      const now = performance.now();
      if (requestFirst && now < entry.deadline) {
        // Keep the original request time even on a sparse stream. A new
        // IDR arriving first will remove the pending deltas and timer.
        this.armTimer(entry, ACTIVE_REPAIR_LIMIT_MS);
        if (this.refreshAfter !== Infinity) {
          this.refreshAfter = Infinity;
          this.requestKeyframe(entry.ev);
        }
        return;
      }
      this.repairUntil = now + 4000;
      this.dropped(entry.ev);
    }, Math.min(ms, Math.ceil(remaining)));
  }

  // Independent WebTransport streams can deliver an on-time successor
  // while its missing reference is still recovering. An authenticated
  // frame with a local playout deadline can start repair on the first gap.
  // The display cutoff and the absolute reference deadline still apply.
  scheduled(ev) {
    return ev.sframeKid != null && ev.schedule?.kind === "RenderAt" && ev.schedule.presentAtUs != null;
  }

  hold(ev) {
    const active = this.current && sameGroup(ev, this.current);
    for (const entry of this.pending) {
      const other = entry.ev;
      if (sameGroup(ev, other)) {
        if (ev.objectId === other.objectId) return;
      } else if (!active && !(this.current && sameGroup(other, this.current))) {
        if (ev.groupId < other.groupId) return;
        this.remove(entry);
      }
    }
    const now = performance.now();
    const scheduled = this.scheduled(ev);
    const repairing = scheduled || now < this.repairUntil;
    const maxFrames = scheduled ? SCHEDULED_FRAMES : repairing ? REPAIR_FRAMES : MAX_FRAMES;
    if (this.pending.size >= maxFrames || this.bytes + ev.payload.byteLength > MAX_BYTES) {
      this.dropped(ev, true);
      return;
    }
    // Copy only held frames so views can't retain a much larger QUIC read.
    const late = lateUs(ev, now);
    // Spend only the playout headroom still available after authentication.
    // Never extend a late reference or reset the deadline on IDR arrival.
    const lead = scheduled ? Math.max(0, Number(ev.schedule.presentAtUs) / 1000 - now) : 0;
    const referenceMs = (REFERENCE_LIMIT_US - late) / 1000;
    const budget = Math.min(REPAIR_WAIT_MS + lead, MAX_REPAIR_WAIT_MS, referenceMs);
    // Only the current authenticated GOP has a usable decoder reference.
    // Let its repair race the refresh without changing display eligibility.
    const activeMs = scheduled ? Math.min(ACTIVE_REPAIR_LIMIT_MS, referenceMs + lead) : budget;
    const retainMs = active ? activeMs : budget;
    const entry = {
      ev: {...ev, payload: ev.payload.slice()},
      timer: null,
      deadline: now + retainMs,
      activeDeadline: now + activeMs,
    };
    this.bytes += entry.ev.payload.byteLength;
    this.pending.add(entry);
    this.armTimer(entry, repairing ? budget : active ? GAP_WAIT_MS : IDR_WAIT_MS, retainMs > budget);
    if (scheduled) this.checkRefresh();
  }

  // A burst of deltas can be followed by silence. Once two authenticated
  // frames confirm the gap, do not depend on a third arrival for feedback.
  // Recheck the live queue and latest visible submission when the timer
  // fires. Never retain a frame in the timer or extend its repair budget.
  checkRefresh() {
    if (!this.current || this.pending.size < 2 || this.refreshAfter === Infinity) return;
    let candidate = null;
    for (const {ev} of this.pending) {
      if (!this.scheduled(ev) || !sameStream(ev, this.current)) continue;
      if (candidate) {
        const remaining = this.refreshAfter - performance.now();
        if (remaining <= 0) {
          this.refreshAfter = Infinity;
          this.requestKeyframe(ev);
        } else if (this.refreshTimer === null) {
          this.refreshTimer = setTimeout(() => {
            this.refreshTimer = null;
            this.checkRefresh();
          }, Math.ceil(remaining));
        }
        return;
      }
      candidate = ev;
    }
  }

  // Neither wall clock synchronization nor an absolute capture time is
  // available. The minimum recent arrival minus PTS includes both clock
  // offset and path delay. Never use PTS to extend a playout deadline.
  transitBase(now) {
    const samples = this.transit;
    while (samples.length && now - samples[0].at >= TRANSIT_WINDOW_MS) samples.shift();
    return samples[0];
  }

  observeTransit(ev) {
    if (!this.scheduled(ev) || !Number.isFinite(ev.receivedAtMs) ||
        !Number.isSafeInteger(Number(ev.timestampUs))) return;
    const at = ev.receivedAtMs;
    const offset = at - Number(ev.timestampUs) / 1000;
    const samples = this.transit;
    const base = this.transitBase(at);
    if (base && (!sameStream(base, ev) || at < samples.at(-1).at || offset - base.offset > 1000)) {
      samples.length = 0;
    }
    // A newer, smaller offset outlives every larger one behind it.
    // Keep the other candidates for when the current minimum expires.
    while (samples.length && samples.at(-1).offset >= offset) samples.pop();
    if (samples.length === MAX_TRANSIT_SAMPLES) samples.shift();
    samples.push({track: ev.track, sframeKid: ev.sframeKid, at, offset});
  }

  superseded(ev, now) {
    if (!this.pending.size || !this.scheduled(ev)) return false;
    const base = this.transitBase(now);
    if (!base || !sameStream(base, ev) || !Number.isSafeInteger(Number(ev.timestampUs)) ||
        now - Number(ev.timestampUs) / 1000 - base.offset <= CATCH_UP_MS) return false;
    for (const {ev: next, deadline} of this.pending) {
      if (sameGroup(ev, next) && next.objectId === ev.objectId + 1n &&
          next.timestampUs > ev.timestampUs && Number.isSafeInteger(Number(next.timestampUs)) &&
          now < deadline && this.scheduled(next) && lateUs(next, now) <= DISPLAY_LIMIT_US) return true;
    }
    return false;
  }

  emit(ev) {
    const now = performance.now();
    const hidden = ev.schedule?.kind === "DropLate" ||
      lateUs(ev, now) > DISPLAY_LIMIT_US || this.superseded(ev, now);
    // A decoder-only delta cannot end a visible freeze. Give the new
    // reference chain one repair window, then let feedback race repair.
    if (!hidden || ev.isKeyframe) this.refreshAfter = now + REPAIR_WAIT_MS;
    this.next = ev.objectId + 1n;
    this.submit(ev, hidden);
    // A keyframe alone cannot confirm progress. Once its first delta
    // advances the chain, earlier arrivals in this GOP get the same
    // repair limit as active deltas, measured from their original arrival.
    if (!ev.isKeyframe && ev.objectId === 1n && this.next !== null) {
      for (const entry of this.pending) {
        if (entry.activeDeadline <= entry.deadline || !sameGroup(ev, entry.ev)) continue;
        const remaining = entry.deadline - performance.now();
        if (remaining <= 0) continue;
        entry.deadline = entry.activeDeadline;
        this.armTimer(entry, Math.ceil(remaining), true);
      }
    }
  }

  push(ev) {
    const cur = this.current;
    if (ev.isKeyframe) {
      // A fresh SFrame KID can restart numbering. Reject regressions under
      // the same authenticated KID and suppress exact duplicate IDRs.
      if (cur && ev.sframeKid != null && ev.sframeKid === cur.sframeKid && ev.groupId < cur.groupId) return;
      if (cur && sameGroup(ev, cur) && ev.timestampUs === cur.timestampUs && ev.payload.length === cur.length) return;
      if (lateUs(ev) > REFERENCE_LIMIT_US) {
        // Don't invalidate the active reference chain or a newer pending GOP.
        for (const entry of this.pending) {
          if (sameGroup(ev, entry.ev)) this.remove(entry);
        }
        this.requestKeyframe(ev);
        return;
      }
      this.observeTransit(ev);
      this.lastObjectId = ev.objectId;
      for (const entry of this.pending) {
        if (!sameStream(ev, entry.ev) || ev.groupId > entry.ev.groupId ||
            (ev.groupId === entry.ev.groupId && ev.objectId >= entry.ev.objectId)) {
          this.remove(entry);
        } else if (ev.groupId === entry.ev.groupId) {
          if (entry.ev.objectId > this.lastObjectId) this.lastObjectId = entry.ev.objectId;
          // The IDR arrived. Any remaining gap is now in the active GOP.
          if (!cur || !sameGroup(ev, cur)) {
            const repairing = this.scheduled(entry.ev) || performance.now() < this.repairUntil;
            this.armTimer(entry, repairing ? MAX_REPAIR_WAIT_MS : GAP_WAIT_MS);
          }
        }
      }
      this.current = {
        track: ev.track, sframeKid: ev.sframeKid, groupId: ev.groupId,
        timestampUs: ev.timestampUs, length: ev.payload.length,
      };
    } else {
      if (cur && (!sameStream(ev, cur) || ev.groupId < cur.groupId)) return;
      if (cur && ev.groupId === cur.groupId && ev.objectId > this.lastObjectId) {
        this.lastObjectId = ev.objectId;
        // A failed or throttled request can leave this entire GOP unusable.
        // New arrivals drive retries, never duplicate packets or idle timers.
        if (this.next === null) {
          this.requestKeyframe(ev);
          return;
        }
      }
      // Retransmitted references may themselves arrive out of order.
      // An old duplicate must never invalidate the next expected delta.
      const late = lateUs(ev);
      if (ev.schedule?.kind === "DropLate" || late > DISPLAY_LIMIT_US) {
        if (cur && sameGroup(ev, cur) && (this.next === null || ev.objectId < this.next)) return;
        if (!(late <= REFERENCE_LIMIT_US) ||
            (ev.sframeKid == null && (!cur || !sameGroup(ev, cur)))) {
          this.dropped(ev);
          return;
        }
        // Independent QUIC streams may complete before their group's IDR.
        // Keep the same byte cap and never render a late reference.
        this.repairUntil = performance.now() + 4000;
      }
      if (!cur || ev.groupId > cur.groupId) {
        this.observeTransit(ev);
        return this.hold(ev);
      }
      if (this.next === null || ev.objectId < this.next) return;
      this.observeTransit(ev);
      if (ev.objectId > this.next) return this.hold(ev);
    }
    this.emit(ev);
    while (this.pending.size) {
      const next = this.next;
      for (const entry of this.pending) {
        if (sameGroup(ev, entry.ev) && entry.ev.objectId === next) {
          // A queued timer can run after a promise that completes the gap.
          // Enforce the absolute deadline on this path as well.
          if (performance.now() >= entry.deadline) {
            this.dropped(entry.ev);
            return;
          }
          this.remove(entry);
          this.emit(entry.ev);
          break;
        }
      }
      if (this.next === next) break;
    }
    if (this.pending.size >= 2) this.checkRefresh();
  }
}
