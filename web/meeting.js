// LunaCast Minimal Closed-Loop Browser Video Meeting (`web/meeting.js`).
// Runs MOQT `draft-23`, LOC-05 (Frame Marking + RFC 6464 Audio Level), MSF Catalog diffing,
// and 500 ppm `SlewClock` inside `web/lunacast_wasm.wasm` via `web/lunacast_client.js`.
// Supports multi-party bidirectional Camera Simulcast (720p/1080p/360p, H.264 + optional H.265),
// Opus 48kHz Audio, dynamic 1080p Screen Share (`screen` track publish / PUBLISH_DONE unpublish),
// LAN multi-machine HTTPS (`certSha256` + same-origin `/ws` QMUX fallback), and clean leave/rejoin.

import { LunaCastSession, hexToCertBytes } from "./lunacast_client.js";
import { createMeetingCleanup } from "./meeting_lifecycle.js";
import { AutoTransportHealth, prepareWebSocket } from "./meeting_transport.js";
import { cleanMeetingUrl, meetingConfig, meetingRequest, checkTicket,
  validateTicketTargets, renewalDelay } from "./meeting_security.js";
import { AudioFrameOrder } from "./audio_reorder.js";
import { MAX_VIDEO_DECODE_QUEUE, VideoFrameOrder, takeKeyframeSlot } from "./video_reorder.js";
import { CameraResolution, CameraSendBudget, CameraWrites, CameraKeyBudget,
  applyCameraUpdate, cameraOpenRecovery, recoveryBitrate } from "./camera_send.js";
import { createRoomE2eeContext, E2eeEpochCoordinator, isSFrameTrack, SFrameReplayError } from "./e2ee_crypto.js";

const $ = (id) => document.getElementById(id);

const AUDIO_SAMPLE_RATE = 48_000;
const AUDIO_CHANNELS = 1;
const AUDIO_FRAME_SAMPLES = 960; // 20 ms @ 48 kHz
const MAX_ENCODER_QUEUE = 4;
const H264_CODEC = "avc1.420028";
const H265_CODEC = "hev1.1.6.L120.B0";
const SPEAKING_DBOV_THRESHOLD = 55; // <= 55 dBov attenuation (louder than -55 dBov)

const VIDEO_PROFILES = {
  "720p": {
    captureW: 1280,
    captureH: 720,
    badge: "360p + 720p",
    renditions: [
      { name: "video-360p", alias: 0n, w: 640, h: 360, bps: 500_000 },
      { name: "video-720p", alias: 1n, w: 1280, h: 720, bps: 1_500_000 },
    ],
  },
  "1080p": {
    captureW: 1920,
    captureH: 1080,
    badge: "360p + 1080p",
    renditions: [
      { name: "video-360p", alias: 0n, w: 640, h: 360, bps: 500_000 },
      { name: "video-1080p", alias: 1n, w: 1920, h: 1080, bps: 2_500_000 },
    ],
  },
  "360p": {
    captureW: 640,
    captureH: 360,
    badge: "180p + 360p",
    renditions: [
      { name: "video-180p", alias: 0n, w: 320, h: 180, bps: 180_000 },
      { name: "video-360p", alias: 1n, w: 640, h: 360, bps: 650_000 },
    ],
  },
  single720: {
    captureW: 1280,
    captureH: 720,
    badge: "720p",
    renditions: [{ name: "video-720p", alias: 0n, w: 1280, h: 720, bps: 1_500_000 }],
  },
  single1080: {
    captureW: 1920,
    captureH: 1080,
    badge: "1080p",
    renditions: [{ name: "video-1080p", alias: 0n, w: 1920, h: 1080, bps: 2_500_000 }],
  },
};

// Monotonic lifecycle epoch fencing async `joinMeeting` / `leaveMeeting` / `startScreenShare`.
let sessionEpoch = 0;
let session = null;
let pendingSession = null;
let sessionClockOriginMs = 0;
let catalogStreamId = null;
let catalogRetryTimer = null;
let subRetryTimer = null;
const subRetryCounts = new Map();
let latestCatalogTracks = [];
let fallbackCamFrameTimer = null;
let fallbackScreenFrameTimer = null;
let localSpeakTimer = null;
let copyInviteTimer = null;
let currentRoom = "";
let currentUid = "";
let selfNs = "";
let transportLabel = "-";
let activeE2eeCtx = null;
let activeE2eeCoordinator = null;
let e2eeHideAudioLevel = true;
const activeEncryptorRefs = []; // { uid, kind, fn, active }
let lastE2eeWarnMs = 0;

function createManagedEncryptorRef(uid, kind) {
  if (!activeE2eeCtx) return null;
  const ref = {
    uid,
    kind,
    fn: activeE2eeCtx.createStreamEncryptor(uid, kind),
    active: true,
  };
  activeEncryptorRefs.push(ref);
  return ref;
}

function refreshManagedEncryptors() {
  if (!activeE2eeCtx) return;
  for (let i = activeEncryptorRefs.length - 1; i >= 0; i -= 1) {
    const ref = activeEncryptorRefs[i];
    if (!ref.active) {
      activeEncryptorRefs.splice(i, 1);
      continue;
    }
    ref.fn = activeE2eeCtx.createStreamEncryptor(ref.uid, ref.kind);
  }
}

function syncE2eeBadgeAndControls() {
  const badge = $("badgeE2ee");
  const btnRatchet = $("btnRotateE2eeRatchet");
  const btnPass = $("btnRotateE2eePass");
  if (activeE2eeCtx && session) {
    if (badge) {
      badge.hidden = false;
      badge.textContent = `E2EE: e${activeE2eeCtx.epoch} · ${activeE2eeCtx.fingerprintHex.slice(0, 4)}`;
      badge.title = `RFC 9605 SFrame (${activeE2eeCtx.cipherSuiteName}) · Epoch ${activeE2eeCtx.epoch} · Key ID ${activeE2eeCtx.fingerprintHex}`;
      badge.className = "pill ok";
    }
    if (btnRatchet) btnRatchet.hidden = activePolicy?.requireE2ee;
    if (btnPass) btnPass.hidden = activePolicy?.requireE2ee;
  } else {
    if (badge) {
      badge.hidden = true;
      badge.title = "";
    }
    if (btnRatchet) btnRatchet.hidden = true;
    if (btnPass) btnPass.hidden = true;
  }
}

async function rotateE2eeRatchet({ steps = 1, graceMs = 10_000 } = {}) {
  if (activePolicy?.requireE2ee) throw new Error("Start a new protected meeting to change the key.");
  if (!activeE2eeCtx) throw new Error("E2EE is not active in this session");
  const nextEpoch = await activeE2eeCtx.rotateRatchet({ steps, graceMs });
  refreshManagedEncryptors();
  forceCameraKeyframe = true;
  screenForceKeyframe = true;
  syncE2eeBadgeAndControls();
  log(`E2EE ratcheted to epoch ${nextEpoch} (Key ID ${activeE2eeCtx.fingerprintHex}, grace=${graceMs}ms)`);
  return { epoch: nextEpoch, fingerprintHex: activeE2eeCtx.fingerprintHex };
}

async function rotateE2eePassphrase(newPassphrase, { graceMs = 10_000 } = {}) {
  if (activePolicy?.requireE2ee) throw new Error("Start a new protected meeting to change the key.");
  if (!activeE2eeCtx) throw new Error("E2EE is not active in this session");
  const nextEpoch = await activeE2eeCtx.rotatePassphrase(newPassphrase, { graceMs });
  refreshManagedEncryptors();
  forceCameraKeyframe = true;
  screenForceKeyframe = true;
  syncE2eeBadgeAndControls();
  log(`E2EE rotated with new passphrase to epoch ${nextEpoch} (Key ID ${activeE2eeCtx.fingerprintHex}, grace=${graceMs}ms)`);
  return { epoch: nextEpoch, fingerprintHex: activeE2eeCtx.fingerprintHex };
}

let portalConfig = null;
let activePolicy = null;
let renewalTimer = null;
let stopAutoMonitor = null;

let localMediaStream = null;
let synthVideoTimer = null;
let synthAudioTimer = null;
let localVideoEncoders = [];
let localAudioEncoder = null;
let localPublishedStreams = []; // { streamId, alias, name, kind }
const CAMERA_OFF = "events-lc-camera-off";
const CAMERA_OFF_E2EE = CAMERA_OFF + "-sframe";
let nextPublishAlias = 10n;
const REPAIR_PRESETS = new Map([
  ["adaptive-repair", "full"],
  ["adaptive-fetch", "adaptive"],
  ["adaptive-sliding", "sliding"],
  ["adaptive-idr", "idr"],
]);
const SLIDING_TIMELINE = "events-lc-slide-v1-sframe";
let forceCameraKeyframe = false;

let micEnabled = true;
let camEnabled = true;
let speakerEnabled = true;
let audioUsingSynthetic = false;
let activeVideoCodec = H264_CODEC;
let activeCodecChoice = "h264";

// Dynamic screen share state with monotonic operation fence (`screenOpSeq`) & transition task.
let screenActive = false;
let screenBusy = false;
let screenOpSeq = 0;
let screenStartTask = null;
let screenCancelRequested = false;
let screenStream = null;
let screenSynthTimer = null;
let screenEncoder = null;
let screenEncoderState = null;
let screenPubStreamId = null;
let screenForceKeyframe = false;
let screenDynacastPaused = false;
let screenTileEl = null;

// Web Audio playback context, compressor & AudioWorklet ring buffer loader.
let audioCtx = null;
let masterGain = null;
let masterCompressor = null;
let audioWorkletReady = false;
let audioWorkletLoading = null;
let statsUiTimer = null;
const lastIdrReqMs = new Map();

// Remote state keyed by `uid` and `subKey` / `trackKey`.
const activeSubs = new Map(); // subKey -> { streamId, uid, kind, name, bitrate, codec, trackKey }
const remoteParticipants = new Map(); // uid -> participant holder
const remoteScreens = new Map(); // uid -> screen holder
const trackKeyToSubKind = new Map(); // "room/r/u/name" -> { uid, kind, codec, channels }

let catalogReconcileRunning = false;
let pendingCatalogUpdate = null;

// Telemetry counters (including real WebCodecs output frame counts for automated Chrome E2E).
const stats = {
  rxVideoFrames: 0,
  rxAudioFrames: 0,
  rxScreenFrames: 0,
  decodedVideoFrames: 0,
  decodedAudioFrames: 0,
  decodedScreenFrames: 0,
  txVideoFrames: 0,
  txAudioFrames: 0,
  txScreenFrames: 0,
  e2eeEncryptedFrames: 0,
  e2eeDecryptedFrames: 0,
  e2eeAuthFailures: 0,
  e2eeReplayDrops: 0,
  rxHiddenAudioLevelFrames: 0,
};

function resetStats() {
  stats.rxVideoFrames = 0;
  stats.rxAudioFrames = 0;
  stats.rxScreenFrames = 0;
  stats.decodedVideoFrames = 0;
  stats.decodedAudioFrames = 0;
  stats.decodedScreenFrames = 0;
  stats.txVideoFrames = 0;
  stats.txAudioFrames = 0;
  stats.txScreenFrames = 0;
  stats.e2eeEncryptedFrames = 0;
  stats.e2eeDecryptedFrames = 0;
  stats.e2eeAuthFailures = 0;
  stats.e2eeReplayDrops = 0;
  stats.rxHiddenAudioLevelFrames = 0;
}

function log(msg) {
  const ts = new Date().toISOString().slice(11, 23);
  const el = $("log");
  if (el) {
    el.textContent = `[${ts}] ${msg}\n` + el.textContent.slice(0, 8000);
  }
}

function showLobbyError(msg) {
  const el = $("lobbyError");
  if (!el) return;
  if (!msg) {
    el.hidden = true;
    el.textContent = "";
  } else {
    el.hidden = false;
    el.textContent = msg;
  }
}

function updateParticipantCount() {
  const count = 1 + remoteParticipants.size;
  $("badgePeers").textContent = `Participants: ${count}`;
}

function defaultUid() {
  const suffix = Math.floor(100 + Math.random() * 900);
  return `user-${suffix}`;
}

function fetchTimeoutSignal(timeoutMs) {
  if (typeof AbortSignal !== "undefined" && typeof AbortSignal.timeout === "function") {
    return AbortSignal.timeout(timeoutMs);
  }
  return undefined;
}

async function initLobbyDefaults() {
  const clean = cleanMeetingUrl(location.href);
  if (clean.href !== location.href) history.replaceState(null, "", clean.href);
  if (!window.isSecureContext) {
    showLobbyError("Open the meeting using HTTPS.");
    return;
  }
  $("btnJoin").disabled = true;
  try {
    // A shared portal can reach the issuer through a second site. Allow a
    // slower first load while keeping the lobby locked until validation.
    const response = await fetch(new URL("./api/config", clean), {
      cache: "no-store", mode: "same-origin", credentials: "omit", redirect: "error", signal: fetchTimeoutSignal(12_000),
    });
    if (!response.ok) throw new Error("Meeting configuration unavailable.");
    const cfg = meetingConfig(await response.json(), clean.href);
    const q = clean.searchParams;
    $("roomInput").value = q.get("room") || cfg.defaultRoom || "";
    $("uidInput").value = q.get("uid") || (cfg.development ? defaultUid() : "");
    $("accessCodeField").hidden = !cfg.requiresAccessCode;
    $("accessCodeInput").required = cfg.requiresAccessCode;
    $("maxBitrateField").hidden = !cfg.development;
    if (cfg.development) {
      $("lobbyIntro").textContent = "Development meeting only. Enter a room ID and a name.";
      $("accessCodeHint").textContent = "Use the shared code supplied by the developer.";
      $("e2eeKeyHint").textContent = "Optional shared passphrase for SFrame test calls.";
      if (q.get("mode")) $("transportSelect").value = q.get("mode");
      if (q.get("vmode")) $("videoModeSelect").value = q.get("vmode");
      if (q.get("codec")) $("codecSelect").value = q.get("codec");
      window.__lunacastMeeting = developmentControls;
    }
    portalConfig = cfg;
    $("btnJoin").disabled = false;
  } catch {
    showLobbyError("Unable to verify meeting endpoints. Reload the page to retry.");
  }
}

function normalizeDecoderCodec(rawCodec, trackName = "") {
  const c = (rawCodec || "").trim();
  const n = (trackName || "").toLowerCase();
  if (c.startsWith("hev1.") || c.startsWith("hvc1.") || n.includes("h265") || n.includes("hevc")) {
    if (c.startsWith("hev1.")) return c;
    if (c.startsWith("hvc1.")) return `hev1.${c.slice(5)}`;
    return H265_CODEC;
  }
  return H264_CODEC;
}

async function resolveEncoderCodec(requestedChoice, width, height, bitrate, framerate) {
  if (requestedChoice !== "h265" || typeof VideoEncoder === "undefined") {
    return H264_CODEC;
  }
  if (typeof VideoEncoder.isConfigSupported === "function") {
    try {
      const probe = await VideoEncoder.isConfigSupported({
        codec: H265_CODEC,
        width,
        height,
        bitrate,
        framerate,
        latencyMode: "realtime",
        hardwareAcceleration: "prefer-hardware",
        hevc: { format: "annexb" },
      });
      if (probe && probe.supported) {
        return H265_CODEC;
      }
    } catch {
      // Fall through to H.264 fallback.
    }
  }
  log("H.265/HEVC hardware VideoEncoder unavailable on this device; falling back to H.264");
  return H264_CODEC;
}

async function mintMeetingTicket(config, member, maxBitrateBps) {
  let identityToken;
  if (config.development) {
    try { identityToken = sessionStorage.getItem("lunacast_identity_token"); } catch {}
  }
  const payload = meetingRequest(config, member, maxBitrateBps, identityToken);
  const resp = await fetch(config.adminUrl + "/api/token", {
    method: "POST", mode: "same-origin", credentials: "omit", redirect: "error", cache: "no-store",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(payload), signal: fetchTimeoutSignal(8000),
  });
  const body = await resp.json().catch(() => ({}));
  if (!resp.ok || !body.token) {
    throw new Error(body.error || `Token endpoint returned HTTP ${resp.status}`);
  }
  if (config.development && body.identityToken) {
    try { sessionStorage.setItem("lunacast_identity_token", body.identityToken); } catch {}
  }
  return body;
}

// =============================================================================
// Web Audio Playback + RFC 6464 Audio Level Helper
// =============================================================================

function ensureAudioContext(tryResume = false) {
  if (audioCtx) {
    if (tryResume && audioCtx.state === "suspended") {
      audioCtx.resume().catch(() => {});
    }
    return audioCtx;
  }
  const Ctor = window.AudioContext || window.webkitAudioContext;
  if (!Ctor) return null;
  audioCtx = new Ctor({ sampleRate: AUDIO_SAMPLE_RATE });
  masterCompressor = typeof audioCtx.createDynamicsCompressor === "function"
    ? audioCtx.createDynamicsCompressor()
    : null;
  masterGain = audioCtx.createGain();
  masterGain.gain.value = speakerEnabled ? 1.0 : 0.0;
  if (masterCompressor) {
    masterCompressor.threshold.value = -6;
    masterCompressor.knee.value = 12;
    masterCompressor.ratio.value = 8;
    masterCompressor.attack.value = 0.003;
    masterCompressor.release.value = 0.1;
    masterCompressor.connect(masterGain);
  }
  masterGain.connect(audioCtx.destination);
  if (audioCtx.audioWorklet && typeof audioCtx.audioWorklet.addModule === "function" && !audioWorkletLoading) {
    audioWorkletLoading = audioCtx.audioWorklet
      .addModule("./audio_ring_worklet.js")
      .then(() => { audioWorkletReady = true; })
      .catch(() => { audioWorkletReady = false; });
  }
  if (tryResume && audioCtx.state === "suspended") {
    audioCtx.resume().catch(() => {});
  }
  return audioCtx;
}

