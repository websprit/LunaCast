// Sample once per capture, before encoding any rendition. WebTransport's
// outstanding writes include streams waiting for the local close to settle.
// A raw camera frame can be skipped safely; an already encoded delta cannot.
// With 32 slots and 24 camera + 50 microphone objects/s, 11 outstanding
// streams represent about 150 ms of media. Reserve seven slots for audio.
const BUSY = 11 / 32;
const CRITICAL = 17 / 32;
const PAUSE = 25 / 32;
const RESUME = 13 / 32;
const HEALTHY = 9 / 32;
const MIN_SCALE = 1 / 8;
const PROBE_INTERVAL_MS = 100;

// Preserve a resume and local requests (rotation, camera restart, failed
// admission). Only a numbered, redundant peer request may be coalesced.
export function applyCameraUpdate(layer, update, now = performance.now()) {
  const resume = layer.dynacastPaused && update.paused === false;
  if (update.paused != null) layer.dynacastPaused = update.paused;
  const st = layer.streamState;
  const target = update.requestedGroup;
  if (!resume && update.requestKeyframe && target > 0n &&
      ((st.admittedGroup >= target && now - st.admittedAt < 400) ||
       (st.encodingGroup >= target && now - st.encodingSince < 200))) return true;
  if (update.requestKeyframe || update.paused === false) layer.needsKeyframe = true;
  return false;
}

// A queued send may settle after a newer IDR, camera restart or leave.
// All dependent frames in one damaged chain share a single IDR request.
export function cameraOpenRecovery(state, groupId, active, requestKeyframe) {
  const current = () => active() && !state.closed && state.groupId === groupId &&
    state.openFailedGroup !== groupId && !(state.encodingGroup > groupId);
  return {
    current,
    refresh(now = performance.now()) {
      if (!current()) return;
      // Ask immediately. If the next group is refused too, keep the IDR
      // armed but give the peer a short chance to grant more credit.
      const repeat = state.openFailedGroup === groupId - 1n && now - state.openFailedAt < 250;
      state.openRetryAfter = repeat ? now + 100 : 0;
      state.openFailedAt = now;
      state.openFailedGroup = groupId;
      requestKeyframe();
    },
  };
}

// A new IDR can arrive while the preceding GOP still occupies half the
// WT slots. Give the encoder a temporary smaller target rather than queue
// an extra picture or change dimensions mid-call. This is a rate hint,
// not a guaranteed bound on the size of an encoded keyframe.
export function recoveryBitrate(layer, bitrate, now, occupancy) {
  if (layer.needsKeyframe && layer.lastKeyframeMs != null && occupancy >= CRITICAL) {
    layer.reducedUntil = now + 250;
  }
  return now < layer.reducedUntil ? Math.max(64000, Math.round(bitrate * 0.7)) : bitrate;
}

// Divide the SFrame ciphertext evenly. Only the last source shard may
// need zero padding. Leave room for Base64, metadata and stream headers.
const SHARD_WIDTH = [720, 720, 512, 384]; // v1, followed by the three authenticated v2 profiles
export function keyShardLayout(bytes, profile = 0) {
  if (!Number.isInteger(bytes) || bytes < 1 || bytes > 16 * 1024 ||
      !Number.isInteger(profile) || profile < 0 || profile >= SHARD_WIDTH.length) return null;
  const count = Math.ceil(bytes / SHARD_WIDTH[profile]);
  return {count, size: Math.ceil(bytes / count)};
}

// One per opted-in camera. A slot can represent a small audio packet or
// a whole IDR. Also estimate how long the outstanding camera writes need
// to drain at the smaller of the target and recently completed byte rate.
// This measures local WebTransport write pressure, not a QUIC RTT.
export class CameraKeyBudget {
  constructor({adaptiveIdr = false} = {}) {
    this.adaptiveIdr = adaptiveIdr;
    this.profile = adaptiveIdr ? 1 : 0;
    this.target = 0;
    this.pressure = 0;
    this.lastSample = -Infinity;
    this.recoveringSince = null;
    this.reducedUntil = -Infinity;
    this.lastKeyAt = -Infinity;
    this.stats = {
      keyTargets: 0, keyReduced: 0, keyCritical: 0, keyBytes: 0,
      keyParityZero: 0, keyParityOne: 0, keyParityTwo: 0,
    };
    if (adaptiveIdr) Object.assign(this.stats, {
      keyParityThree: 0, keyNarrow: 0, keyOversized: 0, deliveryReduced: 0,
    });
  }

