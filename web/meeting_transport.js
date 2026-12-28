// Sample only accepted foreground cameras. Compare wall time rather than
// counting timer callbacks: a nominal 1 s timer can miss a 3 s boundary.
const MIN_VIDEO_FPS = 3;
const WARNING_MS = 2000;
const IDLE_MS = 3000;
const STALL_MS = 4000;
const AUDIO_ONLY_MS = 5000;
const LOW_RATE_MS = 6000;
const FIRST_PICTURE_MS = 8000;
const MAX_SAMPLE_GAP_MS = 3500;
const slow = (from, to) =>
  (to.video - from.video) * 1000 < MIN_VIDEO_FPS * (to.now - from.now);

export class AutoTransportHealth {
  constructor() {
    this.reset();
  }

  reset(point = null) {
    this.history = point ? [point] : [];
    this.haveVideo = false;
    this.lastFrame = this.lastActive = point?.now;
  }

  recoveredDuringSetup(now, stats) {
    const last = this.history.at(-1);
    if (!last) return false;
    const frames = stats.decodedVideoFrames - last.video;
    return frames * 1000 >= MIN_VIDEO_FPS * Math.max(WARNING_MS, now - last.now);
  }

  observe(now, cameras, stats, blocked = false) {
    const {decodedVideoFrames: video, rxVideoFrames: rx, decodedAudioFrames: audio,
      e2eeAuthFailures: errors} = stats;
    const point = {now, cameras, video, rx, audio, errors};
    const previous = this.history.at(-1);
    if (!cameras || !previous || previous.cameras !== cameras ||
        now <= previous.now || now - previous.now > MAX_SAMPLE_GAP_MS ||
        video < previous.video || rx < previous.rx || audio < previous.audio ||
        errors !== previous.errors) {
      this.reset(cameras ? point : null);
      return "ok";
    }
    const active = blocked || video > previous.video || rx > previous.rx || audio > previous.audio;
    if (active) this.lastActive = now;
    // A short audio gap may accompany a stalled camera. Do not turn a
    // completely idle call into an outage when the first packet returns.
    if (now - this.lastActive >= IDLE_MS) {
      this.reset(point);
      return "ok";
    }
    if (video > previous.video) {
      // Exclude the wait for the first IDR from the running frame rate.
      if (!this.haveVideo) this.history = [previous];
      this.lastFrame = now;
      this.haveVideo = true;
    }
    const history = this.history;
    history.push(point);
    while (history.length > 1 && now - history[1].now >= LOW_RATE_MS) history.shift();
    const recent = history.findLast(p => now - p.now >= WARNING_MS);
    if (!active || !recent || !slow(recent, point)) return "ok";
    // Video arriving without output or blocked writes give stronger
    // evidence than audio alone. Allow a cold publisher time for an IDR.
    const frozen = now - this.lastFrame;
    if (frozen >= STALL_MS) {
      const deadline = this.haveVideo ? AUDIO_ONLY_MS : FIRST_PICTURE_MS;
      return blocked || rx > recent.rx || frozen >= deadline ? "switch" : "poor";
    }
    // A few isolated frames can prevent a complete freeze indefinitely.
    return this.haveVideo && now - history[0].now >= LOW_RATE_MS && slow(history[0], point)
      ? "switch" : "poor";
  }
}

// Do not release the working call until both WebSocket and MOQT SETUP
// succeed. The caller owns the returned session and handles the handoff.
export async function prepareWebSocket({current, authorize, create, wsUrl}) {
  if (!current()) return;
  const ticket = await authorize();
  if (!current()) return;
  const session = create(ticket.token);
  let ready = false;
  try {
    const info = await session.connect({mode: "ws", wsUrl});
    if (!current() || session.closed) return;
    ready = true;
    return {session, info, ticket};
  } finally {
    if (!ready) session.close({notify: false});
  }
}
