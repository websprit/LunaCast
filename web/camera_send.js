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
  }

  // Under persistent pressure leave one capture interval for outstanding
  // writes to drain. A requested IDR bypasses thinning, never a full queue.
  captureScale(occupancy, now, lastSend, forceKeyframe) {
    const scale = this.sample(occupancy, now);
    if (!forceKeyframe && scale <= 0.25 && occupancy >= RESUME &&
        lastSend !== null && now - lastSend < 60) return 0;
    return scale;
  }

  // Space large IDRs farther apart at low bitrate. If capture slows down,
  // refresh on the first submitted frame after 15 nominal 24 fps intervals.
  keyframeDue(encodedCount, lastKeyframeMs, now) {
    return encodedCount >= (this.scale <= 0.25 ? 16 : 12) ||
      lastKeyframeMs === null || now - lastKeyframeMs >= 625;
  }

  sample(occupancy, now = performance.now()) {
    if (occupancy >= PAUSE) this.stalled = true;
    if (occupancy <= RESUME) this.stalled = false;
    if (occupancy >= BUSY) {
      this.congestedSince ??= now;
      // Allow a short burst, then wait for the lower bitrate to take effect.
      const sustained = now - this.congestedSince >= 100 && now - this.lastDecrease >= 400;
      if (occupancy >= CRITICAL || sustained) {
        this.scale = occupancy >= CRITICAL ? MIN_SCALE : Math.max(MIN_SCALE, this.scale / 3);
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