  // The receiver acknowledges authenticated media. This elapsed time
  // includes the return path. Allow 100 ms of slack, ignore stale reports
  // and apply each observation at most once, only to an IDR.
  delivery(delayMs, bytes, now = performance.now()) {
    if (!this.adaptiveIdr || !Number.isFinite(delayMs) || delayMs <= 450 || delayMs > 2000 ||
        !Number.isSafeInteger(bytes) || bytes <= 0) return;
    // A fast receipt for a neighboring group can overtake a slow one.
    // Keep the strongest pending adjustment without renewing its age.
    const severity = Math.min(1, (delayMs - 450) / 350) * Math.min(1, bytes / 4000);
    if (this.receipt && now - this.receipt.at <= 2500 && this.receipt.severity >= severity) return;
    this.receipt = {severity, at: now};
  }

  sample(occupancy, writes, now) {
    const target = this.target / 8000;
    const drain = writes?.bytesPerMs > 0 && now - writes.lastRelease <= 500
      ? Math.min(target, writes.bytesPerMs) : target;
    const pending = writes?.pendingBytes ?? 0;
    const blocked = pending > 0 && writes.windowStart != null &&
      now - Math.max(writes.windowStart, writes.lastRelease) >= 500;
    const delay = blocked ? Infinity : pending / drain;
    const level = occupancy >= CRITICAL || delay >= 260 ? 2 :
      occupancy >= BUSY || delay >= 160 ? 1 : 0;
    // Enter pressure immediately. Require a lower watermark for 200 ms
    // before restoring redundancy. A paused camera proves no recovery.
    const clear = this.pressure === 2 ? occupancy <= RESUME && delay <= 200 :
      occupancy <= HEALTHY && delay <= 120;
    if (now - this.lastSample > 320) this.recoveringSince = null;
    this.lastSample = now;
    if (level >= this.pressure || !clear) {
      this.pressure = Math.max(level, this.pressure);
      this.recoveringSince = null;
    } else {
      this.recoveringSince ??= now;
      if (now - this.recoveringSince >= 200) {
        this.pressure--;
        this.recoveringSince = null;
      }
    }
    return {delay, drain};
  }

  // Called before encode for both periodic and explicitly requested IDRs.
  // Aim to fit the previous key and pending writes in 320 ms. The encoder
  // rate is a hint. Bound its effect on quality and restore it after the
  // first few deltas rather than reducing the entire GOP.
  bitrate(target, keyFrame, occupancy, writes, now = performance.now()) {
    // At 24 fps a target near one packet per frame leaves little room
    // for LOC, SFrame and QUIC headers. Preserve the normal high-rate
    // adaptation and all capture, reference and display deadlines.
    if (this.adaptiveIdr && target <= 1150 * 8 * 24 && writes?.referencePressure?.(now)) {
      target = Math.max(64_000, Math.round(target * 0.93));
    }
    this.target = target;
    const {delay, drain} = this.sample(occupancy, writes, now);
    if (keyFrame) {
      this.stats.keyTargets++;
      const critical = this.pressure === 2;
      if (critical) this.stats.keyCritical++;
      const estimate = now - this.lastKeyAt <= 3000 ? this.lastKeyBytes : 0;
      const fit = estimate ? (320 - delay) * drain / estimate : 1;
      const ceiling = critical ? 0.70 : this.pressure ? 0.90 : 1;
      const floor = critical ? 0.50 : this.pressure ? 0.75 : 0.85;
      const scale = Math.min(ceiling, Math.max(floor, fit));
      this.limit = Math.max(64_000, Math.round(target * scale));
      this.reducedUntil = now;
      if (this.limit < target) {
        this.reducedUntil += critical ? 250 : 125;
        this.stats.keyReduced++;
      }
    }
    const rate = now < this.reducedUntil ? Math.min(target, this.limit) : target;
    if (!keyFrame || !this.receipt) return rate;
    const {at, severity} = this.receipt;
    this.receipt = null;
    if (now - at > 2500) return rate;
    // A large late IDR and a busy queue justify a stronger cut. Keep
    // the ordinary post-IDR rate and pressure hysteresis independent.
    const cut = severity * (this.pressure ? 0.25 : 0.15);
    const hint = Math.max(64_000, Math.round(Math.max(target * 0.5, rate * (1 - cut))));
    if (hint < rate) this.stats.deliveryReduced++;
    return Math.min(rate, hint);
  }

