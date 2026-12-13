// Sample once per capture, before encoding any rendition. WebTransport's
// outstanding writes include streams waiting for their FIN to be acknowledged.
// A raw camera frame can be skipped safely; an already encoded delta cannot.
// With 32 slots and 24 camera + 50 microphone objects/s, 11 outstanding
// streams represent about 150 ms of media. Reserve seven slots for audio.
const BUSY = 11 / 32;
const CRITICAL = 17 / 32;
const PAUSE = 25 / 32;
const RESUME = 13 / 32;
const HEALTHY = 9 / 32;
const MIN_SCALE = 1 / 8;

export class CameraSendBudget {
  constructor() {
    this.scale = 1;
    this.congestedSince = null;
    this.healthySince = null;
    this.lastDecrease = -Infinity;
    this.stalled = false;
    this.critical = false;
  }

  // Under persistent pressure leave one capture interval for outstanding
  // writes to drain. A requested IDR bypasses thinning, never a full queue.
  captureScale(occupancy, now, lastSend, forceKeyframe, renditions) {
    const scale = this.sample(occupancy, now);
    if (!scale || forceKeyframe || scale > 0.25 || lastSend === null || now - lastSend >= 60) return scale;
    // The first delta can queue behind a multi-packet IDR before the
    // outstanding stream count rises. Space captures before encoding.
    let afterKeyframe = false;
    for (const layer of renditions ?? []) {
      if (layer.dynacastPaused) continue;
      if (layer.needsKeyframe) return scale;
      if (layer.encodedCount === 1) afterKeyframe = true;
    }
    return afterKeyframe || occupancy >= RESUME ? 0 : scale;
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