function requestKeyframeForTrackKey(trackKey, requestedGroup = 0n) {
  if (!session || !trackKey) return false;
  for (const sub of activeSubs.values()) {
    if (sub.trackKey === trackKey && sub.streamId !== null && sub.streamId !== undefined) {
      if (!takeKeyframeSlot(lastIdrReqMs, trackKey)) return false;
      if (session.cameraRepair) {
        if (requestedGroup) session.cameraRepair.stats.targeted++;
        else session.cameraRepair.stats.fallback++;
      }
      session.updatePause(sub.streamId, false, true, requestedGroup).catch(() => {});
      return true;
    }
  }
  return false;
}

function computeRfc6464Dbov(samples) {
  if (!samples || samples.length === 0) return 0x7f;
  let sumSq = 0;
  for (let i = 0; i < samples.length; i++) {
    const s = samples[i];
    sumSq += s * s;
  }
  const rms = Math.sqrt(sumSq / samples.length);
  if (rms <= 1e-6) return 0x7f;
  const dbov = Math.min(127, Math.max(0, Math.round(-20 * Math.log10(rms))));
  const vad = dbov <= SPEAKING_DBOV_THRESHOLD ? 0x80 : 0x00;
  return (vad | (dbov & 0x7f)) & 0xff;
}

function isSpeakingByte(dbovByte) {
  if (dbovByte === null || dbovByte === undefined) return false;
  const vad = (dbovByte & 0x80) !== 0;
  const level = dbovByte & 0x7f;
  return vad && level <= SPEAKING_DBOV_THRESHOLD;
}

function flashSpeakingTile(tileEl, timerHolder) {
  if (!tileEl) return;
  tileEl.classList.add("speaking");
  if (timerHolder.speakTimer) clearTimeout(timerHolder.speakTimer);
  timerHolder.speakTimer = setTimeout(() => {
    tileEl.classList.remove("speaking");
    timerHolder.speakTimer = null;
  }, 450);
}

// =============================================================================
// Remote Decoders (Per-Track Isolated VideoDecoder + AudioDecoder with Continuity Gate)
// =============================================================================

function createVideoDecoderSlot(canvas, ctx, metaEl, label, initialCodec = H264_CODEC, isScreen = false) {
  const slot = {
    decoder: null,
    codec: initialCodec || H264_CODEC,
    needsRebuild: true,
    unsupported: false,
    failStreak: 0,
    closed: false,
  };

  const checkSupport = async (codecToCheck) => {
    if (typeof VideoDecoder === "undefined" || typeof VideoDecoder.isConfigSupported !== "function") {
      return;
    }
    const isHevc = codecToCheck.startsWith("hev") || codecToCheck.startsWith("hvc");
    if (!isHevc) return;
    try {
      const res = await VideoDecoder.isConfigSupported({
        codec: codecToCheck,
        hardwareAcceleration: "prefer-hardware",
      });
      if (!slot.closed && slot.codec === codecToCheck && (!res || !res.supported)) {
        slot.unsupported = true;
        if (metaEl) metaEl.textContent = "Unsupported: H.265";
        log(`VideoDecoder (${label}): H.265 hardware decode unsupported on this device`);
      }
    } catch {
      // Defer to runtime configure().
    }
  };

  const configure = () => {
    if (slot.closed || slot.unsupported) return false;
    if (slot.decoder && slot.decoder.state !== "closed") {
      try { slot.decoder.close(); } catch {}
    }
    if (typeof VideoDecoder === "undefined") return false;
    const referenceOnly = new Set();
    const dec = new VideoDecoder({
      output: (frame) => {
        try {
          if (slot.closed || slot.decoder !== dec || referenceOnly.delete(frame.timestamp)) return;
          slot.failStreak = 0;
          if (isScreen) stats.decodedScreenFrames += 1;
          else stats.decodedVideoFrames += 1;
          const dispW = frame.displayWidth || frame.codedWidth;
          const dispH = frame.displayHeight || frame.codedHeight;
          const tag = slot.codec.startsWith("hev") || slot.codec.startsWith("hvc") ? "H.265" : "H.264";
          if (metaEl) metaEl.textContent = `${dispW}×${dispH} · ${tag}`;
          if (canvas.width !== dispW || canvas.height !== dispH) {
            canvas.width = dispW;
            canvas.height = dispH;
          }
          canvas.classList.toggle("portrait", dispH > dispW);
          ctx.drawImage(frame, 0, 0, canvas.width, canvas.height);
        } finally {
          frame.close();
        }
      },
      error: (e) => {
        try { if (dec.state !== "closed") dec.close(); } catch {}
        if (slot.decoder === dec) {
          slot.failStreak += 1;
          slot.needsRebuild = true;
          order.interrupt();
          if (slot.failStreak >= 3) {
            slot.unsupported = true;
            if (metaEl) metaEl.textContent = `Unsupported: ${slot.codec}`;
            log(`VideoDecoder (${label}, ${slot.codec}) halted after repeated decode failures: ${e.message}`);
          } else {
            log(`VideoDecoder (${label}, ${slot.codec}) error: ${e.message}; awaiting next keyframe`);
            if (order.current) order.requestKeyframe(order.current);
          }
        }
      },
    });
    const isHevc = slot.codec.startsWith("hev") || slot.codec.startsWith("hvc");
    try {
      dec.configure({
        codec: slot.codec,
        optimizeForLatency: true,
        hardwareAcceleration: isHevc ? "prefer-hardware" : "no-preference",
      });
    } catch (e) {
      log(`VideoDecoder (${label}) cannot configure ${slot.codec}: ${e.message}`);
      if (metaEl) metaEl.textContent = `Unsupported: ${slot.codec}`;
      try { if (dec.state !== "closed") dec.close(); } catch {}
      slot.decoder = null;
      slot.unsupported = true;
      return false;
    }
    slot.decoder = dec;
    slot.referenceOnly = referenceOnly;
    slot.needsRebuild = false;
    return true;
  };

  slot.setCodec = (nextCodec) => {
    const norm = nextCodec || H264_CODEC;
    if (norm !== slot.codec) {
      slot.codec = norm;
      slot.unsupported = false;
      slot.failStreak = 0;
      slot.needsRebuild = true;
      slot.resetContinuity();
      checkSupport(norm);
    }
  };

  const order = new VideoFrameOrder((ev, referenceOnly) => {
    if (slot.decoder?.decodeQueueSize >= MAX_VIDEO_DECODE_QUEUE ||
        slot.referenceOnly?.size >= MAX_VIDEO_DECODE_QUEUE) {
      // Retire all pending callbacks before restarting at a fresh IDR.
      try { slot.decoder.close(); } catch {}
      slot.needsRebuild = true;
      if (!ev.isKeyframe) {
        order.interrupt();
        order.requestKeyframe(ev);
        return;
      }
    }
    if (ev.isKeyframe && (slot.needsRebuild || !slot.decoder || slot.decoder.state !== "configured")) {
      if (!configure()) {
        order.interrupt();
        return;
      }
    }
    if (slot.decoder && slot.decoder.state === "configured") {
      const timestamp = Number(ev.timestampUs);
      if (referenceOnly) slot.referenceOnly.add(timestamp);
      try {
        slot.decoder.decode(
          new EncodedVideoChunk({
            type: ev.isKeyframe ? "key" : "delta",
            timestamp,
            data: ev.payload,
          }),
        );
      } catch (e) {
        log(`VideoDecoder (${label}) threw: ${e.message}; resetting`);
        try { if (slot.decoder.state !== "closed") slot.decoder.close(); } catch {}
        slot.needsRebuild = true;
        order.interrupt();
        order.requestKeyframe(ev);
      }
    }
  }, (ev, requestedGroup) => {
    const ns = ev.track.namespace?.join("/");
    if (ns && ev.track.name) return requestKeyframeForTrackKey(`${ns}/${ev.track.name}`, requestedGroup);
    return false;
  }, isScreen ? null : () => ({repair: session?.cameraRepair, temporal: session?.cameraTemporal}));

  checkSupport(slot.codec);
  configure();
  slot.resetContinuity = () => order.reset();
  slot.onDroppedFrame = (ev) => order.dropped(ev);
  slot.decode = (ev) => {
    if (slot.closed || slot.unsupported || typeof VideoDecoder === "undefined" || !ev.payload.length) return;
    order.push(ev);
  };

  slot.close = () => {
    slot.closed = true;
    order.reset();
    if (slot.decoder && slot.decoder.state !== "closed") {
      try { slot.decoder.close(); } catch {}
    }
    slot.decoder = null;
  };
  return slot;
}

function normalizeAudioCodec(codecStr) {
  const s = String(codecStr || "").trim().toLowerCase();
  if (s.startsWith("mp4a.40.") || s === "aac" || s === "aac-lc") {
    return s.startsWith("mp4a.40.") ? s : "mp4a.40.2";
  }
  return "opus";
}

function createAudioDecoderSlot(label, initialChannels = AUDIO_CHANNELS, initialCodec = "opus", initialSampleRate = AUDIO_SAMPLE_RATE) {
  const slot = {
    decoder: null,
    workletNode: null,
    codec: normalizeAudioCodec(initialCodec),
    sampleRate: initialSampleRate > 0 ? initialSampleRate : AUDIO_SAMPLE_RATE,
    channels: initialChannels === 2 ? 2 : 1,
    description: null,
    nextPlayTime: 0,
    needsRebuild: true,
    closed: false,
    useLocalVad: false,
    onAudioLevel: null,
  };
  const ensureWorkletNode = (ctx) => {
    if (slot.workletNode) return slot.workletNode;
    if (!audioWorkletReady || typeof AudioWorkletNode === "undefined") return null;
    try {
      const node = new AudioWorkletNode(ctx, "luna-audio-ring", {
        numberOfInputs: 0,
        numberOfOutputs: 1,
        outputChannelCount: [1],
      });
      node.connect(masterCompressor || masterGain);
      slot.workletNode = node;
      return node;
    } catch {
      return null;
    }
  };
  const configure = () => {
    if (slot.closed) return false;
    if (slot.decoder && slot.decoder.state !== "closed") {
      try { slot.decoder.close(); } catch {}
    }
    if (typeof AudioDecoder === "undefined") return false;
    const dec = new AudioDecoder({
      output: (audioData) => {
        try {
          stats.decodedAudioFrames += 1;
          const frames = audioData.numberOfFrames;
          if (slot.useLocalVad && slot.onAudioLevel && frames > 0) {
            const sampleCount = Math.min(256, frames);
            const sampleProbe = new Float32Array(sampleCount);
            audioData.copyTo(sampleProbe, {
              planeIndex: 0,
              frameOffset: 0,
              frameCount: sampleCount,
              format: "f32-planar",
            });
            slot.onAudioLevel(computeRfc6464Dbov(sampleProbe));
          }
          const ctx = ensureAudioContext(false);
          if (!ctx || !masterGain || ctx.state !== "running") return;
          const sr = audioData.sampleRate || AUDIO_SAMPLE_RATE;
          const wNode = ensureWorkletNode(ctx);
          if (wNode) {
            const pcm = new Float32Array(frames);
            audioData.copyTo(pcm, { planeIndex: 0, format: "f32-planar" });
            wNode.port.postMessage(pcm, [pcm.buffer]);
            return;
          }
          // Fallback when AudioWorklet is still loading or unavailable.
          const now = ctx.currentTime;
          if (slot.nextPlayTime > now + 0.25) return;
          const chCount = Math.min(2, Math.max(1, audioData.numberOfChannels || 1));
          const buf = ctx.createBuffer(chCount, frames, sr);
          const tmp = new Float32Array(frames);
          for (let ch = 0; ch < chCount; ch++) {
            audioData.copyTo(tmp, { planeIndex: ch, format: "f32-planar" });
            buf.getChannelData(ch).set(tmp);
          }
          if (slot.nextPlayTime < now + 0.015) {
            slot.nextPlayTime = now + 0.04;
          }
          const src = ctx.createBufferSource();
          src.buffer = buf;
          src.connect(masterCompressor || masterGain);
          src.start(slot.nextPlayTime);
          slot.nextPlayTime += frames / sr;
        } catch {
          // Ignore transient layout mismatches during teardown.
        } finally {
          audioData.close();
        }
      },
      error: (e) => {
        log(`AudioDecoder (${label}) error: ${e.message}; will rebuild`);
        try { if (dec.state !== "closed") dec.close(); } catch {}
        if (slot.decoder === dec) slot.needsRebuild = true;
      },
    });
    try {
      const cfg = {
        codec: slot.codec,
        sampleRate: slot.sampleRate,
        numberOfChannels: slot.channels,
      };
      if (slot.description && slot.description.byteLength > 0) {
        cfg.description = slot.description;
      }
      dec.configure(cfg);
    } catch {
      try { if (dec.state !== "closed") dec.close(); } catch {}
      slot.decoder = null;
      return false;
    }
    slot.decoder = dec;
    slot.needsRebuild = false;
    return true;
  };
  configure();

  slot.resetContinuity = () => {
    order.reset();
    slot.nextPlayTime = 0;
  };

  slot.flushBuffer = () => {
    order.clearPending();
    if (slot.workletNode) {
      try { slot.workletNode.port.postMessage({ type: "clear" }); } catch {}
    }
    slot.nextPlayTime = 0;
  };

  slot.setChannels = (ch) => {
    const norm = ch === 2 ? 2 : 1;
    if (norm !== slot.channels) {
      slot.channels = norm;
      slot.needsRebuild = true;
      slot.resetContinuity();
    }
  };

  slot.setAudioFormat = (codec, sampleRate, channels, description = null) => {
    const normCodec = normalizeAudioCodec(codec);
    const normSr = Number(sampleRate) > 0 ? Number(sampleRate) : AUDIO_SAMPLE_RATE;
    const normCh = channels === 2 ? 2 : 1;
    let changed = normCodec !== slot.codec || normSr !== slot.sampleRate || normCh !== slot.channels;
    if (description && description.byteLength > 0) {
      if (!slot.description || slot.description.byteLength !== description.byteLength) {
        changed = true;
      } else {
        for (let i = 0; i < description.byteLength; i++) {
          if (slot.description[i] !== description[i]) {
            changed = true;
            break;
          }
        }
      }
      if (changed) slot.description = new Uint8Array(description);
    }
    if (changed) {
      slot.codec = normCodec;
      slot.sampleRate = normSr;
      slot.channels = normCh;
      slot.needsRebuild = true;
      slot.resetContinuity();
    }
  };

  const order = new AudioFrameOrder((ev, restarted) => {
    if (restarted) slot.nextPlayTime = 0;
    if (slot.needsRebuild || !slot.decoder || slot.decoder.state !== "configured") {
      if (!configure()) return;
    }
    if (slot.decoder && slot.decoder.state === "configured") {
      if (slot.decoder.decodeQueueSize > 8) return;
      try {
        slot.decoder.decode(
          new EncodedAudioChunk({
            type: "key",
            timestamp: Number(ev.timestampUs),
            data: ev.payload,
          }),
        );
      } catch {
        slot.needsRebuild = true;
      }
    }
  });
  slot.decode = (ev) => {
    if (slot.closed || typeof AudioDecoder === "undefined" || ev.payload.length === 0) return;
    order.push(ev);
  };

  slot.close = () => {
    order.reset();
    if (slot.workletNode) {
      try { slot.workletNode.disconnect(); } catch {}
      slot.workletNode = null;
    }
    slot.closed = true;
    if (slot.decoder && slot.decoder.state !== "closed") {
      try { slot.decoder.close(); } catch {}
    }
    slot.decoder = null;
  };
  return slot;
}

// =============================================================================
// Remote Participant & Screen Share DOM Lifecycle
// =============================================================================

// Defaults apply on creation only. Audio arrivals must not reconfigure
// an active HEVC decoder, and video must not switch stereo back to mono.
function getOrCreateRemoteParticipant(uid, videoCodec, audioChannels) {
  let p = remoteParticipants.get(uid);
  if (p) {
    if (videoCodec) p.videoSlot.setCodec(videoCodec);
    if (audioChannels) p.audioSlot.setChannels(audioChannels);
    return p;
  }

  const tileEl = document.createElement("article");
  tileEl.className = "tile";
  tileEl.dataset.uid = uid;

  const canvas = document.createElement("canvas");
  canvas.width = 640;
  canvas.height = 360;
  canvas.setAttribute("role", "img");
  canvas.setAttribute("aria-label", `Video stream for ${uid}`);
  const ctx = canvas.getContext("2d");

  const overlay = document.createElement("div");
  overlay.className = "tile-overlay";

  const tag = document.createElement("span");
  tag.className = "tile-tag";
  const dotEl = document.createElement("span");
  dotEl.className = "dot live";
  const labelEl = document.createElement("span");
  labelEl.textContent = uid;
  tag.appendChild(dotEl);
  tag.appendChild(labelEl);

  const metaEl = document.createElement("span");
  metaEl.className = "tile-sub";
  metaEl.textContent = "Connecting…";

  overlay.appendChild(tag);
  overlay.appendChild(metaEl);
  tileEl.appendChild(canvas);
  tileEl.appendChild(overlay);
  $("stageGrid").appendChild(tileEl);

  p = {
    uid,
    tileEl,
    canvas,
    ctx,
    labelEl,
    metaEl,
    dotEl,
    videoSlot: createVideoDecoderSlot(canvas, ctx, metaEl, `${uid}/video`, videoCodec || H264_CODEC, false),
    audioSlot: createAudioDecoderSlot(`${uid}/audio`, audioChannels || AUDIO_CHANNELS),
    videoRxChain: Promise.resolve(),
    audioRxChain: Promise.resolve(),
    speakTimer: null,
  };
  p.audioSlot.onAudioLevel = (dbovByte) => {
    if (isSpeakingByte(dbovByte)) {
      flashSpeakingTile(p.tileEl, p);
    }
  };
  remoteParticipants.set(uid, p);
  updateParticipantCount();
  return p;
}

