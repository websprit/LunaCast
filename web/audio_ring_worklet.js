// Constant-footprint AudioWorkletProcessor ring jitter buffer for LunaCast WebCodecs Opus playback.
// Replaces per-20ms AudioBufferSourceNode allocations (250 nodes/sec in a 6-party meeting) with a
// single persistent audio-thread ring buffer with smooth underrun fade and overflow trim.
class LunaAudioRingProcessor extends AudioWorkletProcessor {
  constructor() {
    super();
    this.cap = 16384; // ~341 ms @ 48 kHz mono
    this.ring = new Float32Array(this.cap);
    this.readPos = 0;
    this.writePos = 0;
    this.buffered = 0;
    this.primed = false;
    this.minPrimeSamples = 1920; // 40 ms target jitter cushion
    this.maxBufferedSamples = 12000; // 250 ms latency cap
    this.lastSample = 0;
    this.port.onmessage = (ev) => {
      const msg = ev.data;
      if (msg && typeof msg === "object" && msg.type === "clear") {
        // Barge-In `< 1 ms` flush: discard queued TTS/audio tail immediately while
        // preserving `this.lastSample` for click-free exponential decay in `process()`.
        this.readPos = this.writePos;
        this.buffered = 0;
        this.primed = false;
        return;
      }
      const pcm = msg;
      if (!(pcm instanceof Float32Array) || pcm.length === 0) return;
      // Drop oldest buffered audio smoothly when jitter queue exceeds latency ceiling.
      if (this.buffered + pcm.length > this.maxBufferedSamples) {
        const drop = this.buffered + pcm.length - this.minPrimeSamples;
        if (drop >= this.buffered) {
          this.readPos = this.writePos;
          this.buffered = 0;
        } else if (drop > 0) {
          this.readPos = (this.readPos + drop) % this.cap;
          this.buffered -= drop;
        }
      }
      for (let i = 0; i < pcm.length; i++) {
        this.ring[this.writePos] = pcm[i];
        this.writePos = (this.writePos + 1) % this.cap;
      }
      this.buffered += pcm.length;
      if (!this.primed && this.buffered >= this.minPrimeSamples) {
        this.primed = true;
      }
    };
  }

  process(_inputs, outputs) {
    const out = outputs[0];
    if (!out || out.length === 0) return true;
    const ch0 = out[0];
    const n = ch0.length;
    if (!this.primed || this.buffered < n) {
      // Smooth exponential decay on underrun to avoid hard click artifacts.
      let s = this.lastSample;
      for (let i = 0; i < n; i++) {
        s *= 0.85;
        ch0[i] = s;
      }
      this.lastSample = Math.abs(s) < 1e-5 ? 0 : s;
      if (this.buffered === 0) this.primed = false;
    } else {
      for (let i = 0; i < n; i++) {
        const v = this.ring[this.readPos];
        ch0[i] = v;
        this.readPos = (this.readPos + 1) % this.cap;
      }
      this.buffered -= n;
      this.lastSample = ch0[n - 1];
    }
    for (let c = 1; c < out.length; c++) {
      out[c].set(ch0);
    }
    return true;
  }
}

registerProcessor("luna-audio-ring", LunaAudioRingProcessor);
