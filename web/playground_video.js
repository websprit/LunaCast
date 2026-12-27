// Real-time browser VideoEncoder -> MoonBit Wasm-GC MOQT draft-23 + LOC-05
// -> optional RFC 9605 SFrame E2EE -> VideoDecoder live video pipeline.
// Uses hardware/software WebCodecs (H.264 Annex-B or VP8), with an automatic
// WebP/JPEG blob fallback for browsers without WebCodecs.

const WIDTH = 640;
const HEIGHT = 360;
const TARGET_FPS = 15;
const GOP_FRAMES = 20;

const DEFAULT_STRINGS = {
  videoBlobFallbackLabel: "WebP/JPEG Frame Fallback",
  videoIdleReady: "Ready — starting live MOQT video...",
  videoBannerCongestion: "CONGESTION: SHEDDING P-FRAMES (HOLDING IDR)",
  videoBannerTamper: "SFRAME E2EE BLOCKED CORRUPTED FRAME",
  videoOverlayCleartext: "CLEARTEXT",
  webcamUnavailableErr: "Webcam API (getUserMedia) is unavailable in this browser context",
};

function defaultTranslate(key) {
  return DEFAULT_STRINGS[key] || key;
}

async function detectCodecProfile(t = defaultTranslate) {
  if (typeof VideoEncoder === "function" && typeof VideoDecoder === "function") {
    const candidates = [
      {
        mode: "webcodecs",
        label: "H.264 (avc1.42001e)",
        enc: {
          codec: "avc1.42001e",
          width: WIDTH,
          height: HEIGHT,
          bitrate: 650_000,
          framerate: TARGET_FPS,
          latencyMode: "realtime",
          avc: { format: "annexb" },
        },
        dec: {
          codec: "avc1.42001e",
          codedWidth: WIDTH,
          codedHeight: HEIGHT,
          optimizeForLatency: true,
        },
      },
      {
        mode: "webcodecs",
        label: "VP8 (WebCodecs)",
        enc: {
          codec: "vp8",
          width: WIDTH,
          height: HEIGHT,
          bitrate: 650_000,
          framerate: TARGET_FPS,
          latencyMode: "realtime",
        },
        dec: {
          codec: "vp8",
          codedWidth: WIDTH,
          codedHeight: HEIGHT,
          optimizeForLatency: true,
        },
      },
    ];
    for (const c of candidates) {
      try {
        const es = await VideoEncoder.isConfigSupported(c.enc);
        const ds = await VideoDecoder.isConfigSupported(c.dec);
        if (es.supported && ds.supported) return c;
      } catch {
        // Try next codec
      }
    }
  }
  return { mode: "blob", label: t("videoBlobFallbackLabel") };
}

export class LiveVideoPipeline {
  constructor({
    sandbox,
    pubCanvas,
    subCanvas,
    getCongestion,
    onStats,
    onPacketVisual,
    t = defaultTranslate,
  }) {
    this.sandbox = sandbox;
    this.pubCanvas = pubCanvas;
    this.subCanvas = subCanvas;
    this.pubCtx = pubCanvas.getContext("2d");
    this.subCtx = subCanvas.getContext("2d");
    this.getCongestion = getCongestion;
    this.onStats = onStats;
    this.onPacketVisual = onPacketVisual;
    this.t = t;
    this.isIdle = true;
    this.lastBannerKey = null;

    this.profile = null;
    this.encoder = null;
    this.decoder = null;

    this.running = false;
    this.timer = null;
    this.frameSeq = 0;
    this.forceKeyframeNext = true;
    this.awaitingDecoderKeyframe = true;
    this.pendingTamperNext = false;
    this.processingChunk = Promise.resolve();

    // Optional live webcam source
    this.sourceMode = "synthetic"; // "synthetic" | "webcam"
    this.webcamStream = null;
    this.webcamVideo = null;

    // Rolling metrics
    this.rxTimesMs = [];
    this.txBytesWindow = [];
    this.lastDecodedMeta = {
      codec: "detecting...",
      fps: 0,
      kbps: 0,
      latencyMs: 0,
      lastFrameBytes: 0,
      lastIsKeyframe: true,
      droppedInRow: 0,
      decodedFrames: 0,
    };
    this.sendStartByTs = new Map();
    this.lastLogTick = 0;
  }