function removeRemoteParticipant(uid) {
  const p = remoteParticipants.get(uid);
  if (!p) return;
  if (p.speakTimer) clearTimeout(p.speakTimer);
  p.videoSlot.close();
  p.audioSlot.close();
  p.tileEl.remove();
  remoteParticipants.delete(uid);
  updateParticipantCount();
  log(`Participant left: ${uid}`);
}

function getOrCreateRemoteScreen(uid, videoCodec = H264_CODEC) {
  let s = remoteScreens.get(uid);
  if (s) {
    if (videoCodec) s.videoSlot.setCodec(videoCodec);
    return s;
  }

  const tileEl = document.createElement("article");
  tileEl.className = "tile screen-tile";
  tileEl.dataset.screenUid = uid;

  const canvas = document.createElement("canvas");
  canvas.width = 1280;
  canvas.height = 720;
  canvas.setAttribute("role", "img");
  canvas.setAttribute("aria-label", `Shared screen from ${uid}`);
  const ctx = canvas.getContext("2d");

  const overlay = document.createElement("div");
  overlay.className = "tile-overlay";
  const tag = document.createElement("span");
  tag.className = "tile-tag";
  tag.textContent = `Screen Share · ${uid}`;
  const metaEl = document.createElement("span");
  metaEl.className = "tile-sub";
  metaEl.textContent = "1080p";

  overlay.appendChild(tag);
  overlay.appendChild(metaEl);
  tileEl.appendChild(canvas);
  tileEl.appendChild(overlay);

  const grid = $("stageGrid");
  grid.insertBefore(tileEl, grid.firstChild);

  s = {
    uid,
    tileEl,
    canvas,
    ctx,
    metaEl,
    videoSlot: createVideoDecoderSlot(canvas, ctx, metaEl, `${uid}/screen`, videoCodec || H264_CODEC, true),
    screenRxChain: Promise.resolve(),
  };
  remoteScreens.set(uid, s);
  return s;
}

function removeRemoteScreen(uid) {
  const s = remoteScreens.get(uid);
  if (!s) return;
  s.videoSlot.close();
  s.tileEl.remove();
  remoteScreens.delete(uid);
  log(`Screen share stopped: ${uid}`);
}

// =============================================================================
// MSF Catalog Diffing (Serialized & Epoch-Safe)
// =============================================================================

function classifyTrack(tr) {
  const pkg = String(tr.packaging || "").toLowerCase();
  const role = String(tr.role || "").toLowerCase();
  if (pkg === "eventtimeline" || role === "eventtimeline") {
    return "eventtimeline";
  }
  if (pkg === "mediatimeline" || role === "mediatimeline") {
    return "mediatimeline";
  }
  const name = (tr.name || "").toLowerCase();
  if (name.includes("audio") || name.includes("mic")) {
    return "audio";
  }
  if (name.includes("screen") || name.includes("share")) {
    return "screen";
  }
  return "video";
}

function parseUidFromNs(nsStr) {
  const parts = (nsStr || "").split("/").filter(Boolean);
  if (parts.length >= 3 && parts[0] === "room") return parts[2];
  return parts[parts.length - 1] || "remote";
}

function enqueueCatalogReconcile(activeSess, tracks) {
  latestCatalogTracks = tracks;
  pendingCatalogUpdate = { activeSess, tracks };
  if (catalogReconcileRunning) return;
  catalogReconcileRunning = true;
  (async () => {
    try {
      while (pendingCatalogUpdate) {
        const next = pendingCatalogUpdate;
        pendingCatalogUpdate = null;
        if (next.activeSess !== session) break;
        await reconcileCatalogTracks(next.activeSess, next.tracks);
      }
    } catch (e) {
      log(`Catalog error: ${e.message}`);
    } finally {
      catalogReconcileRunning = false;
    }
  })();
}

function scheduleTrackRetry(activeSess, trackKey) {
  const attempts = subRetryCounts.get(trackKey) || 0;
  if (attempts >= 3 || activeSess !== session || !latestCatalogTracks.length) return;
  subRetryCounts.set(trackKey, attempts + 1);
  if (subRetryTimer) return;
  const epoch = sessionEpoch;
  subRetryTimer = setTimeout(() => {
    subRetryTimer = null;
    if (activeSess === session && epoch === sessionEpoch && latestCatalogTracks.length) {
      enqueueCatalogReconcile(activeSess, latestCatalogTracks);
    }
  }, 600);
}

async function reconcileCatalogTracks(activeSess, tracks) {
  if (activeSess !== session) return;
  const desired = new Map();
  const bestVideoByAlt = new Map();
  const liveNamesByAlt = new Map();
  const nextTrackMap = new Map();
  const wantEncrypted = activeE2eeCtx !== null;
  const expectedSuite = activeE2eeCtx ? activeE2eeCtx.cipherSuiteName : "";
  let hasActiveRecorder = false;

  for (const tr of tracks) {
    if (!tr || !tr.namespace || !tr.name || tr.namespace === selfNs) continue;
    if (tr.name.startsWith("events-lc-idr-") &&
        tr.name !== activeSess.keyFec?.name && tr.name !== activeSess.keyDelivery?.name) continue;
    if (tr.name === SLIDING_TIMELINE && !activeSess.slidingFec) continue;
    // Experimental parity is useful only to the peer advertising exactly
    // the same budget. Never subscribe to a mismatched repair track.
    if (currentRoom === "netem" && tr.name.startsWith("events-lc-fec-") &&
        (!activeSess.cameraFec?.stats.ready || activeSess.cameraFec.name !== tr.name ||
         activeSess.cameraFec.ns !== tr.namespace)) continue;
    if (tr.eventType === "com.lunacast.recording.active.v1" || tr.namespace.startsWith("lunacast/")) {
      if (tr.eventType === "com.lunacast.recording.active.v1") hasActiveRecorder = true;
      continue;
    }
    const uid = parseUidFromNs(tr.namespace);
    const kind = classifyTrack(tr);
    if (kind === "mediatimeline") continue;
    const vCodec = kind === "audio" || kind === "eventtimeline" ? null : normalizeDecoderCodec(tr.codec, tr.name);
    const aCodec = kind === "audio" ? normalizeAudioCodec(tr.codec) : null;
    const aSampleRate = kind === "audio" && Number(tr.samplerate) > 0 ? Number(tr.samplerate) : AUDIO_SAMPLE_RATE;
    const aChannels = kind === "audio" && String(tr.channelConfig) === "2" ? 2 : 1;
    const sframeEncrypted = isSFrameTrack(tr);
    const trSuite = typeof tr.cipherSuite === "string" ? tr.cipherSuite.trim().toUpperCase() : "";
    const tkFull = `${tr.namespace}/${tr.name}`;
    nextTrackMap.set(tkFull, {
      uid,
      kind,
      codec: vCodec,
      channels: aChannels,
      encrypted: sframeEncrypted,
      cipherSuite: trSuite,
    });
    // Presence in the authenticated publisher's catalog is the entire signal.
    // There are no objects to subscribe to, decrypt, relay or play.
    if (tr.name === CAMERA_OFF || tr.name === CAMERA_OFF_E2EE) continue;

    // Enforce room E2EE policy at signaling time on media tracks: never subscribe to cleartext
    // downgrade media tracks when SFrame E2EE is enabled (or encrypted tracks when local E2EE is off).
    if (kind !== "eventtimeline") {
      if (sframeEncrypted !== wantEncrypted) {
        stats.e2eeAuthFailures += 1;
        continue;
      }
      if (wantEncrypted && trSuite && trSuite !== expectedSuite) {
        stats.e2eeAuthFailures += 1;
        continue;
      }
    }

    if (kind === "video" && tr.altGroup !== undefined && tr.altGroup !== null) {
      const agKey = `${tr.namespace}#alt${tr.altGroup}`;
      let nameSet = liveNamesByAlt.get(agKey);
      if (!nameSet) {
        nameSet = new Set();
        liveNamesByAlt.set(agKey, nameSet);
      }
      nameSet.add(tr.name);
      const prev = bestVideoByAlt.get(agKey);
      if (!prev || (Number(tr.bitrate) || 0) >= (Number(prev.bitrate) || 0)) {
        bestVideoByAlt.set(agKey, tr);
      }
    } else {
      const subKey = tkFull;
      desired.set(subKey, {
        nsParts: tr.namespace.split("/").filter(Boolean),
        name: tr.name,
        bitrate: Number(tr.bitrate) || 0,
        uid,
        kind,
        codec: vCodec,
        audioCodec: aCodec,
        sampleRate: aSampleRate,
        channels: aChannels,
        trackKey: subKey,
      });
    }
  }
  const recBadge = document.getElementById("badgeRecording");
  if (recBadge) {
    recBadge.hidden = !hasActiveRecorder;
    recBadge.title = hasActiveRecorder ? "This meeting is being recorded" : "";
  }
  trackKeyToSubKind.clear();
  for (const [k, v] of nextTrackMap.entries()) {
    trackKeyToSubKind.set(k, v);
  }

  for (const [agKey, tr] of bestVideoByAlt.entries()) {
    const uid = parseUidFromNs(tr.namespace);
    desired.set(agKey, {
      nsParts: tr.namespace.split("/").filter(Boolean),
      name: tr.name,
      bitrate: Number(tr.bitrate) || 0,
      uid,
      kind: "video",
      codec: normalizeDecoderCodec(tr.codec, tr.name),
      channels: 1,
      trackKey: `${tr.namespace}/${tr.name}`,
    });
  }

  // 1. Unsubscribe tracks removed from catalog, missing from live altGroup, or changed on WS QMUX.
  for (const [subKey, sub] of Array.from(activeSubs.entries())) {
    const nextD = desired.get(subKey);
    const altSet = liveNamesByAlt.get(subKey);
    const subTrackGoneFromAlt = Boolean(altSet && !altSet.has(sub.name));
    const wsChanged =
      Boolean(nextD) &&
      activeSess.transportKind === "ws" &&
      sub.kind === "video" &&
      nextD.name !== sub.name;
    if (!nextD || subTrackGoneFromAlt || wsChanged) {
      activeSubs.delete(subKey);
      if (sub.streamId !== null && activeSess === session) {
        activeSess.unsubscribeTrack(sub.streamId).catch(() => {});
      }
      if (!nextD && sub.kind === "screen") {
        // Only remove remote screen tile if no other screen sub remains for this uid.
        let hasOtherScreen = false;
        for (const rem of desired.values()) {
          if (rem.kind === "screen" && rem.uid === sub.uid) hasOtherScreen = true;
        }
        if (!hasOtherScreen) removeRemoteScreen(sub.uid);
      }
    } else if (nextD && nextD.codec && nextD.codec !== sub.codec) {
      sub.codec = nextD.codec;
      if (sub.kind === "screen") getOrCreateRemoteScreen(sub.uid, nextD.codec);
      else if (sub.kind === "video") getOrCreateRemoteParticipant(sub.uid, nextD.codec);
    }
  }

  const activeUids = new Set();
  for (const d of desired.values()) {
    if (d.kind === "video" || d.kind === "audio") activeUids.add(d.uid);
  }
  for (const uid of Array.from(remoteParticipants.keys())) {
    if (!activeUids.has(uid)) removeRemoteParticipant(uid);
  }

  // 2. Subscribe to newly discovered tracks (fenced on `activeSess === session` across every await).
  for (const [subKey, d] of desired.entries()) {
    if (activeSess !== session) return;
    if (activeSubs.has(subKey)) continue;
    if (d.kind === "screen") {
      const s = getOrCreateRemoteScreen(d.uid, d.codec || H264_CODEC);
      s.videoSlot.resetContinuity();
    } else if (d.kind === "video" || d.kind === "audio") {
      const p = getOrCreateRemoteParticipant(
        d.uid,
        d.kind === "video" ? d.codec || H264_CODEC : undefined,
        d.kind === "audio" ? d.channels : undefined,
      );
      if (d.kind === "video") p.videoSlot.resetContinuity();
      else if (d.kind === "audio") {
        if (typeof p.audioSlot.setAudioFormat === "function" && d.audioCodec) {
          p.audioSlot.setAudioFormat(d.audioCodec, d.sampleRate, d.channels);
        }
        p.audioSlot.resetContinuity();
      }
    }
    const entry = {
      streamId: null,
      uid: d.uid,
      kind: d.kind,
      name: d.name,
      bitrate: d.bitrate,
      codec: d.codec,
      trackKey: d.trackKey,
    };
    activeSubs.set(subKey, entry);
    log(`Subscribing ${d.kind}: ${d.uid}/${d.name}`);
    try {
      const sid = d.kind === "eventtimeline"
        ? await activeSess.subscribeEventTimeline(d.nsParts, d.name, { rendezvousMs: 5000 })
        : await activeSess.subscribeTrack(d.nsParts, d.name, {
            rendezvousMs: 5000,
            deliveryTimeoutMs: d.kind === "audio" ? 200 : 500,
          });
      if (activeSess !== session) return;
      if (activeSubs.get(subKey) === entry) {
        if (sid == null || !activeSess.streamIdToTrack.has(sid)) {
          throw new Error("Request closed before subscription completed");
        }
        entry.streamId = sid;
        if (activeSess.streamIdToAlias.has(sid)) subRetryCounts.delete(d.trackKey);
      } else if (sid !== null && sid !== undefined) {
        activeSess.unsubscribeTrack(sid).catch(() => {});
      }
    } catch (e) {
      if (activeSubs.get(subKey) === entry) {
        activeSubs.delete(subKey);
        scheduleTrackRetry(activeSess, d.trackKey);
      }
      if (activeSess !== session) return;
      log(`Subscribe ${d.uid}/${d.name} failed: ${e.message}`);
    }
  }
}

// =============================================================================
// Local Capture, Synthetic Fallbacks & WebCodecs Encoding (Backpressured & Leak-Free)
// =============================================================================

function createSyntheticVideoStream(uid, labelPrefix = "LunaCast", w = 640, h = 360, fps = 24) {
  const c = document.createElement("canvas");
  c.width = w;
  c.height = h;
  const ctx = c.getContext("2d");
  let tick = 0;
  const draw = () => {
    tick += 1;
    const hue = (tick * 5 + uid.length * 47) % 360;
    ctx.fillStyle = labelPrefix === "Screen" ? "#111b2e" : "#0b1322";
    ctx.fillRect(0, 0, w, h);
    ctx.fillStyle = `hsl(${hue}, 72%, 52%)`;
    const barW = Math.floor(w * 0.2);
    const barX = (tick * 7) % (w - barW);
    ctx.fillRect(barX, Math.floor(h * 0.2), barW, Math.floor(h * 0.5));
    ctx.fillStyle = "#f1f5f9";
    ctx.font = `bold ${Math.round(h * 0.08)}px ui-monospace, monospace`;
    ctx.fillText(`${labelPrefix} · ${uid}`, 24, Math.round(h * 0.14));
    ctx.font = `${Math.round(h * 0.055)}px ui-monospace, monospace`;
    ctx.fillText(`frame #${tick} · ${new Date().toISOString().slice(11, 23)}`, 24, h - 24);
  };
  draw();
  const timer = setInterval(draw, Math.round(1000 / fps));
  return { stream: c.captureStream(fps), timer };
}

function sessionNowUs() {
  return Math.max(0, Math.round((performance.now() - sessionClockOriginMs) * 1000));
}

/**
 * Align hardware/synthetic media capture timestamps (`VideoFrame.timestamp`, `AudioData.timestamp`)
 * onto a single monotonic per-session microsecond timeline so a participant's camera, microphone,
 * and dynamically started screen share never diverge across independent driver clock domains.
 */
function createCaptureTimestampNormalizer() {
  let offsetUs = null;
  let lastOutUs = 0;
  return (rawTimestampUs) => {
    const nowRelUs = sessionNowUs();
    const raw = Number.isFinite(rawTimestampUs) ? Math.round(rawTimestampUs) : nowRelUs;
    if (offsetUs === null) {
      offsetUs = nowRelUs - raw;
    }
    let aligned = raw + offsetUs;
    if (Math.abs(aligned - nowRelUs) > 1_000_000) {
      offsetUs = nowRelUs - raw;
      aligned = nowRelUs;
    }
    if (aligned < lastOutUs) aligned = lastOutUs;
    lastOutUs = aligned;
    return aligned;
  };
}

