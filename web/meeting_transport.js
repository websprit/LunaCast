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
const PREPARE_LEAD_MS = 2000;
const slow = (from, to) =>
  (to.video - from.video) * 1000 < MIN_VIDEO_FPS * (to.now - from.now);

export class AutoTransportHealth {
  constructor() {
    this.reset();
  }

  reset(point = null) {
    this.history = point ? [point] : [];
    this.haveVideo = false;
    this.unanswered = null;
    this.lastFrame = this.lastActive = point?.now;
  }

  recoveredDuringSetup(now, stats) {
    const last = this.history.at(-1);
    if (!last) return false;
    const frames = stats.decodedVideoFrames - last.video;
    if (this.unanswered) {
      return !this.unanswered() || frames > 0 || stats.rxVideoFrames > last.rx ||
        stats.decodedAudioFrames > last.audio;
    }
    return frames * 1000 >= MIN_VIDEO_FPS * Math.max(WARNING_MS, now - last.now);
  }

  // Spend at most the last two seconds of a credible outage preparing
  // WSS. The caller still needs a separate "switch" decision to adopt it.
  canPrepare(blocked) {
    const point = this.history.at(-1);
    if (this.unanswered) return point.now - this.probedAt >= STALL_MS - PREPARE_LEAD_MS;
    const recent = this.history.findLast(p => point.now - p.now >= WARNING_MS);
    if (!recent) return false;
    const deadline = blocked || point.rx > recent.rx ? STALL_MS :
      this.haveVideo ? AUDIO_ONLY_MS : FIRST_PICTURE_MS;
    if (point.now - this.lastFrame >= deadline - PREPARE_LEAD_MS) return true;
    const first = this.history[0];
    return this.haveVideo && point.now - first.now >= LOW_RATE_MS - PREPARE_LEAD_MS && slow(first, point);
  }

  // An isolated empty sample is neither a recovery nor evidence of a
  // fresh stall. observe() resets the history after IDLE_MS of silence.
  waitingForTraffic(now) {
    return this.history.length > 1 && this.lastActive < now;
  }

  observe(now, cameras, stats, blocked = false, probe = null) {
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
    const media = video > previous.video || rx > previous.rx || audio > previous.audio;
    // A late reply or a returning frame ends this outage. Do not count
    // the silent interval towards the next low-frame-rate decision.
    if (this.unanswered && (media || !this.unanswered())) {
      this.reset(point);
      this.haveVideo = video > previous.video;
      return "ok";
    }
    const active = blocked || media;
    if (active) {
      this.lastActive = now;
      this.unanswered = null;
    } else if (!this.unanswered && this.haveVideo && probe && now - this.lastActive >= WARNING_MS) {
      // Only a previously playing camera qualifies. A catalog response
      // returns to idle, so a quiet room never sends periodic probes.
      this.unanswered = probe();
      this.probedAt = now;
      if (!this.unanswered) {
        this.reset(point);
        return "ok";
      }
    }
    // A short audio gap may accompany a stalled camera. Do not turn a
    // completely idle call into an outage when the first packet returns.
    if (!this.unanswered && now - this.lastActive >= IDLE_MS) {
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
    if (this.unanswered) {
      if (now - this.probedAt >= STALL_MS) return "switch";
      return this.canPrepare(blocked) ? "poor" : "ok";
    }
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
    if (!ready && !session.closed) session.close({notify: false});
  }
}

// A candidate owns its ticket, socket and abort signal until adoption.
// Keep sampling the live call while preparing. Never publish or subscribe
// on the replacement before the live call actually needs it.
export function createAutoHandoff({
  current, cameras, stats, wsUrl, authorize, create, adopt, status, probe, now = () => performance.now(),
}) {
  const health = new AutoTransportHealth();
  let pending = null, stopped = false, retryAt = 0, nextWarmup = 0;

  function cancel() {
    const attempt = pending;
    pending = null;
    if (!attempt) return;
    attempt.controller.abort();
    attempt.session?.close({notify: false});
  }

  function reset() {
    const disconnected = pending?.disconnected;
    cancel();
    health.reset();
    if (disconnected && !stopped && current()) {
      // Visibility or authorization changed while replacing a dead call.
      // There is no live transport left to return to.
      stop();
      disconnected();
      return;
    }
    if (!stopped && current()) status("ok");
  }

  function stop() {
    stopped = true;
    cancel();
  }

  function eligible(a) {
    return !stopped && pending === a && current() &&
      stats.e2eeAuthFailures === a.errors &&
      (a.disconnected != null || (cameras() === a.cameras && !health.recoveredDuringSetup(now(), stats)));
  }

  function failed(a) {
    if (pending !== a) return;
    if (a.disconnected) return reset();
    const relevant = eligible(a);
    cancel();
    health.reset();
    if (!relevant) return;
    retryAt = now() + 60_000;
    status("unavailable");
  }

  function commit(a) {
    if (!a.ready || !a.switching) return;
    if (!eligible(a)) return reset();
    if (a.session.closed) return failed(a);
    pending = null;
    stopped = true;
    status("switch");
    adopt({...a.ready, requestedAt: a.requestedAt});
  }

  async function prepare(a) {
    try {
      a.ready = await prepareWebSocket({
        current: () => eligible(a), wsUrl,
        authorize: () => authorize(a.controller.signal),
        create: token => {
          a.session = create(token, () => failed(a));
          return a.session;
        },
      });
    } catch {
      return failed(a);
    }
    if (pending !== a) return;
    if (!a.ready || !eligible(a)) return failed(a);
    commit(a);
  }

  function tick(blocked) {
    if (stopped || !current() || pending?.disconnected) return;
    const time = now();
    if (time < retryAt) return;
    const ids = cameras();
    const state = health.observe(time, ids, stats, blocked, probe);
    if (state === "ok") {
      if (pending && health.waitingForTraffic(time)) return;
      cancel();
      status("ok");
      return;
    }
    const switching = state === "switch";
    if (pending) {
      if (pending.session?.closed) return failed(pending);
      if (switching) {
        pending.switching = true;
        commit(pending);
      } else if (!pending.switching && time - pending.requestedAt >= LOW_RATE_MS) {
        // A fluctuating camera can hover just below the warning threshold.
        // Never retain an idle second connection for an unbounded period.
        cancel();
        status("poor");
      }
      return;
    }
    if (!switching && (time < nextWarmup || !health.canPrepare(blocked))) {
      status("poor");
      return;
    }
    // Limit speculative ticket requests during intermittent recoveries.
    // A confirmed outage can always start its own preparation.
    nextWarmup = time + 15_000;
    pending = {
      cameras: ids, errors: stats.e2eeAuthFailures, requestedAt: time,
      controller: new AbortController(), switching, disconnected: null,
    };
    status("checking");
    return prepare(pending);
  }

  function lost(disconnected = () => {}) {
    if (stopped || !current()) return;
    if (!pending || pending.errors !== stats.e2eeAuthFailures || pending.session?.closed) {
      stop();
      adopt();
      return;
    }
    pending.disconnected = disconnected;
    pending.switching = true;
    commit(pending);
  }
  return {tick, reset, stop, lost};
}
