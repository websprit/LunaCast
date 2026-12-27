// Browser UI controller for the Zero-Server LunaCast Wasm-GC Playground.

import { PlaygroundSandbox } from "./playground_loopback.js";
import { LiveVideoPipeline } from "./playground_video.js";

const $ = (id) => document.getElementById(id);

const els = {
  wasmStatusPill: $("wasmStatusPill"),
  e2eeStatusPill: $("e2eeStatusPill"),
  liveAnnouncer: $("liveAnnouncer"),
  canvas: $("pipelineCanvas"),
  canvasCaption: $("canvasCaption"),
  videoCodecPill: $("videoCodecPill"),
  btnVideoToggle: $("btnVideoToggle"),
  btnWebcamToggle: $("btnWebcamToggle"),
  btnVideoForceIdr: $("btnVideoForceIdr"),
  videoTelemetryText: $("videoTelemetryText"),
  pubVideoCanvas: $("pubVideoCanvas"),
  subVideoCanvas: $("subVideoCanvas"),
  pubSourceLabel: $("pubSourceLabel"),
  pubVideoStat: $("pubVideoStat"),
  subVideoStat: $("subVideoStat"),
  mHandshake: $("mHandshake"),
  mVideo: $("mVideo"),
  mAudio: $("mAudio"),
  mE2ee: $("mE2ee"),
  mClock: $("mClock"),
  mAborts: $("mAborts"),
  btnSendKeyframe: $("btnSendKeyframe"),
  btnSendDelta: $("btnSendDelta"),
  btnAutoStream: $("btnAutoStream"),
  chkCongestion: $("chkCongestion"),
  audioDbov: $("audioDbov"),
  audioDbovVal: $("audioDbovVal"),
  btnSendAudio: $("btnSendAudio"),
  e2eePassphrase: $("e2eePassphrase"),
  btnToggleE2ee: $("btnToggleE2ee"),
  btnApplyPassphrase: $("btnApplyPassphrase"),
  btnRotateEpoch: $("btnRotateEpoch"),
  btnTamper: $("btnTamper"),
  btnReplay: $("btnReplay"),
  e2eeSuiteCell: $("e2eeSuiteCell"),
  e2eeEpochCell: $("e2eeEpochCell"),
  e2eeFpCell: $("e2eeFpCell"),
  e2eeKidCtrCell: $("e2eeKidCtrCell"),
  e2eeBlockedCell: $("e2eeBlockedCell"),
  agentText: $("agentText"),
  btnSendEvent: $("btnSendEvent"),
  btnBargeIn: $("btnBargeIn"),
  btnCatalogAdd1080p: $("btnCatalogAdd1080p"),
  btnCatalogRemove1080p: $("btnCatalogRemove1080p"),
  btnCatalogGzip: $("btnCatalogGzip"),
  btnCatalogInvalid: $("btnCatalogInvalid"),
  catalogStatusNote: $("catalogStatusNote"),
  catalogTableBody: $("catalogTableBody"),
  catalogJson: $("catalogJson"),
  eventLog: $("eventLog"),
  wireLog: $("wireLog"),
  btnClearLogs: $("btnClearLogs"),
};

const eventLines = [];
const wireLines = [];
const packets = [];
let autoTimer = null;
let autoTick = 0;
let videoPipe = null;

const reducedMotionQuery = window.matchMedia("(prefers-reduced-motion: reduce)");
let reducedMotion = reducedMotionQuery.matches;
reducedMotionQuery.addEventListener("change", (ev) => {
  reducedMotion = ev.matches;
});

function announce(msg) {
  els.liveAnnouncer.textContent = "";
  queueMicrotask(() => {
    els.liveAnnouncer.textContent = msg;
  });
}

function appendLine(list, codePre, line, limit = 80) {
  list.unshift(line);
  if (list.length > limit) list.length = limit;
  const codeEl = codePre.querySelector("code");
  if (codeEl) codeEl.textContent = list.join("\n");
}

function spawnPacket(label, color, dropped = false) {
  if (reducedMotion) {
    drawPipelineFrame();
    return;
  }
  packets.push({ label, color, progress: 0, dropped });
  if (packets.length > 14) packets.shift();
}