  async init() {
    this.profile = await detectCodecProfile(this.t);
    this.lastDecodedMeta.codec = this.profile.label;
    if (this.profile.mode === "webcodecs") {
      this._setupCodecs();
    }
    this._drawSyntheticSource(0);
    this.isIdle = true;
    this._drawSubscriberIdle(this.t("videoIdleReady"));
    return this.profile;
  }

  refreshLanguage(t) {
    this.t = t || defaultTranslate;
    if (this.profile && this.profile.mode === "blob") {
      this.profile.label = this.t("videoBlobFallbackLabel");
      this.lastDecodedMeta.codec = this.profile.label;
    }
    if (this.isIdle) {
      this._drawSubscriberIdle(this.t("videoIdleReady"));
    } else if (!this.running) {
      this._drawSubscriberOverlay(this.lastBannerKey ? this.t(this.lastBannerKey) : "");
    }
    this._emitStats();
  }

  _setupCodecs() {
    this._teardownCodecs();
    this.awaitingDecoderKeyframe = true;
    this.forceKeyframeNext = true;

    this.decoder = new VideoDecoder({
      output: (frame) => {
        const ts = frame.timestamp;
        const t0 = this.sendStartByTs.get(ts);
        if (t0 !== undefined) {
          this.sendStartByTs.delete(ts);
          this.lastDecodedMeta.latencyMs = Math.max(0.1, performance.now() - t0);
        }
        this.isIdle = false;
        this.lastBannerKey = null;
        this.subCtx.drawImage(frame, 0, 0, this.subCanvas.width, this.subCanvas.height);
        this._drawSubscriberOverlay();
        frame.close();

        const now = performance.now();
        this.rxTimesMs.push(now);
        while (this.rxTimesMs.length > 0 && now - this.rxTimesMs[0] > 1500) {
          this.rxTimesMs.shift();
        }
        this.lastDecodedMeta.fps =
          this.rxTimesMs.length >= 2
            ? Math.round(((this.rxTimesMs.length - 1) * 1000) / Math.max(1, now - this.rxTimesMs[0]))
            : this.rxTimesMs.length;
        this.lastDecodedMeta.decodedFrames += 1;
        this._emitStats();
      },
      error: () => {
        // Recover cleanly on next IDR keyframe
        this.awaitingDecoderKeyframe = true;
        this.forceKeyframeNext = true;
      },
    });
    this.decoder.configure(this.profile.dec);

    this.encoder = new VideoEncoder({
      output: (chunk) => {
        const raw = new Uint8Array(chunk.byteLength);
        chunk.copyTo(raw);
        const isKeyframe = chunk.type === "key";
        const tsUs = chunk.timestamp;
        this.processingChunk = this.processingChunk
          .then(() => this._relayAndDecodeChunk(raw, isKeyframe, tsUs))
          .catch(() => {});
      },
      error: () => {
        this.forceKeyframeNext = true;
      },
    });
    this.encoder.configure(this.profile.enc);
  }

  _teardownCodecs() {
    if (this.encoder) {
      try {
        this.encoder.close();
      } catch {
        // ignore
      }
      this.encoder = null;
    }
    if (this.decoder) {
      try {
        this.decoder.close();
      } catch {
        // ignore
      }
      this.decoder = null;
    }
  }