function openVideoEncoder(
  activeSess,
  alias,
  width,
  height,
  bitrate,
  framerate,
  label,
  isScreen = false,
  codec = H264_CODEC,
  tsNormalizer = null,
  onBackpressureDrop = null,
  frameEncryptor = null,
  streamState = null,
) {
  const st = streamState || { groupId: 1n, objectId: 0n, txChain: Promise.resolve(), closed: false };
  const normTs = tsNormalizer || createCaptureTimestampNormalizer();
  const enc = new VideoEncoder({
    output: (chunk, metadata) => {
      if (session !== activeSess || st.closed) return;
      const isKf = chunk.type === "key";
      if (isKf) {
        st.groupId += 1n;
        st.objectId = 0n;
      } else {
        st.objectId += 1n;
      }
      const curGid = st.groupId;
      const curOid = st.objectId;
      const data = new Uint8Array(chunk.byteLength);
      chunk.copyTo(data);
      const picture = !isScreen && activeSess.cameraTemporal
        ? activeSess.cameraTemporal.wrap(data, curOid, metadata?.svc?.temporalLayerId) : null;
      const referenceFrame = picture != null && picture.temporalId < activeSess.cameraTemporal.layers - 1;
      const alignedTsUs = normTs(chunk.timestamp);
      const sendPayload = (wireBytes) => {
        if (session !== activeSess || st.closed) return Promise.resolve();
        const budget = isKf && !isScreen ? activeSess.keyBudget : null;
        const publishedAt = budget ? performance.now() : 0;
        const parity = budget
          ? budget.parity(wireBytes.length, activeSess.mediaSendOccupancy, st.keyWrites,
              publishedAt, activeSess.keyFec?.available(wireBytes.length))
          : 0;
        const profile = budget?.profile;
        return activeSess
          .publishLocFrame({
            trackAlias: alias,
            groupId: curGid,
            objectId: curOid,
            payload: wireBytes,
            timestampUs: BigInt(alignedTsUs),
            isKeyframe: isKf,
            endOfGroup: false,
            priority: isKf ? 0x20 : 0x80,
            temporalId: picture?.temporalId ?? 0,
            referenceFrame,
            cameraWrites: st.keyWrites ?? st.cameraWrites,
            // Plain H.264 deltas may be references. With temporal layers,
            // losing a disposable enhancement must not cause an IDR.
            openRecovery: !isScreen && onBackpressureDrop && (!picture || isKf || referenceFrame)
              ? cameraOpenRecovery(st, curGid, () => session === activeSess, onBackpressureDrop)
              : null,
          })
          .then((res) => {
            if (isKf && st.encodingGroup === curGid) st.encodingGroup = null;
            if (res && res.sent === false) {
              if (onBackpressureDrop) onBackpressureDrop();
            } else if (isScreen) {
              stats.txScreenFrames += 1;
            } else {
              stats.txVideoFrames += 1;
              if (isKf) {
                st.admittedGroup = curGid;
                st.admittedAt = performance.now();
              }
              if (activeSess.cameraRepair || activeSess.cameraFec) {
                const source = {
                  name: label, groupId: curGid, objectId: curOid, timestampUs: BigInt(alignedTsUs),
                  payload: wireBytes, isKeyframe: isKf,
                };
                activeSess.cameraRepair?.source(label, source);
                if (isKf) activeSess.keyDelivery?.source(source, publishedAt);
                activeSess.keyFec?.source(source, parity, profile);
                activeSess.slidingFec?.source(source);
                activeSess.cameraFec?.source(source);
              }
            }
          })
          .catch(() => {});
      };

      if (!frameEncryptor) {
        sendPayload(data);
      } else {
        st.txChain = st.txChain
          .then(async () => {
            if (session !== activeSess || st.closed) return;
            const encFn = typeof frameEncryptor === "function" ? frameEncryptor : frameEncryptor.fn;
            const encrypted = await encFn(picture?.data ?? data, curGid, curOid, isKf);
            if (session !== activeSess || st.closed) return;
            stats.e2eeEncryptedFrames += 1;
            await sendPayload(encrypted);
          })
          .catch(() => {});
      }
    },
    error: (e) => log(`VideoEncoder (${label}, ${codec}) error: ${e.message}`),
  });
  const isHevc = codec.startsWith("hev") || codec.startsWith("hvc");
  const cfg = {
    codec,
    width,
    height,
    bitrate,
    framerate,
    latencyMode: "realtime",
    hardwareAcceleration: isHevc ? "prefer-hardware" : "no-preference",
  };
  if (isHevc) cfg.hevc = { format: "annexb" };
  else cfg.avc = { format: "annexb" };
  if (!isScreen && activeSess.cameraTemporal) cfg.scalabilityMode = "L1T" + activeSess.cameraTemporal.layers;
  enc.configure(cfg);
  st.encoderConfig = cfg;
  return enc;
}

async function acquireCameraAndMic(uid, idealW = 1280, idealH = 720) {
  let stream = null;
  let synTimer = null;
  const audioConstraints = {
    echoCancellation: true,
    noiseSuppression: true,
    autoGainControl: true,
    channelCount: { ideal: 1 },
    sampleRate: { ideal: AUDIO_SAMPLE_RATE },
  };
  const videoConstraints = {
    width: { ideal: idealW },
    height: { ideal: idealH },
    frameRate: { ideal: 24 },
  };

  if (navigator.mediaDevices && navigator.mediaDevices.getUserMedia) {
    try {
      stream = await navigator.mediaDevices.getUserMedia({
        video: videoConstraints,
        audio: audioConstraints,
      });
    } catch {
      try {
        stream = await navigator.mediaDevices.getUserMedia({
          video: videoConstraints,
          audio: false,
        });
        log("Microphone unavailable; using silent synthetic Opus fallback");
      } catch {
        try {
          // Desktop / Mac mini without webcam: preserve real hardware microphone!
          stream = await navigator.mediaDevices.getUserMedia({
            video: false,
            audio: audioConstraints,
          });
          log("Camera unavailable; keeping real microphone + synthetic video fallback");
        } catch (e) {
          log(`Camera/mic unavailable (${e.message}); using synthetic AV fallback`);
        }
      }
    }
  }
  if (!stream || stream.getVideoTracks().length === 0) {
    const syn = createSyntheticVideoStream(uid, "Camera", idealW, idealH, 24);
    synTimer = syn.timer;
    if (!stream) {
      stream = syn.stream;
    } else {
      stream.addTrack(syn.stream.getVideoTracks()[0]);
    }
  }
  const usingSynthAudio = stream.getAudioTracks().length === 0;
  return { stream, synTimer, usingSynthAudio };
}

function createLinearResamplerTo48k(channels) {
  let fracPos = 0;
  const prevSample = new Float32Array(channels);
  let hasPrev = false;
  return (srcPlanar, srcFrames, srcRate) => {
    if (srcRate === AUDIO_SAMPLE_RATE || srcFrames === 0) {
      return { packed: null, frames: srcFrames };
    }
    const step = srcRate / AUDIO_SAMPLE_RATE;
    if (!hasPrev) {
      for (let ch = 0; ch < channels; ch++) {
        prevSample[ch] = srcPlanar[ch][0] || 0;
      }
      hasPrev = true;
      fracPos = 0;
    }
    const maxOut = Math.ceil((srcFrames + 1) / step) + 2;
    const outCols = Array.from({ length: channels }, () => new Float32Array(maxOut));
    let outIdx = 0;
    // 1-sample delayed cross-frame linear interpolation: `fracPos` stays in `[-1, srcFrames - 1)`
    // so `i0 + 1` is ALWAYS in `[0, srcFrames - 1]` without zero-order boundary clamping clicks!
    while (fracPos < srcFrames - 1) {
      const i0 = Math.floor(fracPos);
      const alpha = fracPos - i0;
      for (let ch = 0; ch < channels; ch++) {
        const col = srcPlanar[ch];
        const s0 = i0 < 0 ? prevSample[ch] : col[i0];
        const s1 = col[i0 + 1];
        outCols[ch][outIdx] = s0 + (s1 - s0) * alpha;
      }
      outIdx += 1;
      fracPos += step;
    }
    for (let ch = 0; ch < channels; ch++) {
      prevSample[ch] = srcPlanar[ch][srcFrames - 1];
    }
    fracPos -= srcFrames;
    const packed = new Float32Array(outIdx * channels);
    for (let ch = 0; ch < channels; ch++) {
      packed.set(outCols[ch].subarray(0, outIdx), ch * outIdx);
    }
    return { packed, frames: outIdx };
  };
}