function drawPipelineFrame() {
  const canvas = els.canvas;
  const ctx = canvas.getContext("2d");
  if (!ctx) return;
  const w = canvas.width;
  const h = canvas.height;

  ctx.clearRect(0, 0, w, h);
  ctx.fillStyle = "#080d18";
  ctx.fillRect(0, 0, w, h);

  // Subtle horizontal link lanes
  ctx.strokeStyle = "#263754";
  ctx.lineWidth = 2;
  ctx.beginPath();
  ctx.moveTo(158, h / 2);
  ctx.lineTo(256, h / 2);
  ctx.moveTo(384, h / 2);
  ctx.lineTo(482, h / 2);
  ctx.stroke();

  const nodes = [
    { x: 24, y: 76, w: 134, h: 128, title: "Publisher", sub: "Wasm-GC Client", accent: "#60a5fa" },
    {
      x: 256,
      y: 76,
      w: 128,
      h: 128,
      title: "MOQT Relay",
      sub: sandbox.e2eeEnabled ? "Zero-Knowledge" : "Alias Remap",
      accent: sandbox.e2eeEnabled ? "#4ade80" : "#fbbf24",
    },
    { x: 482, y: 76, w: 134, h: 128, title: "Subscriber", sub: "Wasm-GC Client", accent: "#a78bfa" },
  ];

  for (const n of nodes) {
    ctx.fillStyle = "#111b2e";
    ctx.strokeStyle = n.accent;
    ctx.lineWidth = 2;
    ctx.beginPath();
    ctx.roundRect(n.x, n.y, n.w, n.h, 12);
    ctx.fill();
    ctx.stroke();

    ctx.fillStyle = "#eef4ff";
    ctx.font = "700 15px ui-sans-serif, system-ui, sans-serif";
    ctx.textAlign = "center";
    ctx.fillText(n.title, n.x + n.w / 2, n.y + 52);

    ctx.fillStyle = "#9fb3d1";
    ctx.font = "500 12px ui-monospace, monospace";
    ctx.fillText(n.sub, n.x + n.w / 2, n.y + 76);
  }

  // Top telemetry banner inside canvas
  ctx.fillStyle = "#94a3b8";
  ctx.font = "600 12px ui-monospace, monospace";
  ctx.textAlign = "left";
  ctx.fillText(
    `MOQT draft-23 · Relayed: ${sandbox.stats.wireBytesRelayed} B · E2EE: ${sandbox.e2eeEnabled ? `ON (epoch ${sandbox.getE2eeState().epoch})` : "OFF"}`,
    24,
    34,
  );

  // Animate flying packets
  for (let i = packets.length - 1; i >= 0; i--) {
    const p = packets[i];
    p.progress += 0.032;
    const maxP = p.dropped ? 0.52 : 1.0;
    if (p.progress >= maxP) {
      packets.splice(i, 1);
      continue;
    }
    const px = 158 + p.progress * (482 - 158);
    const py = h / 2 - 22 + Math.sin(p.progress * Math.PI) * -10;
    ctx.fillStyle = p.color;
    ctx.beginPath();
    ctx.roundRect(px - 34, py - 12, 68, 24, 6);
    ctx.fill();
    ctx.fillStyle = "#08101c";
    ctx.font = "700 11px ui-monospace, monospace";
    ctx.textAlign = "center";
    ctx.fillText(p.label, px, py + 4);
  }
}

function animationLoop() {
  drawPipelineFrame();
  if (!reducedMotion) {
    requestAnimationFrame(animationLoop);
  }
}