  async _relayAndDecodeChunk(rawBytes, isKeyframe, tsUs) {
    const now = performance.now();
    this.txBytesWindow.push({ t: now, b: rawBytes.byteLength });
    while (this.txBytesWindow.length > 0 && now - this.txBytesWindow[0].t > 1500) {
      this.txBytesWindow.shift();
    }
    const spanMs =
      this.txBytesWindow.length >= 2
        ? Math.max(200, now - this.txBytesWindow[0].t)
        : 1000;
    const sumB = this.txBytesWindow.reduce((acc, x) => acc + x.b, 0);
    this.lastDecodedMeta.kbps = Math.round((sumB * 8) / spanMs);
    this.lastDecodedMeta.lastFrameBytes = rawBytes.byteLength;
    this.lastDecodedMeta.lastIsKeyframe = isKeyframe;

    const tamperBit = this.pendingTamperNext;
    this.pendingTamperNext = false;
    const congestionOn = Boolean(this.getCongestion && this.getCongestion());
    const shouldLog = isKeyframe || tamperBit || now - this.lastLogTick > 900;
    if (shouldLog) this.lastLogTick = now;

    const res = await this.sandbox.sendEncodedVideoChunk({
      bytes: rawBytes,
      isKeyframe,
      timestampUs: tsUs,
      tamperBit,
      dropIfDelta: congestionOn,
      codec: this.profile ? this.profile.label : "video",
      logWire: shouldLog,
    });

    if (this.onPacketVisual && (isKeyframe || res.dropped || tamperBit || this.frameSeq % 3 === 0)) {
      this.onPacketVisual({
        isKeyframe,
        dropped: res.dropped,
        tampered: tamperBit,
        e2ee: this.sandbox.e2eeEnabled,
        bytes: res.wirePayloadBytes,
      });
    }

    if (res.dropped) {
      this.awaitingDecoderKeyframe = true;
      this.lastDecodedMeta.droppedInRow += 1;
      this.lastBannerKey = "videoBannerCongestion";
      this._drawSubscriberOverlay(this.t("videoBannerCongestion"));
      this._emitStats();
      return;
    }
    if (res.e2eeError || !res.decryptedBytes) {
      this.awaitingDecoderKeyframe = true;
      this.forceKeyframeNext = true;
      this.lastBannerKey = "videoBannerTamper";
      this._drawSubscriberOverlay(this.t("videoBannerTamper"));
      this._emitStats();
      return;
    }

    this.lastDecodedMeta.droppedInRow = 0;

    if (this.profile.mode === "webcodecs" && this.decoder && this.decoder.state === "configured") {
      if (this.awaitingDecoderKeyframe && !isKeyframe) {
        this.forceKeyframeNext = true;
        return;
      }
      this.awaitingDecoderKeyframe = false;
      try {
        this.decoder.decode(
          new EncodedVideoChunk({
            type: isKeyframe ? "key" : "delta",
            timestamp: tsUs,
            data: res.decryptedBytes,
          }),
        );
      } catch {
        this.awaitingDecoderKeyframe = true;
        this.forceKeyframeNext = true;
      }
    } else if (this.profile.mode === "blob") {
      await this._decodeBlobFallback(res.decryptedBytes, tsUs);
    }
    this._emitStats();
  }

  async _decodeBlobFallback(bytes, tsUs) {
    try {
      const blob = new Blob([bytes], { type: "image/jpeg" });
      const bmp = await createImageBitmap(blob);
      const t0 = this.sendStartByTs.get(tsUs);
      if (t0 !== undefined) {
        this.sendStartByTs.delete(tsUs);
        this.lastDecodedMeta.latencyMs = Math.max(0.1, performance.now() - t0);
      }
      this.isIdle = false;
      this.lastBannerKey = null;
      this.subCtx.drawImage(bmp, 0, 0, this.subCanvas.width, this.subCanvas.height);
      bmp.close();
      this._drawSubscriberOverlay();
      this.lastDecodedMeta.decodedFrames += 1;
      this.lastDecodedMeta.fps = TARGET_FPS;
    } catch {
      // ignore corrupted blob
    }
  }

