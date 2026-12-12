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
const SCHEDULED_FRAMES = 16;
// A reordered burst can contain several pictures for a single paint.
// Keep the reference chain, but prefer a ready successor when the older
// picture has accumulated more than this much *additional* transit time.
const CATCH_UP_MS = 380;
const TRANSIT_WINDOW_MS = 4000;
// An arriving reference can release every buffered delta in this turn,
// before WebCodecs has a chance to drain decodeQueueSize.
export const MAX_VIDEO_DECODE_QUEUE = SCHEDULED_FRAMES + 1;

// Share one request budget per track across gap expiry, decode errors and
// retries. An absent timestamp must not suppress a request on a new page.
export function takeKeyframeSlot(lastSent, trackKey, now = performance.now()) {
  const previous = lastSent.get(trackKey);
  if (previous !== undefined && now - previous < 400) return false;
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
    this.bytes = 0;
    this.reset();
  }

  remove(entry) {
    clearTimeout(entry.timer);
    this.pending.delete(entry);
    this.bytes -= entry.ev.payload.byteLength;
  }

  interrupt() {
    for (const entry of this.pending) this.remove(entry);
    this.next = null;
    this.transit = null;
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

  armTimer(entry, ms) {
    clearTimeout(entry.timer);
    // A delayed IDR must not give its pending deltas another full budget.
    const remaining = Math.max(0, entry.deadline - performance.now());
    entry.timer = setTimeout(() => {
      this.repairUntil = performance.now() + 4000;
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
    const budget = Math.min(REPAIR_WAIT_MS + lead, MAX_REPAIR_WAIT_MS, (REFERENCE_LIMIT_US - late) / 1000);
    const entry = {
      ev: {...ev, payload: ev.payload.slice()},
      timer: null,
      deadline: now + budget,
    };
    this.bytes += entry.ev.payload.byteLength;
    this.pending.add(entry);
    this.armTimer(entry, repairing ? MAX_REPAIR_WAIT_MS : active ? GAP_WAIT_MS : IDR_WAIT_MS);
  }

  // Neither wall clock synchronization nor an absolute capture time is
  // available. The minimum recent arrival minus PTS includes both clock
  // offset and path delay. Never use PTS to extend a playout deadline.
  observeTransit(ev) {
    if (!this.scheduled(ev) || !Number.isFinite(ev.receivedAtMs) ||
        !Number.isSafeInteger(Number(ev.timestampUs))) return;
    const at = ev.receivedAtMs;
    const offset = at - Number(ev.timestampUs) / 1000;
    const prev = this.transit;
    if (!prev || !sameStream(prev, ev) || at - prev.at >= TRANSIT_WINDOW_MS ||
        offset < prev.offset || offset - prev.offset > 1000) {
      this.transit = {track: ev.track, sframeKid: ev.sframeKid, at, offset};
    }
  }

  superseded(ev, now) {
    const base = this.transit;
    if (!this.pending.size || !base || !sameStream(base, ev) || !this.scheduled(ev) ||
        !Number.isSafeInteger(Number(ev.timestampUs)) || now - base.at >= TRANSIT_WINDOW_MS ||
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
    this.next = ev.objectId + 1n;
    this.submit(ev, ev.schedule?.kind === "DropLate" ||
      lateUs(ev, now) > DISPLAY_LIMIT_US || this.superseded(ev, now));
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
  }
}