async function startLocalMediaPublish(myEpoch, activeSess, roomId, uid, videoMode, codecChoice, {
  cameraResolution = "720p", cameraPacing = false,
} = {}) {
  if (!activePolicy?.canPublish || (activePolicy.requireE2ee && !activeE2eeCtx)) {
    throw new Error("Media publishing is not authorized.");
  }
  const profile = VIDEO_PROFILES[videoMode] || VIDEO_PROFILES["720p"];
  const size = videoMode === "single720" ? new CameraResolution(cameraResolution) : null;
  const cameraWrites = size && cameraPacing === true && activeSess.transportKind === "webtransport"
    ? new CameraWrites() : null;
  const acquired = await acquireCameraAndMic(uid, profile.captureW, profile.captureH);
  if (sessionEpoch !== myEpoch || session !== activeSess) {
    if (acquired.synTimer) clearInterval(acquired.synTimer);
    acquired.stream.getTracks().forEach((t) => t.stop());
    return;
  }

  localMediaStream = acquired.stream;
  localMediaStream.getVideoTracks().forEach((t) => { t.enabled = camEnabled; });
  localMediaStream.getAudioTracks().forEach((t) => { t.enabled = micEnabled; });
  synthVideoTimer = acquired.synTimer;
  audioUsingSynthetic = acquired.usingSynthAudio;
  $("localVideo").srcObject = localMediaStream;
  $("localLabel").textContent = `${uid} (You)`;

  const publish = async (name, alias, kind) => {
    const sid = await activeSess.publishConfirmedTrack(["room", roomId, uid], name, alias, {
      onRetry(attempt) {
        if (session !== activeSess || sessionEpoch !== myEpoch) return;
        $("badgeTransport").textContent = "Previous session still active · retrying " + attempt;
        $("badgeTransport").className = "pill warn";
      },
    });
    if (session === activeSess && sessionEpoch === myEpoch) activeSess.cameraFec?.accepted(kind);
    return sid;
  };

  // 1. Publish Camera Video (highest bitrate rendition first so initial catalog carries HD!)
  if (typeof VideoEncoder !== "undefined") {
    const top = profile.renditions[profile.renditions.length - 1];
    const chosenCodec = await resolveEncoderCodec(codecChoice, top.w, top.h, top.bps, 24);
    if (sessionEpoch !== myEpoch || session !== activeSess) return;

    activeVideoCodec = chosenCodec;
    if (activeSess.cameraTemporal && (chosenCodec !== H264_CODEC ||
        !await activeSess.cameraTemporal.supported({codec: chosenCodec, width: top.w,
          height: top.h, bitrate: top.bps, framerate: 24}))) {
      throw new Error("Requested temporal camera configuration unavailable");
    }
    if (sessionEpoch !== myEpoch || session !== activeSess) return;
    const isHevc = activeVideoCodec === H265_CODEC;
    const updateCameraBadge = () => {
      const badge = size ? `${size.height}p` : profile.badge;
      $("localMeta").textContent = `${badge} · ${isHevc ? "H.265" : "H.264"}`;
    };
    updateCameraBadge();

    const camTsNorm = createCaptureTimestampNormalizer();
    const orderedRenditions = profile.renditions.toReversed();
    for (const r of orderedRenditions) {
      const baseTrName = isHevc ? `${r.name}-h265` : r.name;
      const trName = activeE2eeCtx ? `${baseTrName}-sframe` : baseTrName;
      const sid = await publish(trName, r.alias, "video");
      if (sessionEpoch !== myEpoch || session !== activeSess) return;
      localPublishedStreams.push({ streamId: sid, alias: r.alias, name: trName, kind: "video" });
      const item = {
        ...r,
        streamId: sid,
        name: trName,
        encW: size?.width ?? r.w,
        encH: size?.height ?? r.h,
        needsKeyframe: true,
        encodedCount: 0,
        lastKeyframeMs: null,
        lastKeyframeKid: null,
        shortRefresh: false,
        frameEncryptor: createManagedEncryptorRef(uid, "video"),
        streamState: {
          groupId: 1n, objectId: 0n, txChain: Promise.resolve(), closed: false, cameraWrites,
          keyWrites: activeSess.keyBudget ? cameraWrites ?? new CameraWrites() : null,
        },
        enc: null,
      };
      item.enc = openVideoEncoder(
        activeSess,
        r.alias,
        item.encW,
        item.encH,
        r.bps,
        24,
        trName,
        false,
        activeVideoCodec,
        camTsNorm,
        () => {
          item.needsKeyframe = true;
        },
        item.frameEncryptor,
        item.streamState,
      );
      localVideoEncoders.push(item);
    }

    // Bake mobile camera rotation/flip metadata into upright pixels before H.264/H.265 encoding.
    // Desktop cameras (`rotation === 0 && !flip` matching `<video>` orientation) stay zero-copy.
    let orientCanvas = null;
    let orientCtx = null;
    const vidElForOrient = $("localVideo");
    const bakeUprightCameraFrame = (rawFrame) => {
      const rot = (((rawFrame.rotation || 0) % 360) + 360) % 360;
      const flip = Boolean(rawFrame.flip);
      const rawW = rawFrame.displayWidth || rawFrame.codedWidth || 0;
      const rawH = rawFrame.displayHeight || rawFrame.codedHeight || 0;
      const vidReady = Boolean(
        vidElForOrient &&
        vidElForOrient.readyState >= 2 &&
        vidElForOrient.videoWidth > 0 &&
        vidElForOrient.videoHeight > 0,
      );
      const vidOrientationDiffers =
        vidReady &&
        rawW > 0 &&
        rawH > 0 &&
        (vidElForOrient.videoWidth > vidElForOrient.videoHeight) !== (rawW > rawH);
      if (rot === 0 && !flip && !vidOrientationDiffers) {
        return { frame: rawFrame, owned: false };
      }
      const ensureCanvas = (w, h) => {
        if (!orientCanvas) {
          orientCanvas =
            typeof OffscreenCanvas !== "undefined"
              ? new OffscreenCanvas(w, h)
              : document.createElement("canvas");
          orientCtx = orientCanvas.getContext("2d");
        }
        if (orientCanvas.width !== w || orientCanvas.height !== h) {
          orientCanvas.width = w;
          orientCanvas.height = h;
        }
      };
      try {
        if (vidReady) {
          const w = vidElForOrient.videoWidth;
          const h = vidElForOrient.videoHeight;
          ensureCanvas(w, h);
          orientCtx.drawImage(vidElForOrient, 0, 0, w, h);
          return {
            frame: new VideoFrame(orientCanvas, { timestamp: rawFrame.timestamp }),
            owned: true,
          };
        }
        const codedW = rawFrame.codedWidth || rawW;
        const codedH = rawFrame.codedHeight || rawH;
        const swap = rot === 90 || rot === 270;
        const w = swap ? codedH : codedW;
        const h = swap ? codedW : codedH;
        if (w > 0 && h > 0) {
          ensureCanvas(w, h);
          orientCtx.save();
          orientCtx.translate(w / 2, h / 2);
          if (rot !== 0) orientCtx.rotate((rot * Math.PI) / 180);
          if (flip) orientCtx.scale(-1, 1);
          orientCtx.drawImage(rawFrame, -codedW / 2, -codedH / 2, codedW, codedH);
          orientCtx.restore();
          return {
            frame: new VideoFrame(orientCanvas, { timestamp: rawFrame.timestamp }),
            owned: true,
          };
        }
      } catch {
        // Fall back to raw frame if canvas orientation bake fails.
      }
      return { frame: rawFrame, owned: false };
    };

    const sendBudget = new CameraSendBudget(size?.initialScale);
    let lastCameraSendMs = null;
    const encodeCameraFrameAcrossLayers = (rawFrame) => {
      const now = performance.now();
      const occupancy = activeSess.cameraSendOccupancy(now);
      const scale = sendBudget.captureScale(
        occupancy, now, lastCameraSendMs, forceCameraKeyframe, localVideoEncoders, activeSess.cameraProbeSlots,
      );
      if (size?.adaptive) {
        const layer = localVideoEncoders[0];
        if (layer && !layer.dynacastPaused) {
          const boundary = scale > 0 && layer.enc.encodeQueueSize === 0 &&
            (forceCameraKeyframe || layer.needsKeyframe ||
              sendBudget.keyframeDue(layer.encodedCount, layer.lastKeyframeMs, now, layer.shortRefresh));
          size.sample(sendBudget.scale, occupancy, now, boundary);
        }
      }
      if (scale === 0) return;
      // After a long capture or transport stall the decoder may already have
      // discarded the last GOP. Resume with a single independent picture.
      if (lastCameraSendMs !== null && now - lastCameraSendMs > 320) forceCameraKeyframe = true;
      const { frame, owned } = bakeUprightCameraFrame(rawFrame);
      try {
        const fw = frame.displayWidth || frame.codedWidth || 0;
        const fh = frame.displayHeight || frame.codedHeight || 0;
        const isPortrait = fh > fw && fw > 0;
        if (vidElForOrient) {
          vidElForOrient.classList.toggle("portrait", isPortrait);
        }
        if (forceCameraKeyframe) {
          for (const item of localVideoEncoders) {
            item.needsKeyframe = true;
          }
          forceCameraKeyframe = false;
        }
        for (const item of localVideoEncoders) {
          if (now < item.streamState.openRetryAfter) continue;
          const w = size?.width ?? item.w;
          const h = size?.height ?? item.h;
          const targetW = isPortrait ? h : w;
          const targetH = isPortrait ? w : h;
          const reserve = activeSess.cameraFec?.stats.ready ? activeSess.cameraFec.pct : 0;
          const target = Math.max(64_000, Math.round(item.bps * scale * (100 / (100 + reserve))));
          let bitrate = activeSess.cameraRepair && !activeSess.keyBudget
            ? recoveryBitrate(item, target, now, occupancy) : target;
          if (item.encW !== targetW || item.encH !== targetH) {
            if (size) updateCameraBadge();
            try {
              if (item.enc && item.enc.state !== "closed") item.enc.close();
            } catch {}
            // A resize happens at an already requested or periodic IDR.
            // Rotation alone may happen mid-GOP and must force a new IDR.
            if ((item.encH > item.encW) !== isPortrait) item.needsKeyframe = true;
            item.encW = targetW;
            item.encH = targetH;
            item.enc = openVideoEncoder(
              activeSess,
              item.alias,
              targetW,
              targetH,
              bitrate,
              24,
              item.name,
              false,
              activeVideoCodec,
              camTsNorm,
              () => {
                item.needsKeyframe = true;
              },
              item.frameEncryptor,
              item.streamState,
            );
          }
          if (
            !item.dynacastPaused &&
            item.enc &&
            item.enc.state === "configured" &&
            item.enc.encodeQueueSize <= MAX_ENCODER_QUEUE
          ) {
            const keyFrame = sendBudget.beginFrame(item, now);
            if (activeSess.keyBudget) {
              bitrate = activeSess.keyBudget.bitrate(target, keyFrame, occupancy, item.streamState.keyWrites, now);
            }
            const cfg = item.streamState.encoderConfig;
            if (cfg.bitrate !== bitrate) {
              item.enc.configure({ ...cfg, bitrate });
              cfg.bitrate = bitrate;
            }
            item.enc.encode(frame, {keyFrame});
            lastCameraSendMs = now;
            if (keyFrame) {
              item.streamState.encodingGroup = item.streamState.groupId + 1n;
              item.streamState.encodingSince = now;
            }
          }
        }
      } finally {
        if (owned) frame.close();
      }
    };

    const vTrack = localMediaStream.getVideoTracks()[0];
    if (vTrack && typeof MediaStreamTrackProcessor !== "undefined") {
      const processor = new MediaStreamTrackProcessor({ track: vTrack });
      const reader = processor.readable.getReader();
      (async () => {
        try {
          while (sessionEpoch === myEpoch && session === activeSess) {
            const { value: frame, done } = await reader.read();
            if (done || !frame) break;
            try {
              if (camEnabled) {
                encodeCameraFrameAcrossLayers(frame);
              }
            } finally {
              frame.close();
            }
          }
        } catch {
          // Track closed on leave.
        } finally {
          reader.cancel().catch(() => {});
        }
      })();
    } else if (vTrack && typeof VideoFrame !== "undefined") {
      const vidEl = $("localVideo");
      fallbackCamFrameTimer = setInterval(() => {
        if (sessionEpoch !== myEpoch || session !== activeSess || !camEnabled || !vidEl || vidEl.readyState < 2) {
          return;
        }
        let frame = null;
        try {
          frame = new VideoFrame(vidEl, { timestamp: sessionNowUs() });
          encodeCameraFrameAcrossLayers(frame);
        } catch {
          // Video element not yet ready for frame grab.
        } finally {
          if (frame) frame.close();
        }
      }, 42);
    }
  } else {
    log("WebCodecs VideoEncoder unavailable; video publishing disabled");
  }

  // 2. Publish Microphone Audio (Opus @ 48 kHz + linear resampler for 44.1k/96k hardware mics)
  if (typeof AudioEncoder !== "undefined") {
    const aTrack = localMediaStream.getAudioTracks()[0];
    const aSettings = aTrack && aTrack.getSettings ? aTrack.getSettings() : {};
    const encChannels = aSettings.channelCount === 2 ? 2 : 1;
    const baseAudioName = encChannels === 2 ? "audio-stereo" : "audio";
    const audioTrackName = activeE2eeCtx ? `${baseAudioName}-sframe` : baseAudioName;
    const audioAlias = 2n;

    const audioSid = await publish(audioTrackName, audioAlias, "audio");
    if (sessionEpoch !== myEpoch || session !== activeSess) return;
    localPublishedStreams.push({ streamId: audioSid, alias: audioAlias, name: audioTrackName, kind: "audio" });

    let audioGroup = 1n;
    let lastDbov = 0x7f;
    const publishedChannels = encChannels;
    const micTsNorm = createCaptureTimestampNormalizer();
    const audioEncryptorRef = createManagedEncryptorRef(uid, "audio");
    let audioTxChain = Promise.resolve();

    const createAndConfigureAudioEnc = (ch) => {
      const enc = new AudioEncoder({
        output: (chunk) => {
          if (session !== activeSess) return;
          const data = new Uint8Array(chunk.byteLength);
          chunk.copyTo(data);
          audioGroup += 1n;
          const curGroup = audioGroup;
          const curDbov = lastDbov;
          const hideLevel = Boolean(activeE2eeCtx && e2eeHideAudioLevel);
          const alignedTsUs = micTsNorm(chunk.timestamp);
          const sendAudio = (wireBytes) =>
            activeSess
              .publishLocFrame({
                trackAlias: audioAlias,
                groupId: curGroup,
                objectId: 0n,
                payload: wireBytes,
                timestampUs: BigInt(alignedTsUs),
                isKeyframe: true,
                endOfGroup: true,
                priority: 0x10,
                isAudio: true,
                omitAudioLevel: hideLevel,
                audioLevelDbov: hideLevel ? null : curDbov,
              })
              .then((res) => {
                if (!res || res.sent !== false) {
                  stats.txAudioFrames += 1;
                }
              })
              .catch(() => {});

          if (!audioEncryptorRef) {
            sendAudio(data);
          } else {
            audioTxChain = audioTxChain
              .then(async () => {
                if (session !== activeSess) return;
                const encrypted = await audioEncryptorRef.fn(data, curGroup, 0n, true);
                stats.e2eeEncryptedFrames += 1;
                await sendAudio(encrypted);
              })
              .catch(() => {});
          }
        },
        error: (e) => log(`AudioEncoder error: ${e.message}`),
      });
      enc.configure({
        codec: "opus",
        sampleRate: AUDIO_SAMPLE_RATE,
        numberOfChannels: ch,
        bitrate: ch === 2 ? 64_000 : 48_000,
      });
      return enc;
    };

    localAudioEncoder = createAndConfigureAudioEnc(publishedChannels);

    if (aTrack && typeof MediaStreamTrackProcessor !== "undefined") {
      const aProc = new MediaStreamTrackProcessor({ track: aTrack });
      const aReader = aProc.readable.getReader();
      const localSpeakHolder = {
        get speakTimer() { return localSpeakTimer; },
        set speakTimer(v) { localSpeakTimer = v; },
      };
      const resampler = createLinearResamplerTo48k(publishedChannels);
      let resampledTsUs = sessionNowUs();
      (async () => {
        try {
          while (sessionEpoch === myEpoch && session === activeSess) {
            const { value: aData, done } = await aReader.read();
            if (done || !aData) break;
            try {
              if (micEnabled) {
                const actualCh = Math.min(2, Math.max(1, aData.numberOfChannels || 1));
                const actualSr = aData.sampleRate || AUDIO_SAMPLE_RATE;
                if (!localAudioEncoder || localAudioEncoder.state !== "configured") {
                  try {
                    if (localAudioEncoder && localAudioEncoder.state !== "closed") {
                      localAudioEncoder.close();
                    }
                    localAudioEncoder = createAndConfigureAudioEnc(publishedChannels);
                  } catch {
                    // Skip frame if encoder rebuild fails.
                  }
                }
                if (
                  localAudioEncoder &&
                  localAudioEncoder.state === "configured" &&
                  localAudioEncoder.encodeQueueSize <= MAX_ENCODER_QUEUE
                ) {
                  const frames = aData.numberOfFrames;
                  const rawPlanes = Array.from({ length: actualCh }, () => new Float32Array(frames));
                  try {
                    for (let ch = 0; ch < actualCh; ch++) {
                      aData.copyTo(rawPlanes[ch], { planeIndex: ch, format: "f32-planar" });
                    }
                  } catch {
                    // Leave zero-filled on layout mismatch.
                  }
                  // Keep encoded Opus channel count strictly locked to `publishedChannels`
                  // (`audio` = mono, `audio-stereo` = stereo) so decoder & MSF catalog never diverge!
                  let targetPlanes = rawPlanes;
                  if (publishedChannels === 1 && actualCh >= 2) {
                    const mono = new Float32Array(frames);
                    const c0 = rawPlanes[0];
                    const c1 = rawPlanes[1];
                    for (let i = 0; i < frames; i++) mono[i] = (c0[i] + c1[i]) * 0.5;
                    targetPlanes = [mono];
                  } else if (publishedChannels === 2 && actualCh === 1) {
                    targetPlanes = [rawPlanes[0], rawPlanes[0]];
                  }
                  lastDbov = computeRfc6464Dbov(targetPlanes[0]);
                  if (isSpeakingByte(lastDbov)) {
                    flashSpeakingTile($("localTile"), localSpeakHolder);
                  }
                  if (actualSr === AUDIO_SAMPLE_RATE && actualCh === publishedChannels) {
                    localAudioEncoder.encode(aData);
                  } else if (typeof AudioData !== "undefined") {
                    if (actualSr === AUDIO_SAMPLE_RATE) {
                      const packed = new Float32Array(frames * publishedChannels);
                      for (let ch = 0; ch < publishedChannels; ch++) {
                        packed.set(targetPlanes[ch], ch * frames);
                      }
                      const adMatched = new AudioData({
                        format: "f32-planar",
                        sampleRate: AUDIO_SAMPLE_RATE,
                        numberOfFrames: frames,
                        numberOfChannels: publishedChannels,
                        timestamp: Number.isFinite(aData.timestamp) ? aData.timestamp : sessionNowUs(),
                        data: packed,
                      });
                      try {
                        localAudioEncoder.encode(adMatched);
                      } finally {
                        adMatched.close();
                      }
                    } else {
                      const rs = resampler(targetPlanes, frames, actualSr);
                      if (rs.frames > 0 && rs.packed) {
                        const ad48 = new AudioData({
                          format: "f32-planar",
                          sampleRate: AUDIO_SAMPLE_RATE,
                          numberOfFrames: rs.frames,
                          numberOfChannels: publishedChannels,
                          timestamp: resampledTsUs,
                          data: rs.packed,
                        });
                        try {
                          resampledTsUs += Math.round((rs.frames * 1_000_000) / AUDIO_SAMPLE_RATE);
                          localAudioEncoder.encode(ad48);
                        } finally {
                          ad48.close();
                        }
                      }
                    }
                  }
                }
              }
            } finally {
              aData.close();
            }
          }
        } catch {
          // Audio track ended.
        } finally {
          aReader.cancel().catch(() => {});
        }
      })();
    } else if (typeof AudioData !== "undefined") {
      // Headless / no-microphone fallback: emit near-silent (-77 dBov, VAD=0) 20ms PCM frames so real
      // Opus packets flow without audible hum or false active-speaker dominance!
      let tsUs = sessionNowUs();
      let phase = 0;
      const pcm = new Float32Array(AUDIO_FRAME_SAMPLES * publishedChannels);
      synthAudioTimer = setInterval(() => {
        if (
          sessionEpoch !== myEpoch ||
          session !== activeSess ||
          !micEnabled ||
          !localAudioEncoder ||
          localAudioEncoder.state !== "configured" ||
          localAudioEncoder.encodeQueueSize > MAX_ENCODER_QUEUE
        ) {
          return;
        }
        for (let i = 0; i < AUDIO_FRAME_SAMPLES; i++) {
          const s = Math.sin(phase) * 0.0002;
          pcm[i] = s;
          if (publishedChannels === 2) pcm[AUDIO_FRAME_SAMPLES + i] = s;
          phase += (2 * Math.PI * 330) / AUDIO_SAMPLE_RATE;
        }
        lastDbov = computeRfc6464Dbov(pcm.subarray(0, AUDIO_FRAME_SAMPLES));
        const ad = new AudioData({
          format: "f32-planar",
          sampleRate: AUDIO_SAMPLE_RATE,
          numberOfFrames: AUDIO_FRAME_SAMPLES,
          numberOfChannels: publishedChannels,
          timestamp: tsUs,
          data: pcm,
        });
        try {
          tsUs += 20_000;
          localAudioEncoder.encode(ad);
        } finally {
          ad.close();
        }
      }, 20);
    }
  } else {
    log("WebCodecs AudioEncoder unavailable; audio publishing disabled");
  }
}

// =============================================================================
// Dynamic Screen Share (Mutex-Guarded & Epoch-Safe)
// =============================================================================

async function startScreenShare(forceSynthetic = false) {
  if (!session || !activePolicy?.canPublish || screenActive || screenBusy) return;
  if (activePolicy.requireE2ee && !activeE2eeCtx) throw new Error("Media key required.");
  if (typeof VideoEncoder === "undefined") {
    log("VideoEncoder unavailable; cannot share screen");
    return;
  }
  const myEpoch = sessionEpoch;
  const myOp = ++screenOpSeq;
  const activeSess = session;
  screenBusy = true;
  screenCancelRequested = false;
  $("btnToggleScreen").disabled = true;

  const task = (async () => {
    let stream = null;
    let localSynTimer = null;
    let publishedSid = null;

    try {
      if (!forceSynthetic && navigator.mediaDevices && navigator.mediaDevices.getDisplayMedia) {
        try {
          stream = await navigator.mediaDevices.getDisplayMedia({
            video: { width: { ideal: 1920 }, height: { ideal: 1080 }, frameRate: { ideal: 15 } },
            audio: false,
          });
        } catch (e) {
          log(`Screen share cancelled or unavailable (${e.message})`);
          return;
        }
      } else {
        const syn = createSyntheticVideoStream(currentUid, "Screen", 1920, 1080, 15);
        localSynTimer = syn.timer;
        stream = syn.stream;
      }

      if (sessionEpoch !== myEpoch || screenOpSeq !== myOp || session !== activeSess || screenCancelRequested) {
        if (localSynTimer) clearInterval(localSynTimer);
        stream.getTracks().forEach((t) => t.stop());
        return;
      }

      const vTrack = stream.getVideoTracks()[0];
      const settings = vTrack.getSettings ? vTrack.getSettings() : {};
      const srcW = Math.max(320, settings.width || 1920);
      const srcH = Math.max(180, settings.height || 1080);
      const scale = Math.min(1, 1920 / srcW, 1080 / srcH);
      const w = Math.max(320, Math.round(srcW * scale) & ~1);
      const h = Math.max(180, Math.round(srcH * scale) & ~1);
      const scrCodec = await resolveEncoderCodec(activeCodecChoice, w, h, 1_800_000, 15);

      if (sessionEpoch !== myEpoch || screenOpSeq !== myOp || session !== activeSess || screenCancelRequested) {
        if (localSynTimer) clearInterval(localSynTimer);
        stream.getTracks().forEach((t) => t.stop());
        return;
      }

      const alias = nextPublishAlias;
      nextPublishAlias += 1n;
      const baseScrName = scrCodec === H265_CODEC ? "screen-h265" : "screen";
      const scrTrackName = activeE2eeCtx ? `${baseScrName}-sframe` : baseScrName;
      publishedSid = await activeSess.publishTrack(["room", currentRoom, currentUid], scrTrackName, alias);

      if (sessionEpoch !== myEpoch || screenOpSeq !== myOp || session !== activeSess || screenCancelRequested) {
        if (localSynTimer) clearInterval(localSynTimer);
        stream.getTracks().forEach((t) => t.stop());
        if (publishedSid !== null && publishedSid !== undefined) {
          await activeSess.unpublishTrack(publishedSid).catch(() => {});
        }
        return;
      }

      let screenNeedsKeyframe = true;
      screenDynacastPaused = false;
      const scrTsNorm = createCaptureTimestampNormalizer();
      screenStream = stream;
      screenSynthTimer = localSynTimer;
      screenPubStreamId = publishedSid;
      screenActive = true;
      screenEncoderState = { groupId: 1n, objectId: 0n, txChain: Promise.resolve(), closed: false };
      screenEncoder = openVideoEncoder(
        activeSess,
        alias,
        w,
        h,
        1_800_000,
        15,
        scrTrackName,
        true,
        scrCodec,
        scrTsNorm,
        () => {
          screenNeedsKeyframe = true;
        },
        createManagedEncryptorRef(currentUid, "screen"),
        screenEncoderState,
      );

      const tileEl = document.createElement("article");
      tileEl.className = "tile screen-tile";
      const vid = document.createElement("video");
      vid.autoplay = true;
      vid.muted = true;
      vid.playsInline = true;
      vid.srcObject = stream;
      const overlay = document.createElement("div");
      overlay.className = "tile-overlay";
      const tagSpan = document.createElement("span");
      tagSpan.className = "tile-tag";
      tagSpan.textContent = "Your Screen Share";
      const subSpan = document.createElement("span");
      subSpan.className = "tile-sub";
      subSpan.textContent = `${w}×${h}`;
      overlay.appendChild(tagSpan);
      overlay.appendChild(subSpan);
      tileEl.appendChild(vid);
      tileEl.appendChild(overlay);
      const grid = $("stageGrid");
      grid.insertBefore(tileEl, grid.firstChild);
      screenTileEl = tileEl;

      syncControlButtons();
      log(`Started screen share (${w}×${h}, alias=${alias})`);

      vTrack.onended = () => {
        stopScreenShare().catch(() => {});
      };

      if (typeof MediaStreamTrackProcessor !== "undefined") {
        const proc = new MediaStreamTrackProcessor({ track: vTrack });
        const reader = proc.readable.getReader();
        let frameCount = 0;
        (async () => {
          try {
            while (sessionEpoch === myEpoch && session === activeSess && screenActive) {
              const { value: frame, done } = await reader.read();
              if (done || !frame) break;
              try {
                if (
                  !screenDynacastPaused &&
                  screenEncoder &&
                  screenEncoder.state === "configured" &&
                  screenEncoder.encodeQueueSize <= MAX_ENCODER_QUEUE
                ) {
                  const kf = screenNeedsKeyframe || screenForceKeyframe || frameCount % 30 === 0;
                  screenNeedsKeyframe = false;
                  screenForceKeyframe = false;
                  screenEncoder.encode(frame, { keyFrame: kf });
                  frameCount += 1;
                }
              } finally {
                frame.close();
              }
            }
          } catch {
            // Screen track stopped.
          } finally {
            reader.cancel().catch(() => {});
          }
        })();
      } else if (typeof VideoFrame !== "undefined") {
        let frameCount = 0;
        fallbackScreenFrameTimer = setInterval(() => {
          if (sessionEpoch !== myEpoch || session !== activeSess || !screenActive || vid.readyState < 2) {
            return;
          }
          let frame = null;
          try {
            if (screenDynacastPaused) return;
            frame = new VideoFrame(vid, { timestamp: sessionNowUs() });
            if (
              screenEncoder &&
              screenEncoder.state === "configured" &&
              screenEncoder.encodeQueueSize <= MAX_ENCODER_QUEUE
            ) {
              const kf = screenNeedsKeyframe || screenForceKeyframe || frameCount % 30 === 0;
              screenNeedsKeyframe = false;
              screenForceKeyframe = false;
              screenEncoder.encode(frame, { keyFrame: kf });
              frameCount += 1;
            }
          } catch {
            // Video element not yet ready.
          } finally {
            if (frame) frame.close();
          }
        }, 67);
      }
    } finally {
      if (screenStartTask === task) {
        screenStartTask = null;
      }
      if (screenOpSeq === myOp && sessionEpoch === myEpoch) {
        screenBusy = false;
        $("btnToggleScreen").disabled = false;
      }
    }
  })();

  screenStartTask = task;
  return task;
}