  _drawSyntheticSource(seq) {
    const ctx = this.pubCtx;
    const w = this.pubCanvas.width;
    const h = this.pubCanvas.height;
    const t = seq / TARGET_FPS;

    // Deep studio background gradient
    const grad = ctx.createLinearGradient(0, 0, w, h);
    grad.addColorStop(0, "#0b132b");
    grad.addColorStop(0.5, "#1c2541");
    grad.addColorStop(1, "#0f172a");
    ctx.fillStyle = grad;
    ctx.fillRect(0, 0, w, h);

    // Subtle SMPTE color bar strip at top
    const bars = ["#e2e8f0", "#facc15", "#22d3ee", "#4ade80", "#e879f9", "#f87171", "#3b82f6"];
    const bw = w / bars.length;
    for (let i = 0; i < bars.length; i++) {
      ctx.fillStyle = bars[i];
      ctx.fillRect(i * bw, 0, bw + 1, 10);
    }

    // Animated sine wave ribbons (makes motion smoothness & P-frame shedding immediately obvious)
    for (let layer = 0; layer < 3; layer++) {
      ctx.beginPath();
      ctx.lineWidth = 3;
      ctx.strokeStyle = layer === 0 ? "#38bdf8" : layer === 1 ? "#818cf8" : "#34d399";
      for (let x = 0; x <= w; x += 8) {
        const y =
          h * 0.56 +
          Math.sin(x * 0.018 + t * (2.6 + layer * 0.9) + layer * 1.4) * (32 + layer * 12);
        if (x === 0) ctx.moveTo(x, y);
        else ctx.lineTo(x, y);
      }
      ctx.stroke();
    }

    // Smooth bouncing orbital sphere
    const ox = 80 + ((Math.sin(t * 2.1) + 1) * 0.5) * (w - 160);
    const oy = 115 + Math.cos(t * 3.3) * 44;
    const orbGrad = ctx.createRadialGradient(ox - 8, oy - 8, 4, ox, oy, 26);
    orbGrad.addColorStop(0, "#ffffff");
    orbGrad.addColorStop(0.45, "#60a5fa");
    orbGrad.addColorStop(1, "rgba(37, 99, 235, 0)");
    ctx.fillStyle = orbGrad;
    ctx.beginPath();
    ctx.arc(ox, oy, 26, 0, Math.PI * 2);
    ctx.fill();

    // Live ticking clock & frame counter HUD
    const d = new Date();
    const clockStr =
      `${String(d.getHours()).padStart(2, "0")}:` +
      `${String(d.getMinutes()).padStart(2, "0")}:` +
      `${String(d.getSeconds()).padStart(2, "0")}.` +
      `${String(d.getMilliseconds()).padStart(3, "0")}`;

    ctx.fillStyle = "rgba(7, 11, 20, 0.72)";
    ctx.fillRect(16, 22, 315, 64);
    ctx.fillStyle = "#f8fafc";
    ctx.font = "700 22px ui-monospace, SFMono-Regular, Menlo, monospace";
    ctx.fillText(`LIVE ${clockStr}`, 28, 52);
    ctx.fillStyle = "#93c5fd";
    ctx.font = "600 13px ui-monospace, SFMono-Regular, Menlo, monospace";
    ctx.fillText(`FRAME #${String(seq).padStart(4, "0")} · 640x360 · ${TARGET_FPS} fps`, 28, 74);

    // Pulsing LIVE dot
    ctx.fillStyle = seq % 14 < 7 ? "#ef4444" : "#991b1b";
    ctx.beginPath();
    ctx.arc(w - 28, 36, 7, 0, Math.PI * 2);
    ctx.fill();
    ctx.fillStyle = "#e2e8f0";
    ctx.font = "700 12px ui-monospace, monospace";
    ctx.fillText("SRC", w - 66, 40);
  }

  _drawSubscriberIdle(text) {
    const ctx = this.subCtx;
    ctx.fillStyle = "#080d18";
    ctx.fillRect(0, 0, this.subCanvas.width, this.subCanvas.height);
    ctx.fillStyle = "#94a3b8";
    ctx.font = "600 15px ui-sans-serif, system-ui, sans-serif";
    ctx.textAlign = "center";
    ctx.fillText(text, this.subCanvas.width / 2, this.subCanvas.height / 2);
    ctx.textAlign = "left";
  }

  _drawSubscriberOverlay(bannerText = "") {
    const ctx = this.subCtx;
    const w = this.subCanvas.width;
    const h = this.subCanvas.height;

    // Bottom status bar painted onto decoded output (opaque so language refresh never ghosts)
    ctx.fillStyle = "#060a13";
    ctx.fillRect(0, h - 32, w, 32);
    ctx.fillStyle = "#e2e8f0";
    ctx.font = '600 12px ui-monospace, SFMono-Regular, Menlo, "PingFang SC", "Microsoft YaHei", monospace';
    const lockTag = this.sandbox.e2eeEnabled
      ? `SFRAME E${this.sandbox.getE2eeState().epoch}`
      : this.t("videoOverlayCleartext");
    const kindTag = this.lastDecodedMeta.lastIsKeyframe ? "IDR" : "P";
    ctx.fillText(
      `RX ${this.lastDecodedMeta.codec} · ${kindTag} ${(this.lastDecodedMeta.lastFrameBytes / 1024).toFixed(1)} KB · ${this.lastDecodedMeta.kbps} kbps · ${this.lastDecodedMeta.latencyMs.toFixed(1)} ms · ${lockTag}`,
      12,
      h - 11,
    );

    if (bannerText) {
      ctx.fillStyle = "#b91c1c";
      ctx.fillRect(0, 10, w, 28);
      ctx.fillStyle = "#ffffff";
      ctx.font = '700 12px ui-monospace, "PingFang SC", "Microsoft YaHei", monospace';
      ctx.fillText(bannerText, 14, 29);
    }
  }

