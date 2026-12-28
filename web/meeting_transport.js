// Only the meeting knows when there is an accepted camera subscription,
// visible output and a fresh ticket available for changing transports.
const WINDOW_MS = 3000;
const MIN_VIDEO_FPS = 3;

export class AutoTransportHealth {
  constructor() {
    this.reset();
  }

  reset() {
    this.sample = null;
    this.poor = 0;
  }

  recoveredDuringSetup(now, stats) {
    if (!this.sample) return false;
    const frames = stats.decodedVideoFrames - this.sample.video;
    return frames * 1000 >= MIN_VIDEO_FPS * Math.max(WINDOW_MS, now - this.sample.now);
  }

  observe(now, cameras, stats, blocked = false) {
    const {decodedVideoFrames: video, rxVideoFrames: rx, decodedAudioFrames: audio,
      e2eeAuthFailures: errors} = stats;
    const previous = this.sample;
    if (!cameras || !previous || previous.cameras !== cameras ||
        now < previous.now || now - previous.now > 2 * WINDOW_MS ||
        video < previous.video || rx < previous.rx || audio < previous.audio ||
        errors !== previous.errors) {
      this.reset();
      if (cameras) this.sample = {now, cameras, video, rx, audio, errors};
      return "ok";
    }
    const elapsed = now - previous.now;
    if (elapsed < WINDOW_MS) return this.poor ? "poor" : "ok";
    this.sample = {now, cameras, video, rx, audio, errors};
    const frames = video - previous.video;
    const activity = frames > 0 || rx > previous.rx || blocked;
    if (frames * 1000 >= MIN_VIDEO_FPS * elapsed || (!activity && audio === previous.audio)) {
      this.poor = 0;
      return "ok";
    }
    // Allow extra time for a stopped video stream with only audio flowing.
    // It can take several RTTs to wake a paused publisher and receive an IDR.
    return ++this.poor >= (activity ? 3 : 5) ? "switch" : "poor";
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