function renderStats() {
  const s = sandbox.stats;
  const e2ee = sandbox.getE2eeState();

  els.mHandshake.textContent = s.handshakeComplete ? "Established" : "Connecting";
  els.mVideo.textContent = `${s.videoTx} / ${s.videoRx}`;
  els.mAudio.textContent = `${s.audioTx} / ${s.audioRx}`;
  els.mE2ee.textContent = `${s.e2eeDecrypted} / ${s.tamperRejected + s.replayRejected}`;
  els.mClock.textContent = `${s.lastSlewOffsetUs} us`;
  els.mAborts.textContent = String(s.subgroupsAborted);

  els.e2eeStatusPill.textContent = e2ee.enabled
    ? `E2EE: Epoch ${e2ee.epoch} (${e2ee.fingerprintHex})`
    : "E2EE: Off";
  els.e2eeStatusPill.className = e2ee.enabled ? "pill ok" : "pill";

  els.btnToggleE2ee.textContent = e2ee.enabled ? "Disable SFrame E2EE" : "Enable SFrame E2EE";
  els.btnToggleE2ee.setAttribute("aria-pressed", String(e2ee.enabled));
  const passDraft = els.e2eePassphrase.value.trim();
  els.btnApplyPassphrase.disabled = !e2ee.enabled || !passDraft || passDraft === sandbox.passphrase;
  els.btnRotateEpoch.disabled = !e2ee.enabled;
  els.btnTamper.disabled = !e2ee.enabled;
  els.btnReplay.disabled = !e2ee.enabled;

  els.e2eeSuiteCell.textContent = e2ee.cipherSuite;
  els.e2eeEpochCell.textContent = String(e2ee.epoch);
  els.e2eeFpCell.textContent = e2ee.fingerprintHex;
  els.e2eeKidCtrCell.textContent =
    s.lastSframeKid !== null ? `0x${s.lastSframeKid.toString(16)} / ${s.lastSframeCtr}` : "-";
  els.e2eeBlockedCell.textContent = `${s.tamperRejected} / ${s.replayRejected}`;

  els.btnCatalogAdd1080p.disabled = sandbox.hasSimulcast1080p;
  els.btnCatalogRemove1080p.disabled = !sandbox.hasSimulcast1080p;
  const gzText = s.catalogGzipSavings
    ? `${s.catalogGzipSavings.raw} B -> ${s.catalogGzipSavings.gzip} B (-${s.catalogGzipSavings.ratio}%)`
    : "not tested yet";
  els.catalogStatusNote.textContent =
    `Deltas applied: ${s.catalogDeltasApplied} · Validator rejects: ${s.catalogInvalidRejected} · GZIP: ${gzText}`;

  if (reducedMotion) drawPipelineFrame();
}

function renderCatalog(tracks) {
  els.catalogTableBody.replaceChildren();
  for (const t of tracks) {
    const tr = document.createElement("tr");
    const cells = [
      `${t.namespace ? `${t.namespace}/` : ""}${t.name}`,
      t.packaging || "-",
      t.role || "-",
      t.codec || t.eventType || "-",
      t.encryptionScheme ? `${t.encryptionScheme} (${t.cipherSuite || ""})` : "cleartext",
    ];
    for (const val of cells) {
      const td = document.createElement("td");
      td.textContent = val;
      tr.appendChild(td);
    }
    els.catalogTableBody.appendChild(tr);
  }
  const codeEl = els.catalogJson.querySelector("code");
  if (codeEl) codeEl.textContent = JSON.stringify(tracks, null, 2);
}