  // Maximize visible tail coverage, not equation count. The first
  // complete shard must remain visible on the ordered stream. Reserve
  // 116 bytes for the encoded equation header, SFrame and JSON wrapper.
  plan(bytes, occupancy, delay, available) {
    if (occupancy >= 20 / 32 || delay >= 260 || !(available > 0)) return 0;
    const limit = this.pressure === 2 || occupancy >= 15 / 32 ? 1 : this.pressure ? 2 : 3;
    let best = 0, count = 0;
    for (let profile = 1; profile < SHARD_WIDTH.length; profile++) {
      const layout = keyShardLayout(bytes, profile);
      const cost = 4 * Math.ceil(layout.size / 3) + 116;
      const n = Math.min(limit, layout.count - 1, Math.floor(available / cost));
      const tail = bytes - (layout.count - n) * layout.size;
      if (tail > best) {
        this.profile = profile;
        best = tail;
        count = n;
      }
    }
    if (count && this.profile > 1) this.stats.keyNarrow++;
    return count;
  }

  // Check again just before admission. Crypto and encoding can outlast
  // the free slots seen at capture. Never drop the actual IDR for parity.
  parity(bytes, occupancy, writes, now = performance.now(), creditBytes = Infinity) {
    const layout = keyShardLayout(bytes);
    if (Number.isSafeInteger(bytes) && bytes > 0) {
      this.stats.keyBytes += bytes;
      if (this.adaptiveIdr && !layout) this.stats.keyOversized++;
      this.lastKeyAt = now;
      this.lastKeyBytes = bytes;
    }
    let count = 0;
    if (layout && layout.count > 1 && this.target > 0) {
      const {delay, drain} = this.sample(occupancy, writes, now);
      const eventBytes = 4 * Math.ceil(layout.size / 3) + 100;
      const available = (420 - delay) * drain - bytes;
      if (this.adaptiveIdr) {
        count = this.plan(bytes, occupancy, delay, Math.min(available, creditBytes));
      } else if (this.pressure < 2 && available >= eventBytes) {
        count = !this.pressure && layout.count >= 4 && available >= 2 * eventBytes ? 2 : 1;
      }
    }
    if (count === 3) this.stats.keyParityThree++;
    else if (count === 2) this.stats.keyParityTwo++;
    else if (count === 1) this.stats.keyParityOne++;
    else this.stats.keyParityZero++;
    return count;
  }
}

// Keep the single camera's capture, track identity and bitrate budget fixed
// across size experiments. Only change the encoder at a keyframe boundary.
const HEIGHTS = [720, 540, 360, 270];
const RECOVERY_SCALE = [1, 0.55, 0.3, MIN_SCALE];

export class CameraResolution {
  constructor(mode = "720p") {
    // Ramp changes only the initial size and rate. Recovery still uses
    // the same sustained occupancy checks and keyframe boundaries.
    const ramp = mode === "adaptive-ramp";
    this.adaptive = mode === "adaptive" || ramp;
    this.initialScale = ramp ? MIN_SCALE : 1;
    this.index = this.adaptive ? (ramp ? 2 : 0) : ["720p", "540p", "360p"].indexOf(mode);
    if (this.index < 0) throw new RangeError("Unknown single camera resolution");
    this.direction = 0;
    this.lastSample = -Infinity;
  }

  get height() {
    return HEIGHTS[this.index];
  }

  get width() {
    return this.height * 16 / 9;
  }