  _emitStats() {
    if (this.onStats) this.onStats({ ...this.lastDecodedMeta, running: this.running, sourceMode: this.sourceMode });
  }

  async captureAndSendOneFrame({ forceKeyframe = false } = {}) {
    if (!this.profile) await this.init();
    this.frameSeq += 1;

    if (this.sourceMode === "webcam" && this.webcamVideo && this.webcamVideo.readyState >= 2) {
      this.pubCtx.drawImage(this.webcamVideo, 0, 0, this.pubCanvas.width, this.pubCanvas.height);
    } else {
      this._drawSyntheticSource(this.frameSeq);
    }

    const wantKeyframe =
      forceKeyframe || this.forceKeyframeNext || this.frameSeq % GOP_FRAMES === 1;
    this.forceKeyframeNext = false;

    const tsUs = Math.round(performance.now() * 1000);
    this.sendStartByTs.set(tsUs, performance.now());
    if (this.sendStartByTs.size > 40) {
      const oldest = this.sendStartByTs.keys().next().value;
      this.sendStartByTs.delete(oldest);
    }

    if (this.profile.mode === "webcodecs" && this.encoder && this.encoder.state === "configured") {
      // Backpressure guard: skip if encoder queue is deep
      if (this.encoder.encodeQueueSize > 3) return;
      const vf = new VideoFrame(this.pubCanvas, { timestamp: tsUs });
      try {
        this.encoder.encode(vf, { keyFrame: wantKeyframe });
      } finally {
        vf.close();
      }
    } else {
      const blob = await new Promise((resolve) =>
        this.pubCanvas.toBlob(resolve, "image/jpeg", 0.72),
      );
      if (blob) {
        const bytes = new Uint8Array(await blob.arrayBuffer());
        await this._relayAndDecodeChunk(bytes, true, tsUs);
      }
    }
  }

  start() {
    if (this.running) return;
    this.running = true;
    this.forceKeyframeNext = true;
    const intervalMs = Math.round(1000 / TARGET_FPS);
    this.captureAndSendOneFrame({ forceKeyframe: true });
    this.timer = setInterval(() => {
      if (!this.running) return;
      this.captureAndSendOneFrame();
    }, intervalMs);
    this._emitStats();
  }

  stop() {
    this.running = false;
    if (this.timer !== null) {
      clearInterval(this.timer);
      this.timer = null;
    }
    this._emitStats();
  }

  requestKeyframe() {
    this.forceKeyframeNext = true;
    if (!this.running) {
      return this.captureAndSendOneFrame({ forceKeyframe: true });
    }
    return Promise.resolve();
  }

  injectTamperNextFrame() {
    this.pendingTamperNext = true;
    if (!this.running) {
      return this.captureAndSendOneFrame({ forceKeyframe: false });
    }
    return Promise.resolve();
  }

  async enableWebcam() {
    if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) {
      throw new Error(this.t("webcamUnavailableErr"));
    }
    const stream = await navigator.mediaDevices.getUserMedia({
      video: { width: { ideal: WIDTH }, height: { ideal: HEIGHT }, frameRate: { ideal: TARGET_FPS } },
      audio: false,
    });
    const vid = document.createElement("video");
    vid.muted = true;
    vid.playsInline = true;
    vid.srcObject = stream;
    await vid.play();
    this.webcamStream = stream;
    this.webcamVideo = vid;
    this.sourceMode = "webcam";
    this.forceKeyframeNext = true;
    if (!this.running) this.start();
    this._emitStats();
  }

  disableWebcam() {
    if (this.webcamStream) {
      for (const tr of this.webcamStream.getTracks()) tr.stop();
      this.webcamStream = null;
    }
    this.webcamVideo = null;
    this.sourceMode = "synthetic";
    this.forceKeyframeNext = true;
    this._emitStats();
  }

  close() {
    this.stop();
    this.disableWebcam();
    this._teardownCodecs();
  }
}