async function stopScreenShare() {
  screenOpSeq += 1;
  screenCancelRequested = true;
  // Never await an in-flight `getDisplayMedia` prompt so Leave/disconnect never deadlocks;
  // `startScreenShare` checks `screenOpSeq` / `screenCancelRequested` on resolution and stops tracks.
  screenStartTask = null;
  if (fallbackScreenFrameTimer) {
    clearInterval(fallbackScreenFrameTimer);
    fallbackScreenFrameTimer = null;
  }
  if (!screenActive) {
    screenBusy = false;
    if ($("btnToggleScreen")) $("btnToggleScreen").disabled = false;
    return;
  }
  screenBusy = true;
  if ($("btnToggleScreen")) $("btnToggleScreen").disabled = true;
  screenActive = false;
  screenDynacastPaused = false;
  if (screenSynthTimer) {
    clearInterval(screenSynthTimer);
    screenSynthTimer = null;
  }
  const drainingScreenState = screenEncoderState;
  if (drainingScreenState) {
    drainingScreenState.closed = true;
  }
  screenEncoderState = null;
  if (screenEncoder) {
    try { if (screenEncoder.state !== "closed") screenEncoder.close(); } catch {}
    screenEncoder = null;
  }
  if (drainingScreenState) {
    await drainingScreenState.txChain.catch(() => {});
  }
  if (screenStream) {
    screenStream.getTracks().forEach((t) => t.stop());
    screenStream = null;
  }
  if (screenTileEl) {
    screenTileEl.remove();
    screenTileEl = null;
  }
  for (let i = activeEncryptorRefs.length - 1; i >= 0; i -= 1) {
    if (activeEncryptorRefs[i].kind === "screen") {
      activeEncryptorRefs[i].active = false;
      activeEncryptorRefs.splice(i, 1);
    }
  }
  const sid = screenPubStreamId;
  screenPubStreamId = null;
  syncControlButtons();
  try {
    if (sid !== null && sid !== undefined && session) {
      await session.unpublishTrack(sid).catch(() => {});
    }
  } finally {
    screenBusy = false;
    if ($("btnToggleScreen")) $("btnToggleScreen").disabled = false;
  }
  log("Stopped screen share (PUBLISH_DONE sent)");
}

// =============================================================================
// Meeting Join / Leave Lifecycle (Epoch-Fenced)
// =============================================================================

function isNonRetryableMoqtError(code) {
  return code === 1n || code === 3n || code === 4n || code === 5n || code === 0x12n;
}

function scheduleCatalogResubscribe(targetSess, targetEpoch, roomId, delayMs = 600) {
  if (catalogRetryTimer) {
    clearTimeout(catalogRetryTimer);
    catalogRetryTimer = null;
  }
  catalogRetryTimer = setTimeout(() => {
    catalogRetryTimer = null;
    if (session !== targetSess || sessionEpoch !== targetEpoch || catalogStreamId !== null) {
      return;
    }
    targetSess
      .subscribeRoomCatalog(roomId)
      .then((sid) => {
        if (session === targetSess && sessionEpoch === targetEpoch) {
          catalogStreamId = sid;
        }
      })
      .catch(() => {
        if (session === targetSess && sessionEpoch === targetEpoch) {
          scheduleCatalogResubscribe(targetSess, targetEpoch, roomId, Math.min(5000, delayMs * 2));
        }
      });
  }, delayMs);
}

// Keep the camera publications and their SFrame counters intact while muted.
// Serialize rapid toggles and never change the next session's publications.
async function syncCameraOff() {
  const sess = session, epoch = sessionEpoch;
  if (!sess || sess.updatingCameraOff || !localVideoEncoders.length) return;
  const name = activeE2eeCtx ? CAMERA_OFF_E2EE : CAMERA_OFF;
  const current = () => session === sess && sessionEpoch === epoch && !sess.closed;
  sess.updatingCameraOff = true;
  try {
    while (current()) {
      const index = localPublishedStreams.findIndex(p => p.name === name);
      if (camEnabled) {
        if (index === -1) return;
        const [pub] = localPublishedStreams.splice(index, 1);
        await sess.unpublishTrack(pub.streamId, {timeoutMs: 5000});
      } else {
        if (index !== -1) return;
        const alias = nextPublishAlias++;
        await sess.publishTrack(["room", currentRoom, currentUid], name, alias, {
          onAllocated: streamId => localPublishedStreams.push({streamId, alias, name, kind: "eventtimeline"}),
        });
        if (!camEnabled) return;
      }
    }
  } catch {
    if (current()) log("Camera status unavailable. Local camera controls still apply.");
  } finally {
    sess.updatingCameraOff = false;
  }
}

function monitoredCameras(sess) {
  if (document.hidden || screenActive || screenBusy || screenStartTask ||
      typeof VideoDecoder === "undefined") return null;
  const ids = [];
  const off = activeE2eeCtx ? CAMERA_OFF_E2EE : CAMERA_OFF;
  for (const sub of activeSubs.values()) {
    if (sub.kind === "video" && sub.streamId != null && sess.streamIdToAlias.has(sub.streamId) &&
        !trackKeyToSubKind.has(`room/${currentRoom}/${sub.uid}/${off}`) &&
        !remoteParticipants.get(sub.uid)?.videoSlot?.unsupported) {
      ids.push(String(sub.streamId));
    }
  }
  return ids.length ? ids.sort().join(",") : null;
}

function watchAutoTransport({sess, epoch, wsUrl, authorize, adopt}) {
  const health = new AutoTransportHealth();
  const badge = $("badgeTransport");
  const normal = badge.textContent;
  let stopped = false;
  let switching = false;
  let candidate = null;
  let revision = 0;
  let retryAt = 0;
  const current = () => !stopped && session === sess && sessionEpoch === epoch && !sess.closed;
  const status = text => {
    if (current() && badge.textContent !== text) {
      badge.textContent = text;
      badge.className = text === normal ? "pill ok" : "pill warn";
    }
  };
  const reset = () => {
    revision++;
    health.reset();
    candidate?.close({notify: false});
    status(normal);
  };
  const stop = () => {
    stopped = true;
    clearInterval(timer);
    document.removeEventListener("visibilitychange", reset);
    reset();
  };
  const switchToWs = async (now, cameras) => {
    switching = true;
    const start = revision;
    const {e2eeAuthFailures} = stats;
    const eligible = () => current() && start === revision && monitoredCameras(sess) === cameras &&
      stats.e2eeAuthFailures === e2eeAuthFailures &&
      !health.recoveredDuringSetup(performance.now(), stats);
    status("WebTransport · Checking WebSocket…");
    try {
      const ready = await prepareWebSocket({
        current: eligible, authorize, wsUrl,
        create: token => {
          candidate = new LunaCastSession({
            wasmUrl: "./lunacast_wasm.wasm", authJwt: token, liveMedia: true, targetBufferMs: 60,
            onEvent: ev => { if (ev.type === "Goaway") reset(); },
          });
          return candidate;
        },
      });
      if (!ready || !eligible() || ready.session.closed) return;
      candidate = null;
      status("Auto · Switching to WebSocket…");
      stop();
      adopt({...ready, requestedAt: now});
    } catch {
      if (eligible()) {
        retryAt = performance.now() + 60_000;
        log("Auto could not prepare WebSocket. Staying on WebTransport.");
        status("WebTransport · WebSocket unavailable");
      }
    } finally {
      candidate?.close({notify: false});
      candidate = null;
      switching = false;
      health.reset();
      if (!retryAt) status(normal);
    }
  };
  const timer = setInterval(() => {
    if (!current() || switching) return;
    const now = performance.now();
    if (now < retryAt) return;
    retryAt = 0;
    const cameras = monitoredCameras(sess);
    const state = health.observe(now, cameras, stats, sess.hasMediaWriteBacklog);
    if (state === "switch") void switchToWs(now, cameras);
    else status(state === "poor" ? "WebTransport · Video unstable" : normal);
  }, 1000);
  document.addEventListener("visibilitychange", reset);
  return stop;
}

async function cleanupCurrentSessionResources(handoffFrom) {
  stopAutoMonitor?.();
  stopAutoMonitor = null;
  if (renewalTimer !== null) { clearTimeout(renewalTimer); renewalTimer = null; }
  activePolicy = null;
  if (pendingSession && pendingSession !== session) {
    const inflight = pendingSession;
    pendingSession = null;
    inflight.close({ notify: false });
  }
  await stopScreenShare();

  if (catalogRetryTimer) { clearTimeout(catalogRetryTimer); catalogRetryTimer = null; }
  if (subRetryTimer) { clearTimeout(subRetryTimer); subRetryTimer = null; }
  if (localSpeakTimer) { clearTimeout(localSpeakTimer); localSpeakTimer = null; }
  if (copyInviteTimer) { clearTimeout(copyInviteTimer); copyInviteTimer = null; }
  subRetryCounts.clear();
  catalogStreamId = null;
  latestCatalogTracks = [];
  screenDynacastPaused = false;

  if (fallbackCamFrameTimer) { clearInterval(fallbackCamFrameTimer); fallbackCamFrameTimer = null; }
  if (synthVideoTimer) { clearInterval(synthVideoTimer); synthVideoTimer = null; }
  if (synthAudioTimer) { clearInterval(synthAudioTimer); synthAudioTimer = null; }
  if (statsUiTimer) { clearInterval(statsUiTimer); statsUiTimer = null; }

  for (const item of localVideoEncoders) {
    if (item.streamState) item.streamState.closed = true;
    try { if (item.enc && item.enc.state !== "closed") item.enc.close(); } catch {}
  }
  localVideoEncoders = [];
  if (localAudioEncoder) {
    try { if (localAudioEncoder.state !== "closed") localAudioEncoder.close(); } catch {}
    localAudioEncoder = null;
  }
  const pubsToClose = localPublishedStreams;
  localPublishedStreams = [];
  nextPublishAlias = 10n;

  if (localMediaStream) {
    localMediaStream.getTracks().forEach((t) => t.stop());
    localMediaStream = null;
  }
  if ($("localVideo")) $("localVideo").srcObject = null;
  if ($("localTile")) $("localTile").classList.remove("speaking");

  for (const uid of Array.from(remoteParticipants.keys())) removeRemoteParticipant(uid);
  for (const uid of Array.from(remoteScreens.keys())) removeRemoteScreen(uid);
  activeSubs.clear();
  trackKeyToSubKind.clear();
  lastIdrReqMs.clear();
  pendingCatalogUpdate = null;

  if (session) {
    const old = session;
    old.keyFec?.close();
    old.keyDelivery?.close();
    old.slidingFec?.close();
    old.cameraFec?.reset();
    session = null;
    if (!old.closed && pubsToClose.length > 0) {
      // Only a checked, connected replacement may skip the old media
      // drain. Still send PUBLISH_DONE before reusing the track names.
      const retiring = old === handoffFrom ? {drainMedia: false, timeoutMs: 600} : undefined;
      await Promise.all(pubsToClose
        .filter(pub => pub.streamId != null)
        .map(pub => old.unpublishTrack(pub.streamId, retiring).catch(() => false)));
    }
    old.close({ notify: false });
  }
  transportLabel = "-";
  activeE2eeCtx = null;
  activeE2eeCoordinator = null;
  for (const ref of activeEncryptorRefs) ref.active = false;
  activeEncryptorRefs.length = 0;

  $("meetingPanel").hidden = true;
  $("controlBar").hidden = true;
  $("lobbyPanel").hidden = false;
  $("badgeRoom").hidden = true;
  syncE2eeBadgeAndControls();
  $("badgePeers").hidden = true;
  $("btnCopyInvite").hidden = true;
  $("badgeTransport").textContent = "Disconnected";
  $("badgeTransport").className = "pill";
  const recBadge = document.getElementById("badgeRecording");
  if (recBadge) recBadge.hidden = true;
}

const runSerializedCleanup = createMeetingCleanup({
  release: cleanupCurrentSessionResources,
  activateAudio: () => ensureAudioContext(true),
  audioContext: () => audioCtx,
});

async function leaveMeeting({ preserveError = false } = {}) {
  sessionEpoch += 1;
  $("accessCodeInput").value = "";
  $("e2eeKeyInput").value = "";
  screenBusy = false;
  $("btnToggleScreen").disabled = false;
  $("btnJoin").disabled = false;
  if (!preserveError) showLobbyError("");
  await runSerializedCleanup();
}