  sample(scale, occupancy, now, atKeyframe) {
    if (!this.adaptive) return;
    // The existing bitrate controller already filters transient pressure.
    // Require sustained low rate before resizing. Reserve 270p for a
    // persistently critical backlog even at the minimum bitrate.
    const lower = this.index === 0 ? scale <= 1 / 3 :
      this.index === 1 ? scale <= 0.2 :
      this.index === 2 && scale <= MIN_SCALE && occupancy >= CRITICAL;
    const higher = this.index > 0 && occupancy < CRITICAL && scale >= RECOVERY_SCALE[this.index];
    const direction = lower ? 1 : higher ? -1 : 0;
    // A muted camera or suspended page cannot prove continuous pressure.
    if (direction !== this.direction || now - this.lastSample > 320) {
      this.direction = direction;
      this.since = now;
    }
    this.lastSample = now;
    if (direction && atKeyframe && now - this.since >= (lower ? 1500 : 5000)) {
      this.index += direction;
      this.direction = 0;
    }
  }
}

// Only the opted-in camera feeds this meter. Byte counts cover local WT
// open/write/close operations, not QUIC packets or remote delivery. Keep
// neither the payload nor a list of old streams after they settle.
export class CameraWrites {
  constructor() {
    this.pendingBytes = 0;
    this.drainedBytes = 0;
    this.windowStart = null;
    this.bytesPerMs = 0;
    this.lastRelease = -Infinity;
    this.idr = null;
    this.referenceUntil = -Infinity;
    this.sampleCount = this.slowCount = 0;
    this.sawFast = this.sawWide = false;
  }

  referencePressure(now) {
    return now < this.referenceUntil && now - this.lastRelease < 500;
  }

  begin(bytes, keyframe, now = performance.now()) {
    if (this.pendingBytes === 0 && now - this.lastRelease > 500) {
      this.windowStart = now;
      this.drainedBytes = this.bytesPerMs = 0;
    }
    this.pendingBytes += bytes;
    const write = {bytes, keyframe, start: now, written: false};
    if (keyframe) this.idr = write;
    return write;
  }

  finish(write, success, now = performance.now()) {
    this.pendingBytes -= write.bytes;
    if (this.idr === write) this.idr = null;
    if (!success) return;
    // FIN duration includes transport backpressure and acknowledgement
    // delay. A consistently high RTT or one slow close is insufficient.
    if (now - this.lastRelease >= 500) {
      this.referenceUntil = -Infinity;
      this.sampleCount = this.slowCount = 0;
      this.sawFast = this.sawWide = false;
    }
    if (!write.keyframe) {
      const age = now - write.start;
      if (age >= 160) this.slowCount++;
      if (age < 100) this.sawFast = true;
      if (write.bytes >= 1080) this.sawWide = true;
      if (++this.sampleCount === 16) {
        if (this.slowCount >= 2 && this.sawFast && this.sawWide) this.referenceUntil = now + 2500;
        this.sampleCount = this.slowCount = 0;
        this.sawFast = this.sawWide = false;
      }
    }
    this.lastRelease = now;
    this.drainedBytes += write.bytes;
    const elapsed = now - this.windowStart;
    if (elapsed >= 500) {
      this.bytesPerMs = this.drainedBytes / elapsed;
      this.drainedBytes = 0;
      this.windowStart = now;
    }
  }

  // A large IDR may take several capture intervals to release. Apply
  // the 60 ms spacing rule only to early deltas, never wait for the FIN.
  shouldSpace(layer, now, scale) {
    const n = layer.encodedCount;
    const idr = this.idr;
    if (!idr || n < 1 || n > 3 || idr.start < layer.lastKeyframeMs) return false;
    if (!idr.written) return true;
    const target = layer.bps * scale / 8000;
    const drain = this.bytesPerMs && now - this.lastRelease < 500
      ? Math.min(target, this.bytesPerMs) : target;
    // Require both a multi-packet keyframe and a significant outstanding
    // byte budget. Increase the threshold after each early delta.
    return idr.bytes >= 3072 && this.pendingBytes >= drain * (100 + 75 * (n - 1));
  }
}

export class CameraSendBudget {
  constructor(initialScale = 1) {
    this.scale = initialScale;
    this.congestedSince = null;
    this.healthySince = null;
    this.lastDecrease = -Infinity;
    this.stalled = false;
    this.critical = false;
  }