const sandbox = new PlaygroundSandbox({
  roomId: "wasm-sandbox",
  publisherUid: "alice",
  onWireFrame(entry) {
    appendLine(
      wireLines,
      els.wireLog,
      `#${String(entry.seq).padStart(3, "0")} [${entry.direction}] ${entry.kind} (${entry.byteLength} B) ${entry.detail}\n     ${entry.hex}`,
    );
  },
  onEvent(ev) {
    if (ev.type === "Connected") {
      appendLine(eventLines, els.eventLog, `[WASM] Connected (MOQT draft-23 SETUP complete)`);
    } else if (ev.type === "PublishAccepted") {
      appendLine(eventLines, els.eventLog, `[WASM] PublishAccepted stream=${ev.streamId}`);
    } else if (ev.type === "SubscribeAccepted") {
      appendLine(
        eventLines,
        els.eventLog,
        `[WASM] SubscribeAccepted stream=${ev.streamId} subAlias=${ev.trackAlias}`,
      );
    } else if (ev.type === "CatalogUpdated") {
      renderCatalog(ev.tracks);
      appendLine(
        eventLines,
        els.eventLog,
        `[WASM] CatalogUpdated (${ev.tracks.length} validated MSF draft-02 tracks)`,
      );
    } else if (ev.type === "CatalogRejected") {
      appendLine(
        eventLines,
        els.eventLog,
        `[WASM MSF REJECTED] ${ev.reason}`,
      );
    } else if (ev.type === "FrameShed") {
      appendLine(
        eventLines,
        els.eventLog,
        `[RELAY] Shed non-keyframe delta on ${ev.track} group=${ev.groupId} (TID>0 congestion guard)`,
      );
    } else if (ev.type === "MediaFrame") {
      if (ev.e2eeError) {
        appendLine(
          eventLines,
          els.eventLog,
          `[E2EE BLOCKED] ${ev.track.name} g=${ev.groupId} o=${ev.objectId}: ${ev.e2eeError}`,
        );
      } else {
        const dbovInfo = ev.audioLevelDbov !== null ? ` dBov=-${ev.audioLevelDbov}` : "";
        const sfInfo = ev.sframeHeader ? ` SFrame(CTR=${ev.sframeHeader.ctr})` : "";
        const sched =
          ev.schedule.kind === "RenderAt"
            ? `RenderAt(+${ev.schedule.delayUs}us)`
            : `DropLate(${ev.schedule.lateByUs}us)`;
        const payloadSummary =
          ev.decryptedText !== null
            ? `"${ev.decryptedText}"`
            : `[Video Bitstream ${ev.decryptedBytes ? ev.decryptedBytes.byteLength : ev.payload.byteLength} B]`;
        appendLine(
          eventLines,
          els.eventLog,
          `[WASM RX] ${ev.track.name} g=${ev.groupId} o=${ev.objectId} kf=${ev.isKeyframe}${dbovInfo}${sfInfo} ${sched} -> ${payloadSummary}`,
        );
      }
    } else if (ev.type === "EventTimelineUpdated") {
      appendLine(
        eventLines,
        els.eventLog,
        `[WASM EVENT] ${ev.track.name} g=${ev.groupId}: ${JSON.stringify(ev.records[0]?.data)}`,
      );
    } else if (ev.type === "SubgroupAborted") {
      appendLine(
        eventLines,
        els.eventLog,
        `[WASM BARGE-IN] SubgroupAborted track=${ev.track.name} g=${ev.groupId} sg=${ev.subgroupId} code=0x${ev.code.toString(16)}`,
      );
    }
    renderStats();
  },
});

// Accessible Tabs (selection follows focus + keyboard navigation + hidden="until-found" sync)
function initTabs() {
  const tabs = Array.from(document.querySelectorAll('[role="tab"]'));
  const panels = Array.from(document.querySelectorAll('[role="tabpanel"]'));

  function selectTab(targetTab, moveFocus = false) {
    for (const tab of tabs) {
      const active = tab === targetTab;
      tab.setAttribute("aria-selected", String(active));
      tab.setAttribute("tabindex", active ? "0" : "-1");
      tab.toggleAttribute("focusgroupstart", active);
    }
    for (const panel of panels) {
      const match = panel.getAttribute("aria-labelledby") === targetTab.id;
      if (match) {
        panel.removeAttribute("hidden");
      } else {
        panel.setAttribute("hidden", "until-found");
      }
    }
    if (moveFocus) {
      targetTab.focus();
    }
  }

  for (const tab of tabs) {
    tab.addEventListener("click", () => selectTab(tab, false));
    tab.addEventListener("keydown", (ev) => {
      const idx = tabs.indexOf(tab);
      let nextIdx = null;
      if (ev.key === "ArrowRight") nextIdx = (idx + 1) % tabs.length;
      else if (ev.key === "ArrowLeft") nextIdx = (idx - 1 + tabs.length) % tabs.length;
      else if (ev.key === "Home") nextIdx = 0;
      else if (ev.key === "End") nextIdx = tabs.length - 1;
      if (nextIdx !== null) {
        ev.preventDefault();
        selectTab(tabs[nextIdx], true);
      }
    });
  }

  for (const panel of panels) {
    panel.addEventListener("beforematch", () => {
      const tabId = panel.getAttribute("aria-labelledby");
      const tab = tabs.find((t) => t.id === tabId);
      if (tab) selectTab(tab, false);
    });
  }
}