async function joinMeeting(overrides = {}, resume = null) {
  if (!portalConfig) return;
  const myEpoch = ++sessionEpoch;
  showLobbyError("");

  const room = (overrides.room || $("roomInput").value || "").trim();
  const uid = (overrides.uid || $("uidInput").value || "").trim();
  const mode = overrides.mode || $("transportSelect").value || "auto";
  const preset = overrides.videoMode || $("videoModeSelect").value || "720p";
  const adaptive = preset === "adaptive-ramp" || REPAIR_PRESETS.has(preset);
  const videoMode = adaptive ? "single720" : preset;
  const cameraOptions = adaptive
    ? {...overrides, cameraResolution: "adaptive-ramp"} : overrides;
  const codecChoice = overrides.codec || ($("codecSelect") && $("codecSelect").value) || "h264";
  const maxBitrateBps = Number(overrides.maxBitrateBps ?? $("maxBitrateInput").value) || 0;
  const accessCode = overrides.accessCode ?? ($("accessCodeInput") ? $("accessCodeInput").value : "");
  const e2eeKey = String(overrides.e2eeKey ?? ($("e2eeKeyInput") ? $("e2eeKeyInput").value : ""));
  e2eeHideAudioLevel = overrides.e2eeHideAudioLevel !== undefined
    ? Boolean(overrides.e2eeHideAudioLevel)
    : Boolean(!$("e2eeHideAudioLevel") || $("e2eeHideAudioLevel").checked);

  if (!/^[A-Za-z0-9_-]{1,32}$/.test(room) || !/^[A-Za-z0-9_-]{1,32}$/.test(uid)) {
    showLobbyError("Room ID and UID must match [A-Za-z0-9_-]{1,32}.");
    return;
  }

  $("btnJoin").disabled = true;

  const prepared = resume?.prepared;
  let newSess = null;
  let draining = false;
  let reconnect = null;
  try {
    await runSerializedCleanup({joining: true, handoffFrom: prepared ? session : null});
    if (sessionEpoch !== myEpoch) return;

    const cfg = portalConfig;
    if (!cfg) throw new Error("Meeting configuration unavailable. Reload the page to retry.");
    validateTicketTargets(cfg, overrides);
    const {wtUrl, wsUrl, adminUrl, certSha256} = cfg;
    const serverCertHashBytes = certSha256 ? hexToCertBytes(certSha256) : null;
    const member = {room, uid, accessCode};
    const requestedAt = prepared?.requestedAt ?? performance.now();
    const ticket = prepared?.ticket ?? await mintMeetingTicket(cfg, member, maxBitrateBps);
    if (sessionEpoch !== myEpoch) return;
    const policy = await checkTicket(cfg, ticket, member, e2eeKey, resume?.policy);
    if (sessionEpoch !== myEpoch) return;
    const jwt = ticket.token;
    activePolicy = policy;
    if (policy.requireE2ee) e2eeHideAudioLevel = true;

    currentRoom = room;
    currentUid = uid;
    selfNs = `room/${room}/${uid}`;
    sessionClockOriginMs = performance.now();
    activeCodecChoice = codecChoice;
    activeVideoCodec = H264_CODEC;
    micEnabled = policy.canPublish && (resume?.mic ?? true);
    camEnabled = policy.canPublish && (resume?.cam ?? true);
    forceCameraKeyframe = true;
    resetStats();
    const nextE2eeCtx = resume?.context ?? (e2eeKey ? await createRoomE2eeContext(room, e2eeKey) : null);
    if (sessionEpoch !== myEpoch) return;
    activeE2eeCtx = nextE2eeCtx;
    activeE2eeCoordinator = nextE2eeCtx && !policy.requireE2ee
      ? new E2eeEpochCoordinator(nextE2eeCtx, {
          onRotated: (res) => {
            if (sessionEpoch !== myEpoch || activeE2eeCtx !== nextE2eeCtx) return;
            refreshManagedEncryptors();
            forceCameraKeyframe = true;
            screenForceKeyframe = true;
            syncE2eeBadgeAndControls();
            log(`E2EE auto-rotated via e2ee-ctrl -> epoch=${res.epoch} fp=${res.fingerprintHex.slice(0, 8)}`);
          },
        })
      : null;

    newSess = prepared?.session ?? new LunaCastSession({
      wasmUrl: "./lunacast_wasm.wasm",
      authJwt: jwt,
      liveMedia: true,
      // Allow successive QUIC loss recovery rounds relative to the audio
      // driving the shared clock. This is the SDK's scheduling margin.
      // The live decoder still draws available pictures immediately.
      targetBufferMs: mode === "ws" ? 60 : 240,
    });
    Object.assign(newSess, {
      onClose: (reason, {transportFailed} = {}) => {
        if (sessionEpoch === myEpoch && session === newSess) {
          if (transportFailed && !draining && reconnect && !document.hidden &&
              !screenActive && !screenBusy && !screenStartTask) {
            log("Auto lost WebTransport. Requesting a new ticket for WebSocket.");
            reconnect();
            return;
          }
          const expectedAfterLeave = sessionEpoch + 1;
          leaveMeeting({ preserveError: true }).then(() => {
            if (sessionEpoch === expectedAfterLeave && session === null) {
              showLobbyError(`Disconnected from meeting (${reason || "session closed"}).`);
            }
          });
        }
      },
      onEvent: (ev) => {
        if (ev.type === "Goaway") draining = true;
        if (session !== newSess) return;
        if (ev.type === "Connected") {
          log("MOQT draft-23 handshake established");
        } else if (ev.type === "SubscribeAccepted") {
          for (const sub of activeSubs.values()) {
            if (sub.streamId === ev.streamId) subRetryCounts.delete(sub.trackKey);
          }
        } else if (ev.type === "PublishAccepted" && (newSess.cameraFec || newSess.keyFec)) {
          const pub = localPublishedStreams.find(p => p.streamId === ev.streamId);
          if (pub) newSess.cameraFec?.accepted(pub.kind);
          if (newSess.keyFec && pub?.alias === newSess.keyFec.alias) newSess.keyFec.accepted = true;
          if (newSess.keyDelivery && pub?.alias === newSess.keyDelivery.alias) newSess.keyDelivery.accepted = true;
          if (newSess.slidingFec && pub?.alias === newSess.slidingFec.alias) newSess.slidingFec.accepted = true;
        } else if (ev.type === "CatalogUpdated") {
          log(`Catalog (${ev.tracks.length} tracks)`);
          newSess.cameraFec?.catalog(ev.tracks);
          enqueueCatalogReconcile(newSess, ev.tracks);
        } else if (ev.type === "PublisherUpdateRequested") {
          if (screenPubStreamId !== null && ev.streamId === screenPubStreamId) {
            if (ev.paused !== null) {
              screenDynacastPaused = ev.paused;
            }
            if (ev.requestKeyframe || ev.paused === false) {
              screenForceKeyframe = true;
            }
          } else {
            for (const item of localVideoEncoders) {
              if (item.streamId === ev.streamId) {
                if (newSess.cameraRepair) {
                  if (applyCameraUpdate(item, ev)) newSess.cameraRepair.stats.merged++;
                } else {
                  if (ev.paused !== null) item.dynacastPaused = ev.paused;
                  if (ev.requestKeyframe || ev.paused === false) item.needsKeyframe = true;
                }
              }
            }
          }
        } else if (ev.type === "Goaway") {
          stopAutoMonitor?.();
          log(`Server GOAWAY received (newUri=${ev.newSessionUri || "-"}, timeoutMs=${ev.timeoutMs})`);
        } else if (ev.type === "SubgroupAborted") {
          // Resetting a video stream must not interrupt the same user's audio.
          if (ev.track && classifyTrack(ev.track) === "audio") {
            const nsStr = (ev.track.namespace || []).join("/");
            const uid = parseUidFromNs(nsStr);
            const p = remoteParticipants.get(uid);
            if (p && p.audioSlot && typeof p.audioSlot.flushBuffer === "function") {
              p.audioSlot.flushBuffer();
            }
          }
        } else if (ev.type === "EventTimelineUpdated") {
          if (ev.track && Array.isArray(ev.records)) {
            if (ev.track.name === SLIDING_TIMELINE) {
              newSess.slidingFec?.repair(ev);
              return;
            }
            if (ev.track.name.startsWith("events-lc-idr-")) {
              if (ev.track.name === newSess.keyDelivery?.name) newSess.keyDelivery.receive(ev);
              else newSess.keyFec?.repair(ev);
              return;
            }
            if (newSess.cameraFec?.name === ev.track.name) {
              newSess.cameraFec.repair(ev);
              return;
            }
            const nsStr = (ev.track.namespace || []).join("/");
            const uid = parseUidFromNs(nsStr);
            const isE2eeCtrl = ev.track.name === "e2ee-ctrl";
            for (const rec of ev.records) {
              if (!rec || !rec.data || typeof rec.data !== "object") continue;
              if (isE2eeCtrl && activeE2eeCoordinator) {
                activeE2eeCoordinator.handleControlRecord(rec.data).then(result => {
                  if (!result.applied && result.reason !== "stale_epoch") throw new Error(result.reason);
                }).catch(() => {
                  if (sessionEpoch !== myEpoch || session !== newSess) return;
                  newSess.close({notify: false});
                  showLobbyError("Media key update failed. Sending stopped. Verify the meeting key before rejoining.");
                  void leaveMeeting({preserveError: true});
                });
              } else if (rec.data.text) {
                log(`[${uid}] ${rec.data.text}`);
              }
            }
          }
        } else if (ev.type === "TrackEnded") {
          log(`Track ended sid=${ev.streamId} status=${ev.statusCode}: ${ev.reason}`);
          if (catalogStreamId !== null && ev.streamId === catalogStreamId) {
            catalogStreamId = null;
            scheduleCatalogResubscribe(newSess, myEpoch, room, 500);
          } else {
            let endedTrackKey = null;
            for (const [subKey, sub] of Array.from(activeSubs.entries())) {
              if (sub.streamId === ev.streamId) {
                endedTrackKey = sub.trackKey;
                activeSubs.delete(subKey);
                if (sub.kind === "screen") {
                  let hasOtherScreen = false;
                  for (const rem of activeSubs.values()) {
                    if (rem.kind === "screen" && rem.uid === sub.uid) hasOtherScreen = true;
                  }
                  if (!hasOtherScreen) removeRemoteScreen(sub.uid);
                }
              }
            }
            if (endedTrackKey && latestCatalogTracks.length > 0 && !subRetryTimer) {
              const stillInCatalog = latestCatalogTracks.some((t) => {
                const ns = (t.namespace || "").replace(/^\/+|\/+$/g, "");
                return `${ns}/${t.name || ""}` === endedTrackKey;
              });
              if (stillInCatalog) {
                subRetryTimer = setTimeout(() => {
                  subRetryTimer = null;
                  if (session === newSess && sessionEpoch === myEpoch && latestCatalogTracks.length > 0) {
                    enqueueCatalogReconcile(newSess, latestCatalogTracks);
                  }
                }, 250);
              }
            }
          }
        } else if (ev.type === "RequestRejected") {
          log(`Request rejected sid=${ev.streamId} code=${ev.code}: ${ev.reason}`);
          if (catalogStreamId !== null && ev.streamId === catalogStreamId) {
            catalogStreamId = null;
            if (!isNonRetryableMoqtError(ev.code)) {
              scheduleCatalogResubscribe(newSess, myEpoch, room, 800);
            }
          } else if (screenPubStreamId !== null && ev.streamId === screenPubStreamId) {
            log(`Screen share publish rejected by server (code=${ev.code})`);
            stopScreenShare().catch(() => {});
          } else {
            let matchedLocalPub = false;
            for (let i = localPublishedStreams.length - 1; i >= 0; i--) {
              const pub = localPublishedStreams[i];
              if (pub.streamId === ev.streamId) {
                matchedLocalPub = true;
                localPublishedStreams.splice(i, 1);
                if (pub.kind === "audio" && localAudioEncoder) {
                  try { if (localAudioEncoder.state !== "closed") localAudioEncoder.close(); } catch {}
                  localAudioEncoder = null;
                } else {
                  for (let j = localVideoEncoders.length - 1; j >= 0; j--) {
                    if (localVideoEncoders[j].streamId === ev.streamId) {
                      try {
                        if (localVideoEncoders[j].enc && localVideoEncoders[j].enc.state !== "closed") {
                          localVideoEncoders[j].enc.close();
                        }
                      } catch {}
                      localVideoEncoders.splice(j, 1);
                    }
                  }
                }
              }
            }
            if (!matchedLocalPub) {
              for (const [subKey, sub] of activeSubs) {
                if (sub.streamId !== ev.streamId) continue;
                activeSubs.delete(subKey);
                if (!isNonRetryableMoqtError(ev.code)) scheduleTrackRetry(newSess, sub.trackKey);
              }
            }
          }
        } else if (ev.type === "MediaFrame") {
          if (!ev.track) return;
          if (newSess.cameraFec?.holdOriginal(ev)) return;

          const nsStr = (ev.track.namespace || []).join("/");
          const trName = ev.track.name || "";
          const tk = `${nsStr}/${trName}`;
          const mapped = trackKeyToSubKind.get(tk) || {
            uid: parseUidFromNs(nsStr),
            kind: classifyTrack({ name: trName }),
            codec: normalizeDecoderCodec("", trName),
            channels: trName.includes("stereo") ? 2 : 1,
            encrypted: isSFrameTrack(trName),
          };
          if (mapped.uid === currentUid) return;

          const logThrottledE2eeWarning = (msg) => {
            const nowMs = performance.now();
            if (nowMs - lastE2eeWarnMs >= 2500) {
              lastE2eeWarnMs = nowMs;
              log(msg);
            }
          };

          const deliverFrameWithE2ee = (holder, chainKey, slot, kindName, onReady) => {
            const e2eeNow = activeE2eeCtx;
            if (!e2eeNow) {
              if (mapped.encrypted) {
                stats.e2eeAuthFailures += 1;
                logThrottledE2eeWarning(
                  `SFrame E2EE required: dropped encrypted ${kindName} frame from "${mapped.uid}" (rejoin with the room E2EE key)`,
                );
                return;
              }
              onReady(ev);
              return;
            }
            if (!mapped.encrypted) {
              stats.e2eeAuthFailures += 1;
              logThrottledE2eeWarning(
                `SFrame E2EE downgrade rejected: dropped unencrypted ${kindName} frame from "${mapped.uid}"`,
              );
              return;
            }
            if (mapped.cipherSuite && mapped.cipherSuite !== e2eeNow.cipherSuiteName) {
              stats.e2eeAuthFailures += 1;
              logThrottledE2eeWarning(
                `SFrame cipher suite mismatch from "${mapped.uid}": got ${mapped.cipherSuite}, expected ${e2eeNow.cipherSuiteName}`,
              );
              return;
            }
            const wireCopy = new Uint8Array(ev.payload);
            const evMeta = { ...ev, payload: wireCopy, receivedAtMs: ev.receivedAtMs ?? performance.now() };
            holder[chainKey] = holder[chainKey]
              .then(async () => {
                if (session !== newSess || activeE2eeCtx !== e2eeNow) return;
                try {
                  if (newSess.keyFec?.duplicate(evMeta) || newSess.cameraFec?.duplicate(evMeta) ||
                      newSess.cameraRepair?.duplicate(evMeta) || newSess.slidingFec?.duplicate(evMeta)) return;
                  const decRes = await e2eeNow.decryptFrameWithMeta(
                    wireCopy,
                    mapped.uid,
                    kindName,
                    evMeta.groupId,
                    evMeta.objectId,
                    evMeta.isKeyframe,
                  );
                  if (session !== newSess || activeE2eeCtx !== e2eeNow) return;
                  if (newSess.slidingFec?.authenticated(evMeta, decRes.kid) === false) return;
                  stats.e2eeDecryptedFrames += 1;
                  newSess.cameraFec?.authenticated(evMeta, decRes.kid);
                  newSess.keyFec?.authenticated(evMeta);
                  if (evMeta.isKeyframe) newSess.keyDelivery?.authenticated(evMeta);
                  newSess.cameraRepair?.authenticated(evMeta, decRes.kid);
                  onReady({ ...evMeta, payload: decRes.plaintext, sframeKid: decRes.kid });
                } catch (err) {
                  if (session !== newSess || activeE2eeCtx !== e2eeNow) return;
                  if (err instanceof SFrameReplayError) {
                    stats.e2eeReplayDrops += 1;
                    return;
                  }
                  stats.e2eeAuthFailures += 1;
                  if (evMeta.slidingRecovered && newSess.slidingFec) {
                    newSess.slidingFec.stats.invalid++;
                    return;
                  }
                  if (evMeta.keyRecovered && newSess.keyFec) {
                    newSess.keyFec.stats.invalid++;
                    return;
                  }
                  if (evMeta.fetched && newSess.cameraRepair) {
                    newSess.cameraRepair.stats.invalid++;
                    return;
                  }
                  if (evMeta.recovered && newSess.cameraFec) {
                    // A bad repair cannot invalidate a still-pending original.
                    newSess.cameraFec.stats.invalid++;
                    return;
                  }
                  if (slot && typeof slot.onDroppedFrame === "function") {
                    slot.onDroppedFrame(evMeta);
                  }
                  logThrottledE2eeWarning(
                    `E2EE auth rejected ${kindName} frame from "${mapped.uid}": ${err.message}`,
                  );
                }
              })
              .catch(() => {});
          };

          if (mapped.kind === "audio") {
            stats.rxAudioFrames += 1;
            const p = getOrCreateRemoteParticipant(mapped.uid, undefined, mapped.channels);
            deliverFrameWithE2ee(p, "audioRxChain", p.audioSlot, "audio", (decEv) => {
              const hasWireLevel =
                decEv.audioLevelDbov !== null && decEv.audioLevelDbov !== undefined;
              p.audioSlot.useLocalVad = !hasWireLevel;
              if (!hasWireLevel) {
                stats.rxHiddenAudioLevelFrames += 1;
              }
              p.audioSlot.decode(decEv);
              if (hasWireLevel && isSpeakingByte(decEv.audioLevelDbov)) {
                flashSpeakingTile(p.tileEl, p);
              }
            });
          } else if (mapped.kind === "screen") {
            const s = getOrCreateRemoteScreen(mapped.uid, mapped.codec || H264_CODEC);
            stats.rxScreenFrames += 1;
            deliverFrameWithE2ee(s, "screenRxChain", s.videoSlot, "screen", (decEv) => {
              s.videoSlot.decode(decEv);
            });
          } else {
            const p = getOrCreateRemoteParticipant(mapped.uid, mapped.codec || H264_CODEC, undefined);
            stats.rxVideoFrames += 1;
            deliverFrameWithE2ee(p, "videoRxChain", p.videoSlot, "video", (decEv) => {
              p.videoSlot.decode(newSess.cameraTemporal?.unwrap(decEv) ?? decEv);
            });
          }
          if (!statsUiTimer) {
            statsUiTimer = setInterval(() => {
              if (!session) {
                clearInterval(statsUiTimer);
                statsUiTimer = null;
                return;
              }
              const offMs = Number(session.clockOffsetUs()) / 1000;
              if ($("statSlew")) $("statSlew").textContent = `${offMs.toFixed(1)} ms`;
              if ($("statAudioRx")) $("statAudioRx").textContent = String(stats.rxAudioFrames);
              if ($("statVideoRx")) $("statVideoRx").textContent = String(stats.rxVideoFrames);
              if ($("statScreenRx")) $("statScreenRx").textContent = String(stats.rxScreenFrames);
            }, 250);
          }
        }
      },
    });

    const deliver = newSess.onEvent;
    pendingSession = newSess;
    const info = prepared?.info ?? await newSess.connect({
      mode,
      wtUrl,
      adminUrl,
      wsUrl,
      serverCertHashBytes,
    });
    if (pendingSession === newSess) pendingSession = null;
    if (sessionEpoch !== myEpoch) {
      newSess.close({ notify: false });
      return;
    }

    if (newSess.closed) throw new Error("Transport closed before joining.");
    session = newSess;
    transportLabel = info.transport === "webtransport" ? "WebTransport" : "WS QMUX-v1";
    const auto = mode === "auto" || resume?.auto;
    const badgeText = `${transportLabel} (${info.protocol})` + (auto && info.transport === "ws" ? " · Auto" : "");

    const delayMs = overrides.repairMs ?? (REPAIR_PRESETS.has(preset) ? 100 : 0);
    if (delayMs && activeE2eeCtx && newSess.transportKind === "webtransport") {
      const {CameraRepair} = await import("./camera_repair.js");
      if (sessionEpoch !== myEpoch || session !== newSess) return;
      const mode = overrides.keyRecovery ?? REPAIR_PRESETS.get(preset) ?? "off";
      const adaptiveIdr = mode === "idr";
      const timed = mode === "adaptive" || mode === "sliding" || adaptiveIdr;
      const keyframeBusy = () => localVideoEncoders.some(item => {
        const st = item.streamState;
        return item.needsKeyframe || (st.encodingGroup != null && performance.now() - st.encodingSince < 200) ||
          Boolean((st.keyWrites ?? st.cameraWrites)?.idr);
      });
      const onRecovered = detail => window.__lunacastMeeting?.onCameraFecRecovered?.(detail);
      if (mode === "budget" || mode === "full" || timed) newSess.keyBudget = new CameraKeyBudget({adaptiveIdr});
      if (mode === "full" || timed) {
        const {CameraKeyFec, KEY_KIND, KEY_KIND_V2} = await import("./key_fec.js");
        if (sessionEpoch !== myEpoch || session !== newSess) return;
        newSess.keyFec = new CameraKeyFec({
          session: newSess, room, uid, context: activeE2eeCtx, alias: nextPublishAlias++, deliver,
          adaptiveIdr, encryptor: createManagedEncryptorRef(uid, adaptiveIdr ? KEY_KIND_V2 : KEY_KIND),
          onRecovered,
        });
      }
      if (adaptiveIdr) {
        const {CameraKeyDelivery, ACK_KIND} = await import("./key_delivery.js");
        if (sessionEpoch !== myEpoch || session !== newSess) return;
        newSess.keyDelivery = new CameraKeyDelivery({
          session: newSess, room, uid, context: activeE2eeCtx, alias: nextPublishAlias++,
          encryptor: createManagedEncryptorRef(uid, ACK_KIND),
          onSample: (ms, bytes) => newSess.keyBudget.delivery(ms, bytes),
        });
      }
      if (mode === "sliding") {
        const {SlidingFec, SLIDE_KIND} = await import("./sliding_fec.js");
        if (sessionEpoch !== myEpoch || session !== newSess) return;
        newSess.slidingFec = new SlidingFec({
          session: newSess, room, uid, context: activeE2eeCtx, alias: nextPublishAlias++, deliver,
          encryptor: createManagedEncryptorRef(uid, SLIDE_KIND), keyframeBusy,
          onRecovered: detail => onRecovered({...detail, sliding: true}),
        });
      }
      newSess.cameraRepair = new CameraRepair({
        selective: mode !== "off", adaptive: timed, keyframeBusy, onRecovered,
        session: newSess, room, uid, deliver, delayMs, refreshMs: overrides.refreshMs ?? 0,
      });
    } else if (delayMs) {
      log("Frame repair requires encrypted WebTransport. Using ordinary video recovery.");
    }
    if (overrides.temporalLayers > 1) {
      if (!activeE2eeCtx || room !== "netem" || !["sender1","sender2"].includes(uid) ||
          videoMode !== "single720" || newSess.transportKind !== "webtransport") {
        throw new Error("Temporal experiment requires the encrypted single-layer test pair");
      }
      const {CameraTemporal} = await import("./camera_temporal.js");
      if (sessionEpoch !== myEpoch || session !== newSess) return;
      newSess.cameraTemporal = new CameraTemporal(overrides.temporalLayers);
    }
    if (overrides.cameraFecPct) {
      const {CameraFec, repairKind} = await import("./camera_fec.js");
      if (sessionEpoch !== myEpoch || session !== newSess) return;
      const fec = new CameraFec({
        uid, room, videoMode, pct: overrides.cameraFecPct, session: newSess, context: activeE2eeCtx,
        windowSize: overrides.cameraFecWindow ?? 0,
        encryptor: createManagedEncryptorRef(uid, repairKind(overrides.cameraFecWindow)), deliver,
        onRecovered: detail => window.__lunacastMeeting?.onCameraFecRecovered?.(detail),
        advertise: async () => {
          if (sessionEpoch !== myEpoch || session !== newSess) return;
          const sid = await newSess.publishTrack(["room", room, uid], fec.name, fec.alias);
          if (sessionEpoch !== myEpoch || session !== newSess) return;
          localPublishedStreams.push({streamId: sid, alias: fec.alias, name: fec.name, kind: "eventtimeline"});
        },
      });
      newSess.cameraFec = fec;
      if (overrides.cameraFecHold) fec.holdForTest(overrides.cameraFecHold);
    }

    $("lobbyPanel").hidden = true;
    $("meetingPanel").hidden = false;
    $("controlBar").hidden = false;
    $("badgeRoom").hidden = false;
    $("badgeRoom").textContent = `Room: ${room}`;
    syncE2eeBadgeAndControls();
    $("badgePeers").hidden = false;
    $("btnCopyInvite").hidden = false;
    $("badgeTransport").textContent = badgeText;
    $("badgeTransport").className = "pill ok";
    updateParticipantCount();
    syncControlButtons();

    const subscribeCatalog = async () => {
      try {
        const sid = await newSess.subscribeRoomCatalog(room);
        if (sessionEpoch === myEpoch && session === newSess) catalogStreamId = sid;
      } catch {
        if (sessionEpoch === myEpoch && session === newSess) {
          scheduleCatalogResubscribe(newSess, myEpoch, room, 600);
        }
      }
    };
    // Restore incoming media on a verified WSS replacement without
    // waiting for device capture or three outgoing PUBLISH round trips.
    if (prepared) {
      await subscribeCatalog();
      if (sessionEpoch !== myEpoch || session !== newSess) return;
    }
    $("localTile").hidden = !policy.canPublish;
    if (policy.canPublish) {
      $("badgeTransport").textContent = "Connecting camera and microphone…";
      $("badgeTransport").className = "pill";
      await startLocalMediaPublish(myEpoch, newSess, room, uid, videoMode, codecChoice, cameraOptions);
      if (sessionEpoch !== myEpoch || session !== newSess) return;
      if (!camEnabled) void syncCameraOff();
      $("badgeTransport").textContent = badgeText;
      $("badgeTransport").className = "pill ok";
    }
    if (sessionEpoch !== myEpoch || session !== newSess) return;
    // Submit the optional timelines after media without waiting for their ACKs.
    const advertiseTimeline = (name, alias) => {
      newSess.publishTrack(["room", room, uid], name, alias).then(streamId => {
        if (session === newSess && sessionEpoch === myEpoch && streamId != null) {
          localPublishedStreams.push({streamId, alias, name, kind: "eventtimeline"});
        }
      }).catch(() => log("Optional recovery timeline unavailable. Continuing with the original video track."));
    };
    if (newSess.keyFec && localPublishedStreams.some(p => p.kind === "video")) {
      advertiseTimeline(newSess.keyFec.name, newSess.keyFec.alias);
      if (newSess.slidingFec) advertiseTimeline(SLIDING_TIMELINE, newSess.slidingFec.alias);
    }
    if (policy.canPublish && newSess.keyDelivery) advertiseTimeline(newSess.keyDelivery.name, newSess.keyDelivery.alias);

    if (!prepared) await subscribeCatalog();
    if (sessionEpoch !== myEpoch || session !== newSess) return;

    // Reauthorize with the pinned portal before attempting a handoff. Stick
    // to WS across renewals, until the participant leaves and rejoins.
    const resumeOn = (mode, prepared) => {
      void joinMeeting({...member, e2eeKey, e2eeHideAudioLevel, mode,
        maxBitrateBps, videoMode: preset, codec: codecChoice},
        {policy, mic: micEnabled, cam: camEnabled, auto, context: activeE2eeCtx, prepared});
    };
    if (mode === "auto" && info.transport === "webtransport" && wsUrl && !draining) {
      reconnect = () => resumeOn("ws");
      stopAutoMonitor = watchAutoTransport({
        sess: newSess, epoch: myEpoch, wsUrl,
        authorize: async () => {
          const next = await mintMeetingTicket(cfg, member, maxBitrateBps);
          await checkTicket(cfg, next, member, e2eeKey, policy);
          return next;
        },
        adopt: ready => resumeOn("ws", ready),
      });
    }
    if (!cfg.development) {
      $("accessCodeInput").value = "";
      $("e2eeKeyInput").value = "";
      // SETUP credentials are immutable. Tear down the old session, then
      // reauthorize the member before opening any new capture devices.
      renewalTimer = setTimeout(() => {
        if (sessionEpoch !== myEpoch || session !== newSess) return;
        resumeOn(info.transport === "ws" ? "ws" : mode);
      }, renewalDelay(policy.expiresIn, performance.now() - requestedAt));
    }
    log(
      `Joined room "${room}" as "${uid}" via ${transportLabel} (${activeVideoCodec}${
        activeE2eeCtx ? `, E2EE=${activeE2eeCtx.fingerprintHex}` : ""
      })`,
    );
  } catch (e) {
    if (pendingSession === newSess) pendingSession = null;
    if (newSess && session !== newSess) {
      newSess.close({ notify: false });
    }
    if (sessionEpoch === myEpoch) {
      await runSerializedCleanup();
      showLobbyError(`Failed to join meeting: ${e.message}`);
    }
  } finally {
    if (prepared && session !== prepared.session) prepared.session.close({notify: false});
    if (sessionEpoch === myEpoch) {
      $("btnJoin").disabled = false;
    }
  }
}