  // Under persistent pressure leave one capture interval for outstanding
  // writes to drain. A requested IDR bypasses thinning, never a full queue.
  captureScale(occupancy, now, lastSend, forceKeyframe, renditions, probeSlots = 0) {
    const scale = this.sample(occupancy, now);
    if (!scale) {
      // FIN latency alone can keep the pause latch set for several RTTs.
      // Allow one low-rate capture at a time without releasing the latch.
      if (!probeSlots || (lastSend !== null && now - lastSend < PROBE_INTERVAL_MS)) return 0;
      let active = 0;
      for (const layer of renditions ?? []) if (!layer.dynacastPaused) active++;
      return active && active <= probeSlots ? MIN_SCALE : 0;
    }
    if (forceKeyframe || lastSend === null || now - lastSend >= 60) return scale;
    // The first delta can queue behind a multi-packet IDR before the
    // outstanding stream count rises. Space captures before encoding.
    let space = scale <= 0.25 && occupancy >= RESUME;
    for (const layer of renditions ?? []) {
      if (layer.dynacastPaused) continue;
      if (layer.needsKeyframe) return scale;
      const writes = layer.streamState?.cameraWrites;
      if (writes ? writes.shouldSpace(layer, now, scale) : scale <= 0.25 && layer.encodedCount === 1) {
        space = true;
      }
    }
    return space ? 0 : scale;
  }

  // At a low rate an IDR can cost several ordinary frames. Limit periodic
  // refreshes to two seconds at 24 fps, keeping the shorter fallback when
  // capture itself falls below 16 fps. Explicit requests bypass this timer.
  keyframeDue(encodedCount, lastKeyframeMs, now, shortRefresh = false) {
    if (lastKeyframeMs === null) return true;
    const elapsed = now - lastKeyframeMs;
    if (this.scale > 0.25) return encodedCount >= 12 || elapsed >= 625;
    if (shortRefresh) return encodedCount >= 16 || elapsed >= 625;
    return encodedCount >= 48 || elapsed >= 2000 ||
      // A burst can also delay peer feedback. At critical occupancy
      // refresh an old GOP on the next admitted capture, never earlier.
      (elapsed >= 625 && (this.critical || encodedCount * 1000 < elapsed * 16));
  }

  // Call only for a layer about to encode. The first IDR under a new
  // SFrame key has no usable predecessor. If it is lost, the receiver
  // may ignore every delta for that key without requesting a refresh.
  beginFrame(layer, now) {
    const keyframe = layer.needsKeyframe ||
      this.keyframeDue(layer.encodedCount, layer.lastKeyframeMs, now, layer.shortRefresh);
    if (keyframe) {
      const kid = layer.frameEncryptor?.fn.kid;
      const rotated = layer.lastKeyframeKid != null && layer.lastKeyframeKid !== kid;
      // Also protect a large IDR still in flight across a bitrate cut.
      layer.shortRefresh = rotated || this.scale > 0.25;
      layer.lastKeyframeKid = kid;
      layer.lastKeyframeMs = now;
      layer.needsKeyframe = false;
    }
    layer.encodedCount = keyframe ? 1 : layer.encodedCount + 1;
    return keyframe;
  }

  sample(occupancy, now = performance.now()) {
    this.critical = occupancy >= CRITICAL;
    if (occupancy >= PAUSE) this.stalled = true;
    if (occupancy <= RESUME) this.stalled = false;
    if (occupancy >= BUSY) {
      this.congestedSince ??= now;
      // Allow a short burst, then wait for the lower bitrate to take effect.
      const sustained = now - this.congestedSince >= 100 && now - this.lastDecrease >= 400;
      if (this.critical || sustained) {
        this.scale = this.critical ? MIN_SCALE : Math.max(MIN_SCALE, this.scale / 3);
        this.lastDecrease = now;
      }
    } else {
      this.congestedSince = null;
    }
    if (occupancy > HEALTHY) {
      this.healthySince = null;
    } else {
      this.healthySince ??= now;
      if (now - this.healthySince >= 2500) {
        this.scale = Math.min(1, this.scale * 1.25);
        this.healthySince = now;
      }
    }
    return this.stalled ? 0 : this.scale;
  }
}