function wireControls() {
  els.btnVideoToggle.addEventListener("click", () => {
    if (!videoPipe) return;
    if (videoPipe.running) {
      videoPipe.stop();
      announce("Live video paused");
    } else {
      videoPipe.start();
      announce("Live video started at 15 fps over MoonBit Wasm-GC MOQT");
    }
  });

  els.btnWebcamToggle.addEventListener("click", async () => {
    if (!videoPipe) return;
    if (videoPipe.sourceMode === "webcam") {
      videoPipe.disableWebcam();
      announce("Switched back to synthetic test card video source");
      return;
    }
    els.btnWebcamToggle.disabled = true;
    try {
      await videoPipe.enableWebcam();
      announce("Live webcam streaming through MoonBit Wasm-GC MOQT");
    } catch (err) {
      appendLine(eventLines, els.eventLog, `[WEBCAM] ${String(err.message || err)}`);
      announce("Webcam unavailable; staying on synthetic test card");
    } finally {
      els.btnWebcamToggle.disabled = false;
    }
  });

  els.btnVideoForceIdr.addEventListener("click", async () => {
    if (!videoPipe) return;
    await videoPipe.requestKeyframe();
    announce("Requested immediate WebCodecs IDR keyframe");
  });

  els.chkCongestion.addEventListener("change", () => {
    if (!els.chkCongestion.checked && videoPipe && videoPipe.running) {
      videoPipe.requestKeyframe();
    }
  });

  els.audioDbov.addEventListener("input", () => {
    els.audioDbovVal.textContent = `-${els.audioDbov.value}`;
  });

  els.btnSendKeyframe.addEventListener("click", async () => {
    const res = await sandbox.sendVideoFrame({ isKeyframe: true });
    spawnPacket(sandbox.e2eeEnabled ? "E2EE IDR" : "IDR", "#60a5fa", false);
    renderStats();
    announce(`Sent video keyframe group ${res.groupId}`);
  });

  els.btnSendDelta.addEventListener("click", async () => {
    const res = await sandbox.sendVideoFrame({
      isKeyframe: false,
      dropIfDelta: els.chkCongestion.checked,
    });
    spawnPacket(res.dropped ? "SHED P" : "P-FRM", res.dropped ? "#f87171" : "#38bdf8", res.dropped);
    renderStats();
    announce(res.dropped ? "Relay shed delta frame under congestion" : `Sent video delta object ${res.objectId}`);
  });

  els.btnAutoStream.addEventListener("click", () => {
    if (autoTimer !== null) {
      clearInterval(autoTimer);
      autoTimer = null;
      els.btnAutoStream.textContent = "Start Auto-Stream (2 fps)";
      els.btnAutoStream.setAttribute("aria-pressed", "false");
      announce("Auto-stream stopped");
      return;
    }
    els.btnAutoStream.textContent = "Stop Auto-Stream";
    els.btnAutoStream.setAttribute("aria-pressed", "true");
    announce("Auto-stream started");
    autoTimer = setInterval(async () => {
      const isKf = autoTick % 4 === 0;
      const res = await sandbox.sendVideoFrame({
        isKeyframe: isKf,
        dropIfDelta: els.chkCongestion.checked,
      });
      spawnPacket(
        res.dropped ? "SHED" : isKf ? "IDR" : "DELTA",
        res.dropped ? "#f87171" : isKf ? "#60a5fa" : "#38bdf8",
        res.dropped,
      );
      if (autoTick % 2 === 1) {
        await sandbox.sendAudioFrame({ dbov: Number(els.audioDbov.value) });
        spawnPacket("OPUS", "#4ade80", false);
      }
      autoTick += 1;
      renderStats();
    }, 500);
  });

  els.btnSendAudio.addEventListener("click", async () => {
    await sandbox.sendAudioFrame({ dbov: Number(els.audioDbov.value) });
    spawnPacket(sandbox.e2eeEnabled ? "E2EE AUD" : "OPUS", "#4ade80", false);
    renderStats();
    announce("Sent Opus audio frame");
  });

  els.e2eePassphrase.addEventListener("input", () => {
    renderStats();
  });

  els.btnToggleE2ee.addEventListener("click", async () => {
    const next = !sandbox.e2eeEnabled;
    const pass = els.e2eePassphrase.value.trim() || "luna-demo-sframe-2026";
    els.btnToggleE2ee.disabled = true;
    try {
      const st = await sandbox.setE2eeEnabled(next, pass);
      if (videoPipe) videoPipe.requestKeyframe();
      renderStats();
      announce(
        st.enabled
          ? `RFC 9605 SFrame E2EE enabled at epoch ${st.epoch}, fingerprint ${st.fingerprintHex}`
          : "SFrame E2EE disabled",
      );
    } finally {
      els.btnToggleE2ee.disabled = false;
    }
  });

  els.btnApplyPassphrase.addEventListener("click", async () => {
    const pass = els.e2eePassphrase.value.trim();
    if (!pass) return;
    els.btnApplyPassphrase.disabled = true;
    try {
      const st = await sandbox.rotatePassphrase(pass);
      if (videoPipe) videoPipe.requestKeyframe();
      spawnPacket(`PCS E${st.epoch}`, "#c084fc", false);
      renderStats();
      announce(`Applied new passphrase at epoch ${st.epoch}, fingerprint ${st.fingerprintHex}`);
    } finally {
      renderStats();
    }
  });

  els.btnRotateEpoch.addEventListener("click", async () => {
    const st = await sandbox.rotateEpoch();
    if (videoPipe) videoPipe.requestKeyframe();
    spawnPacket(`EPOCH ${st.epoch}`, "#c084fc", false);
    renderStats();
    announce(`Rotated SFrame keyring to epoch ${st.epoch}, fingerprint ${st.fingerprintHex}`);
  });

  els.btnTamper.addEventListener("click", async () => {
    if (videoPipe && videoPipe.running) {
      await videoPipe.injectTamperNextFrame();
    } else {
      await sandbox.sendVideoFrame({ isKeyframe: false, tamperBit: true });
    }
    spawnPacket("TAMPER!", "#f87171", false);
    renderStats();
    announce("Tampered ciphertext rejected by WebCrypto AES-GCM authentication");
  });

  els.btnReplay.addEventListener("click", async () => {
    await sandbox.simulateReplayAttack();
    spawnPacket("REPLAY!", "#fb923c", false);
    renderStats();
    announce("Replayed SFrame packet rejected by 128-frame anti-replay window");
  });

  els.btnSendEvent.addEventListener("click", async () => {
    const text = els.agentText.value.trim() || "Hello from LunaCast AI Agent";
    await sandbox.sendEventTimeline({
      role: "assistant",
      text,
      ts_ms: Date.now(),
    });
    spawnPacket("EVENT", "#fbbf24", false);
    renderStats();
    announce("Published MSF EventTimeline record");
  });

  els.btnBargeIn.addEventListener("click", async () => {
    await sandbox.triggerBargeInReset();
    spawnPacket("RESET 0x10", "#f87171", true);
    renderStats();
    announce("Triggered AI Barge-In RESET_STREAM; Wasm emitted SubgroupAborted");
  });

  els.btnCatalogAdd1080p.addEventListener("click", async () => {
    const res = await sandbox.pushCatalogDeltaAddSimulcast();
    spawnPacket("DELTA +1080p", "#a78bfa", false);
    renderStats();
    announce(res.added ? `Applied MSF deltaUpdate add: now ${res.tracks.length} tracks` : "Track already present");
  });

  els.btnCatalogRemove1080p.addEventListener("click", async () => {
    const res = await sandbox.pushCatalogDeltaRemoveSimulcast();
    spawnPacket("DELTA -1080p", "#fbbf24", false);
    renderStats();
    announce(res.removed ? `Applied MSF deltaUpdate remove: now ${res.tracks.length} tracks` : "Track already removed");
  });

  els.btnCatalogGzip.addEventListener("click", async () => {
    const res = await sandbox.pushGzipCatalogSnapshot();
    spawnPacket(`GZIP -${res.ratio}%`, "#4ade80", false);
    renderStats();
    announce(`Wasm decompressed GZIP MSF catalog (${res.rawBytes} B to ${res.gzipBytes} B)`);
  });

  els.btnCatalogInvalid.addEventListener("click", async () => {
    const res = await sandbox.pushMalformedCatalogTest();
    spawnPacket("MSF REJECT", "#f87171", true);
    renderStats();
    announce(
      res.rejected
        ? `Strict MSF validator rejected invalid catalog; ${res.activeTrackCount} active tracks preserved`
        : "Unexpected acceptance",
    );
  });

  els.btnClearLogs.addEventListener("click", () => {
    eventLines.length = 0;
    wireLines.length = 0;
    const eCode = els.eventLog.querySelector("code");
    const wCode = els.wireLog.querySelector("code");
    if (eCode) eCode.textContent = "Logs cleared.";
    if (wCode) wCode.textContent = "Logs cleared.";
  });
}

