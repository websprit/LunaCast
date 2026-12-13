// A large IDR may finish after several later QUIC streams in the same GOP.
// Hold only out-of-order deltas. Contiguous frames incur no additional delay.
const IDR_WAIT_MS = 200;
const GAP_WAIT_MS = 120;
const MAX_FRAMES = 8;
const MAX_BYTES = 512 * 1024;
// The SDK stops displaying deltas after 120 ms of lateness. A decoder
// may still need one to produce the next on-time frame in the same GOP.
const DISPLAY_LIMIT_US = 120_000;
export const REFERENCE_LIMIT_US = 480_000;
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
  constructor(submit, requestKeyframe, recovery = null) {
    this.submit = submit;
    this.requestKeyframe = requestKeyframe;
    this.recovery = recovery;
    this.gap = null;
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
    this.clearGap();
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
      this.clearGap();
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
          this.requestRefresh(entry.ev);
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
    // A P1 can arrive well before its IDR. In repair mode retain early
    // authenticated deltas through the same bounded reference window.
    // Signal the gap at the original budget and never extend display.
    const activeMs = scheduled ? Math.min(ACTIVE_REPAIR_LIMIT_MS, referenceMs + lead) : budget;
    const retainMs = active || (scheduled && this.recovery?.().repair) ? activeMs : budget;
    // At startup no visible picture has armed feedback yet. Let the
    // earliest timer request one IDR while its deltas remain usable.
    if (!this.current && !this.pending.size && retainMs > budget) this.refreshAfter = now + budget;
    const entry = {
      ev: {...ev, payload: ev.payload.slice()},
      since: now,
      timer: null,
      deadline: now + retainMs,
      activeDeadline: now + activeMs,
    };
    this.bytes += entry.ev.payload.byteLength;
    this.pending.add(entry);
    this.armTimer(entry, repairing ? budget : active ? GAP_WAIT_MS : IDR_WAIT_MS, retainMs > budget);
    if (scheduled) this.checkRefresh();
  }

  clearGap() {
    if (this.gap) clearTimeout(this.gap.timer);
    this.gap = null;
  }

  requestRefresh(ev) {
    if (this.recovery?.().repair && this.current && sameGroup(ev, this.current) &&
        this.next !== null && this.scheduled(ev) && ev.groupId < 0xffffffffffffffffn) {
      return this.requestKeyframe(ev, ev.groupId + 1n);
    } else {
      return this.requestKeyframe(ev);
    }
  }

  // An IDR for a future group can outrun a pending repair. Re-read the
  // active chain at each deadline. Never carry the payload into a timer.
  checkGap() {
    if (!this.recovery || !this.current || this.next == null) return;
    const {repair, temporal} = this.recovery();
    if (!repair && !temporal) return;
    const now = performance.now();
    let first = null, count = 0, since = now, bypass = null;
    let expires = Infinity, newer = false;
    const successors = repair?.adaptive ? [] : null;
    for (const {ev, since: at, deadline} of this.pending) {
      if (repair?.selective && deadline > now && sameStream(ev, this.current) &&
          ev.groupId > this.current.groupId) newer = true;
      if (!sameGroup(ev, this.current) || ev.objectId <= this.next ||
          !this.scheduled(ev) || deadline <= now) continue;
      if (!first || ev.objectId < first.objectId) first = ev;
      since = Math.min(since, at);
      expires = Math.min(expires, deadline);
      if (successors) {
        const distance = Number(ev.objectId - this.next);
        if (distance <= SCHEDULED_FRAMES) successors[distance - 1] = ev;
      }
      count++;
      if (temporal && ev.previous != null && ev.previous === this.references?.[ev.temporalId] &&
          ev.temporalId < temporal.layers - 1 && (!bypass || ev.objectId < bypass.objectId)) bypass = ev;
    }
    if (!first) return;
    const single = count === 1 && repair?.adaptive && !temporal && !newer &&
      first.objectId === this.next + 1n && repair.allowSingle(first.track, now);
    if (!bypass && (!repair || (count < 2 && !single))) return;
    const gap = this.gap ??= {start: Math.max(since, this.advancedAt), requested: false, refreshed: false};
    clearTimeout(gap.timer);
    const age = now - gap.start;
    let wait = Infinity;
    if (bypass) {
      // A lower layer is usable independently only when the authenticated
      // dependency points at the last submitted picture of its decoding
      // target. Don't restart the full wait after an intentional SFU cut.
      const remaining = temporal.waitMs - (now - since);
      if (remaining <= 0) {
        temporal.stats.skipped += Number(bypass.objectId - this.next);
        for (const entry of this.pending) {
          if (sameGroup(entry.ev, bypass) && entry.ev.objectId <= bypass.objectId) this.remove(entry);
        }
        this.next = bypass.objectId;
        this.push(bypass);
        return;
      }
      wait = remaining;
    }
    if (repair && !bypass) {
      if (!gap.requested) {
        let delay = gap.retryAt ?? repair.delayMs;
        if (successors && !single && !gap.retryAt && !newer) {
          // A second hole stops this repair's immediate benefit. Only
          // count scheduled successors from this same authenticated GOP.
          let run = 0, displayUntil = -Infinity;
          while (successors[run]) {
            const pts = Number(successors[run++].schedule.presentAtUs);
            displayUntil = Math.max(displayUntil, (pts + DISPLAY_LIMIT_US) / 1000);
          }
          delay = repair.gapDelay(first.track, gap.start, run, displayUntil, expires, now);
        }
        if (age >= delay) {
          gap.requested = true;
          const retry = repair.request(first, this.next, this.lastTimestampUs,
            repair.selective ? {age, deadline: expires, newer, triggerMs: delay, single} : null);
          if (retry > 0 && !gap.retryAt && age + retry < REPAIR_WAIT_MS) {
            gap.requested = false;
            gap.retryAt = age + retry;
            wait = Math.min(wait, retry);
          }
        } else wait = Math.min(wait, delay - age);
      }
      // A single FETCH cannot close a run of missing references. Allow
      // one reorder interval before racing it with the next IDR. Deltas
      // from a newer group already signal an IDR on its way.
      const multiple = first.objectId > this.next + 1n;
      const automatic = repair.adaptive && !repair.refreshMs && !newer && !temporal && now < this.refreshAfter;
      if (count >= 2 && (automatic || repair.refreshMs) && !gap.refreshed && this.refreshAfter !== Infinity) {
        let refreshMs = repair.refreshMs || repair.referenceWait(first.track, now, multiple,
          (Number(first.schedule.presentAtUs) + DISPLAY_LIMIT_US) / 1000 - gap.start);
        // A missing first delta blocks the entire GOP. Later holes must
        // also stall visible progress before asking for a costly refresh.
        if (automatic && this.next !== 1n) {
          const lead = multiple ? 80 : 40;
          refreshMs = Math.max(refreshMs, this.refreshAfter - lead - gap.start);
        }
        if (age >= refreshMs) {
          gap.refreshed = true;
          repair.stats.earlyRefresh++;
          // Keep the ordinary deadline if a prior request still owns the
          // per-track slot. An accepted request consumes this feedback turn.
          if (this.requestRefresh(first) !== false) {
            this.refreshAfter = Infinity;
            if (automatic) {
              if (multiple) repair.stats.multiRefresh++;
              else repair.stats.referenceRefresh++;
            }
          }
        } else wait = Math.min(wait, refreshMs - age);
      }
    }
    if (Number.isFinite(wait)) gap.timer = setTimeout(() => this.checkGap(), Math.ceil(wait));
  }

  // A burst of deltas can be followed by silence. Once two authenticated
  // frames confirm the gap, do not depend on a third arrival for feedback.
  // Recheck the live queue and latest visible submission when the timer
  // fires. Never retain a frame in the timer or extend its repair budget.
  checkRefresh() {
    this.checkGap();
    if (!this.current || this.pending.size < 2 || this.refreshAfter === Infinity) return;
    let candidate = null;
    for (const {ev} of this.pending) {
      if (!this.scheduled(ev) || !sameStream(ev, this.current)) continue;
      if (candidate) {
        const remaining = this.refreshAfter - performance.now();
        if (remaining <= 0) {
          this.refreshAfter = Infinity;
          this.requestRefresh(ev);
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
    this.clearGap();
    this.advancedAt = now;
    this.lastTimestampUs = ev.timestampUs;
    if (ev.isKeyframe) this.references = null;
    if (ev.temporalId != null) {
      this.references ??= [];
      for (let i = ev.temporalId; i < 3; ++i) this.references[i] = ev.objectId;
    }
    const hidden = ev.schedule?.kind === "DropLate" ||
      lateUs(ev, now) > DISPLAY_LIMIT_US || this.superseded(ev, now);
    // A decoder-only delta cannot end a visible freeze. Give the new
    // reference chain one repair window, then let feedback race repair.
    if (!hidden || ev.isKeyframe) this.refreshAfter = now + REPAIR_WAIT_MS;
    this.next = ev.objectId + 1n;
    this.submit(ev, hidden);
    // A rejected submission interrupts the chain synchronously. Decoder
    // input is distinct from authenticating a copy or painting a frame.
    if (this.next !== null && (ev.fetched || ev.isKeyframe)) this.recovery?.().repair?.submitted?.(ev);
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
          // Scheduled frames already have an absolute timer, including
          // any feedback before expiry. Only shorten an ordinary IDR wait.
          if (!this.scheduled(entry.ev) && (!cur || !sameGroup(ev, cur))) {
            this.armTimer(entry, performance.now() < this.repairUntil ? MAX_REPAIR_WAIT_MS : GAP_WAIT_MS);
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
    if (this.pending.size) this.checkRefresh();
  }
}
