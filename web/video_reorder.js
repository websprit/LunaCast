// A large IDR may finish after several later QUIC streams in the same GOP.
// Hold only out-of-order deltas. Contiguous frames incur no additional delay.
const IDR_WAIT_MS = 200;
const GAP_WAIT_MS = 120;
const MAX_FRAMES = 8;
const MAX_BYTES = 512 * 1024;
// The SDK stops displaying deltas after 120 ms of lateness. A decoder
// may still need one to produce the next on-time frame in the same GOP.
const REFERENCE_LIMIT_US = 480_000;
const REPAIR_WAIT_MS = 320;
const REPAIR_FRAMES = 12;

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
    const repairing = now < this.repairUntil;
    const maxFrames = repairing ? REPAIR_FRAMES : MAX_FRAMES;
    if (this.pending.size >= maxFrames || this.bytes + ev.payload.byteLength > MAX_BYTES) {
      this.dropped(ev, true);
      return;
    }
    // Copy only held frames so views can't retain a much larger QUIC read.
    const late = ev.schedule?.kind === "DropLate" ? Number(ev.schedule.lateByUs) : 0;
    const budget = Math.min(REPAIR_WAIT_MS, (REFERENCE_LIMIT_US - late) / 1000);
    const entry = {
      ev: {...ev, payload: ev.payload.slice()},
      timer: null,
      deadline: now + budget,
    };
    this.bytes += entry.ev.payload.byteLength;
    this.pending.add(entry);
    this.armTimer(entry, repairing ? REPAIR_WAIT_MS : active ? GAP_WAIT_MS : IDR_WAIT_MS);
  }

  emit(ev) {
    this.next = ev.objectId + 1n;
    this.submit(ev, ev.schedule?.kind === "DropLate");
  }

  push(ev) {
    const cur = this.current;
    if (ev.isKeyframe) {
      // A fresh SFrame KID can restart numbering. Reject regressions under
      // the same authenticated KID and suppress exact duplicate IDRs.
      if (cur && ev.sframeKid != null && ev.sframeKid === cur.sframeKid && ev.groupId < cur.groupId) return;
      if (cur && sameGroup(ev, cur) && ev.timestampUs === cur.timestampUs && ev.payload.length === cur.length) return;
      this.lastObjectId = ev.objectId;
      for (const entry of this.pending) {
        if (!sameStream(ev, entry.ev) || ev.groupId > entry.ev.groupId ||
            (ev.groupId === entry.ev.groupId && ev.objectId >= entry.ev.objectId)) {
          this.remove(entry);
        } else if (ev.groupId === entry.ev.groupId) {
          if (entry.ev.objectId > this.lastObjectId) this.lastObjectId = entry.ev.objectId;
          // The IDR arrived. Any remaining gap is now in the active GOP.
          if (!cur || !sameGroup(ev, cur)) {
            this.armTimer(entry, performance.now() < this.repairUntil ? REPAIR_WAIT_MS : GAP_WAIT_MS);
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
      if (ev.schedule?.kind === "DropLate") {
        if (cur && sameGroup(ev, cur) && (this.next === null || ev.objectId < this.next)) return;
        if (!(ev.schedule.lateByUs <= REFERENCE_LIMIT_US) ||
            (ev.sframeKid == null && (!cur || !sameGroup(ev, cur)))) {
          this.dropped(ev);
          return;
        }
        // Independent QUIC streams may complete before their group's IDR.
        // Keep the same byte cap and never render a late reference.
        this.repairUntil = performance.now() + 4000;
      }
      if (!cur || ev.groupId > cur.groupId) return this.hold(ev);
      if (this.next === null || ev.objectId < this.next) return;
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