async function boot() {
  initTabs();
  wireControls();
  try {
    const startMs = performance.now();
    await sandbox.init("./lunacast_wasm.wasm");
    const elapsed = Math.round(performance.now() - startMs);
    els.wasmStatusPill.textContent = `Wasm-GC Ready (${elapsed} ms)`;
    els.wasmStatusPill.className = "pill ok";
    // Send one initial audio frame and boot real WebCodecs live video stage
    await sandbox.sendAudioFrame({ dbov: 18, label: "Welcome-Opus-20ms" });
    spawnPacket("OPUS", "#4ade80", false);

    videoPipe = new LiveVideoPipeline({
      sandbox,
      pubCanvas: els.pubVideoCanvas,
      subCanvas: els.subVideoCanvas,
      getCongestion: () => els.chkCongestion.checked,
      onStats(st) {
        els.videoCodecPill.textContent = st.running ? `${st.codec} · Live` : `${st.codec} · Paused`;
        els.videoCodecPill.className = st.running ? "pill ok" : "pill";
        els.btnVideoToggle.textContent = st.running ? "Pause Live Video" : "Start Live Video (15 fps)";
        els.btnVideoToggle.setAttribute("aria-pressed", String(st.running));
        els.btnWebcamToggle.textContent =
          st.sourceMode === "webcam" ? "Use Synthetic Test Card" : "Use Webcam";
        els.btnWebcamToggle.setAttribute("aria-pressed", String(st.sourceMode === "webcam"));
        els.pubSourceLabel.textContent =
          st.sourceMode === "webcam" ? "Live Webcam" : "Synthetic Test Card";
        els.pubVideoStat.textContent = `640x360 · ${(st.lastFrameBytes / 1024).toFixed(1)} KB (${st.lastIsKeyframe ? "IDR" : "P"})`;
        els.subVideoStat.textContent = `${st.fps} fps · ${st.kbps} kbps · ${st.latencyMs.toFixed(1)} ms`;
        els.videoTelemetryText.textContent =
          `Decoded ${st.decodedFrames} real frames via ${st.codec} -> MoonBit Wasm-GC MOQT${sandbox.e2eeEnabled ? " + RFC 9605 SFrame" : ""}`;
        renderStats();
      },
      onPacketVisual(info) {
        spawnPacket(
          info.dropped
            ? "SHED P"
            : info.tampered
              ? "TAMPER!"
              : info.isKeyframe
                ? info.e2ee
                  ? "E2EE IDR"
                  : "H264 IDR"
                : info.e2ee
                  ? "E2EE P"
                  : "P-FRAME",
          info.dropped || info.tampered ? "#f87171" : info.isKeyframe ? "#60a5fa" : "#38bdf8",
          info.dropped,
        );
      },
    });
    await videoPipe.init();
    if (reducedMotion) {
      await videoPipe.captureAndSendOneFrame({ forceKeyframe: true });
    } else {
      videoPipe.start();
    }
    renderStats();
    animationLoop();
  } catch (err) {
    els.wasmStatusPill.textContent = "Wasm-GC Failed";
    els.wasmStatusPill.className = "pill danger";
    appendLine(eventLines, els.eventLog, `[ERROR] ${String(err.message || err)}`);
  }
}

boot();