function syncControlButtons() {
  for (const id of ["btnToggleMic", "btnToggleCam", "btnToggleScreen"]) {
    $(id).hidden = !activePolicy?.canPublish;
  }
  $("btnToggleMic").textContent = micEnabled ? "Mic: On" : "Mic: Muted";
  $("btnToggleMic").className = micEnabled ? "active" : "off";
  $("btnToggleMic").setAttribute("aria-pressed", String(micEnabled));
  $("localMicDot").className = micEnabled ? "dot live" : "dot muted";

  $("btnToggleCam").textContent = camEnabled ? "Cam: On" : "Cam: Off";
  $("btnToggleCam").className = camEnabled ? "active" : "off";
  $("btnToggleCam").setAttribute("aria-pressed", String(camEnabled));

  $("btnToggleScreen").textContent = screenActive ? "Stop Share" : "Share Screen";
  $("btnToggleScreen").classList.toggle("active", screenActive);
  $("btnToggleScreen").setAttribute("aria-pressed", String(screenActive));

  $("btnToggleSpeaker").textContent = speakerEnabled ? "Speaker: On" : "Speaker: Muted";
  $("btnToggleSpeaker").className = speakerEnabled ? "active" : "off";
  $("btnToggleSpeaker").setAttribute("aria-pressed", String(speakerEnabled));
}

// =============================================================================
// UI Event Bindings & E2E Inspection Hook
// =============================================================================

if ($("btnToggleAccessCode") && $("accessCodeInput")) {
  $("btnToggleAccessCode").addEventListener("click", () => {
    const inp = $("accessCodeInput");
    const show = inp.type === "password";
    inp.type = show ? "text" : "password";
    $("btnToggleAccessCode").setAttribute("aria-pressed", String(show));
    $("btnToggleAccessCode").setAttribute("aria-label", show ? "Hide access code" : "Show access code");
    $("btnToggleAccessCode").textContent = show ? "Hide" : "Show";
  });
}

if ($("btnToggleE2eeKey") && $("e2eeKeyInput")) {
  $("btnToggleE2eeKey").addEventListener("click", () => {
    const inp = $("e2eeKeyInput");
    const show = inp.type === "password";
    inp.type = show ? "text" : "password";
    $("btnToggleE2eeKey").setAttribute("aria-pressed", String(show));
    $("btnToggleE2eeKey").setAttribute("aria-label", show ? "Hide E2EE media key" : "Show E2EE media key");
    $("btnToggleE2eeKey").textContent = show ? "Hide" : "Show";
  });
}

$("joinForm").addEventListener("submit", (e) => {
  e.preventDefault();
  joinMeeting();
});

$("btnToggleMic").addEventListener("click", () => {
  ensureAudioContext(true);
  micEnabled = !micEnabled;
  if (localMediaStream) {
    localMediaStream.getAudioTracks().forEach((t) => { t.enabled = micEnabled; });
  }
  syncControlButtons();
});

$("btnToggleCam").addEventListener("click", () => {
  ensureAudioContext(true);
  camEnabled = !camEnabled;
  if (camEnabled) forceCameraKeyframe = true;
  if (localMediaStream) {
    localMediaStream.getVideoTracks().forEach((t) => { t.enabled = camEnabled; });
  }
  syncControlButtons();
  void syncCameraOff();
});

$("btnToggleScreen").addEventListener("click", () => {
  ensureAudioContext(true);
  if (screenActive) {
    stopScreenShare().catch(() => {});
  } else {
    startScreenShare(false).catch((e) => log(`Screen share error: ${e.message}`));
  }
});

$("btnToggleSpeaker").addEventListener("click", () => {
  ensureAudioContext(true);
  speakerEnabled = !speakerEnabled;
  if (masterGain) masterGain.gain.value = speakerEnabled ? 1.0 : 0.0;
  syncControlButtons();
});

$("btnToggleLog").addEventListener("click", () => {
  const panel = $("logPanel");
  const show = panel.hidden;
  panel.hidden = !show;
  $("btnToggleLog").setAttribute("aria-expanded", String(show));
  $("meetingPanel").classList.toggle("with-log", show);
});

$("btnCopyInvite").addEventListener("click", async () => {
  const url = `${location.origin}${location.pathname}?room=${encodeURIComponent(currentRoom)}`;
  try {
    await navigator.clipboard.writeText(url);
    $("btnCopyInvite").textContent = "Copied!";
    if (copyInviteTimer) clearTimeout(copyInviteTimer);
    copyInviteTimer = setTimeout(() => {
      copyInviteTimer = null;
      if ($("btnCopyInvite")) $("btnCopyInvite").textContent = "Copy Room Link";
    }, 1400);
  } catch {
    log(`Room invite URL: ${url}`);
  }
});

$("btnLeave").addEventListener("click", () => {
  leaveMeeting().catch(() => {});
});

if ($("btnRotateE2eeRatchet")) {
  $("btnRotateE2eeRatchet").addEventListener("click", () => {
    rotateE2eeRatchet().catch((e) => log(`E2EE ratchet failed: ${e.message}`));
  });
}

if ($("btnRotateE2eePass")) {
  $("btnRotateE2eePass").addEventListener("click", () => {
    const nextPass = window.prompt("Enter new shared room E2EE passphrase (post-compromise rotation):");
    if (nextPass && nextPass.trim()) {
      rotateE2eePassphrase(nextPass.trim()).catch((e) => log(`E2EE passphrase update failed: ${e.message}`));
    }
  });
}

if ($("e2eeHideAudioLevel")) {
  $("e2eeHideAudioLevel").addEventListener("change", (ev) => {
    e2eeHideAudioLevel = Boolean(activePolicy?.requireE2ee || (ev.target && ev.target.checked));
  });
}

window.addEventListener("beforeunload", () => {
  stopAutoMonitor?.();
  if (session) session.close({ notify: false });
});

const developmentControls = {
  join: (opts) => joinMeeting(opts),
  holdCameraFec: (kind) => session?.cameraFec?.holdForTest(kind),
  leave: () => leaveMeeting(),
  startScreenShare: (synthetic = false) => startScreenShare(synthetic),
  stopScreenShare: () => stopScreenShare(),
  rotateE2eeRatchet: (opts) => rotateE2eeRatchet(opts),
  rotateE2eePassphrase: (pass, opts) => rotateE2eePassphrase(pass, opts),
  setE2eeHideAudioLevel: (hide) => {
    e2eeHideAudioLevel = Boolean(hide);
    if ($("e2eeHideAudioLevel")) $("e2eeHideAudioLevel").checked = e2eeHideAudioLevel;
  },
  snapshot: () => ({
    cameraFec: session?.cameraFec ? {...session.cameraFec.stats} : null,
    slidingFec: session?.slidingFec ? {...session.slidingFec.stats} : null,
    cameraKey: session?.cameraRepair?.selective ? {
      ...session.keyBudget?.stats, ...session.keyFec?.stats, ...session.keyDelivery?.stats,
    } : null,
    cameraRepair: session?.cameraRepair ? {...session.cameraRepair.stats} : null,
    cameraTemporal: session?.cameraTemporal ? {...session.cameraTemporal.stats} : null,
    joined: session !== null,
    publishedMedia: localPublishedStreams.filter(p => p.kind === "audio" || p.kind === "video").map(p => p.name),
    room: currentRoom,
    uid: currentUid,
    transport: transportLabel,
    videoCodec: activeVideoCodec,
    screenActive,
    audioUsingSynthetic,
    e2eeEnabled: activeE2eeCtx !== null,
    e2eeScheme: activeE2eeCtx ? "sframe-rfc9605" : "",
    e2eeCipherSuite: activeE2eeCtx ? activeE2eeCtx.cipherSuiteName : "",
    e2eeFingerprint: activeE2eeCtx ? activeE2eeCtx.fingerprintHex : "",
    e2eeEpoch: activeE2eeCtx ? activeE2eeCtx.epoch : 0,
    e2eeHasPreviousEpoch: activeE2eeCtx ? activeE2eeCtx.hasPreviousEpoch : false,
    e2eeHideAudioLevel,
    remoteParticipants: Array.from(remoteParticipants.keys()),
    remoteScreens: Array.from(remoteScreens.keys()),
    stats: { ...stats },
  }),
};

initLobbyDefaults();
