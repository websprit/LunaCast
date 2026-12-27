// Browser UI controller for the Zero-Server LunaCast Wasm-GC Playground.

import { PlaygroundSandbox } from "./playground_loopback.js";
import { LiveVideoPipeline } from "./playground_video.js";
import {
  DICT,
  createTranslator,
  detectInitialLang,
  readStoredLang,
  renderRichSegments,
  saveStoredLang,
  syncLangQueryParam,
} from "./playground_i18n.js";

const $ = (id) => document.getElementById(id);

const els = {
  btnLangZh: $("btnLangZh"),
  btnLangEn: $("btnLangEn"),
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

let currentLang = detectInitialLang({
  search: window.location.search,
  stored: readStoredLang(),
  browserLang: (navigator.languages && navigator.languages[0]) || navigator.language || "",
});
let t = createTranslator(currentLang);

const eventLines = [];
const wireLines = [];
const packets = [];
let autoTimer = null;
let autoTick = 0;
let videoPipe = null;
let wasmStatus = { state: "loading", ms: 0 };
let logsCleared = false;
let agentTextCustomized = false;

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
  logsCleared = false;
  list.unshift(line);
  if (list.length > limit) list.length = limit;
  const codeEl = codePre.querySelector("code");
  if (codeEl) codeEl.textContent = list.join("\n");
}

function renderWasmStatus() {
  if (wasmStatus.state === "ready") {
    els.wasmStatusPill.textContent = t("wasmReady", { ms: wasmStatus.ms });
    els.wasmStatusPill.className = "pill ok";
  } else if (wasmStatus.state === "failed") {
    els.wasmStatusPill.textContent = t("wasmFailed");
    els.wasmStatusPill.className = "pill danger";
  } else {
    els.wasmStatusPill.textContent = t("wasmLoading");
    els.wasmStatusPill.className = "pill";
  }
}

function renderEmptyLogPlaceholders() {
  if (eventLines.length === 0) {
    const eCode = els.eventLog.querySelector("code");
    if (eCode) eCode.textContent = logsCleared ? t("logsCleared") : t("eventLogInit");
  }
  if (wireLines.length === 0) {
    const wCode = els.wireLog.querySelector("code");
    if (wCode) wCode.textContent = logsCleared ? t("logsCleared") : t("wireLogInit");
  }
}

function renderVideoStats(st) {
  els.videoCodecPill.textContent = t("videoCodecStatus", {
    codec: st.codec,
    running: st.running,
  });
  els.videoCodecPill.className = st.running ? "pill ok" : "pill";
  els.btnVideoToggle.textContent = st.running ? t("btnVideoPause") : t("btnVideoStart");
  els.btnVideoToggle.setAttribute("aria-pressed", String(st.running));
  els.btnWebcamToggle.textContent =
    st.sourceMode === "webcam" ? t("btnWebcamBack") : t("btnWebcamUse");
  els.btnWebcamToggle.setAttribute("aria-pressed", String(st.sourceMode === "webcam"));
  els.pubSourceLabel.textContent =
    st.sourceMode === "webcam" ? t("sourceWebcam") : t("sourceSynthetic");
  els.pubVideoStat.textContent = `640x360 · ${(st.lastFrameBytes / 1024).toFixed(1)} KB (${st.lastIsKeyframe ? "IDR" : "P"})`;
  els.subVideoStat.textContent = `${st.fps} fps · ${st.kbps} kbps · ${st.latencyMs.toFixed(1)} ms`;
  els.videoTelemetryText.textContent =
    st.decodedFrames > 0
      ? t("videoTelemetryActive", {
          frames: st.decodedFrames,
          codec: st.codec,
          e2eeEnabled: sandbox.e2eeEnabled,
        })
      : t("videoTelemetryInit");
}

function applyLanguage(lang, { persist = false, announceChange = false } = {}) {
  currentLang = DICT[lang] ? lang : "en";
  t = createTranslator(currentLang);
  document.documentElement.lang = currentLang;
  document.title = t("pageTitle");

  if (els.btnLangZh) {
    els.btnLangZh.setAttribute("aria-pressed", String(currentLang === "zh-CN"));
  }
  if (els.btnLangEn) {
    els.btnLangEn.setAttribute("aria-pressed", String(currentLang === "en"));
  }

  for (const el of document.querySelectorAll("[data-i18n]")) {
    const key = el.dataset.i18n;
    const val = t(key);
    if (typeof val === "string") el.textContent = val;
  }
  for (const el of document.querySelectorAll("[data-i18n-rich]")) {
    const key = el.dataset.i18nRich;
    const val = t(key);
    if (val !== undefined) renderRichSegments(el, val);
  }
  for (const el of document.querySelectorAll("[data-i18n-aria]")) {
    const key = el.dataset.i18nAria;
    const val = t(key);
    if (typeof val === "string") el.setAttribute("aria-label", val);
  }
  for (const el of document.querySelectorAll("[data-i18n-href]")) {
    const key = el.dataset.i18nHref;
    const val = t(key);
    if (typeof val === "string") el.setAttribute("href", val);
  }

  if (!agentTextCustomized) {
    els.agentText.value = t("agentDefaultText");
  }

  els.btnAutoStream.textContent =
    autoTimer !== null ? t("btnAutoStop") : t("btnAutoStart");

  renderWasmStatus();
  renderEmptyLogPlaceholders();

  if (videoPipe) {
    videoPipe.refreshLanguage(t);
  } else {
    els.videoCodecPill.textContent = t("videoDetecting");
    els.btnVideoToggle.textContent = t("btnVideoStart");
    els.btnWebcamToggle.textContent = t("btnWebcamUse");
    els.pubSourceLabel.textContent = t("sourceSynthetic");
    els.videoTelemetryText.textContent = t("videoTelemetryInit");
  }

  if (sandbox.catalogTracks.length > 0) {
    renderCatalog(sandbox.catalogTracks);
  } else {
    els.catalogTableBody.replaceChildren();
    const tr = document.createElement("tr");
    const td = document.createElement("td");
    td.colSpan = 5;
    td.textContent = t("catalogWaiting");
    tr.appendChild(td);
    els.catalogTableBody.appendChild(tr);
  }

  renderStats();
  drawPipelineFrame();

  if (persist) {
    saveStoredLang(currentLang);
    syncLangQueryParam(currentLang);
  }
  if (announceChange) {
    announce(t("announceLangSwitched"));
  }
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
    {
      x: 24,
      y: 76,
      w: 134,
      h: 128,
      title: t("canvasPublisher"),
      sub: t("canvasWasmClient"),
      accent: "#60a5fa",
    },
    {
      x: 256,
      y: 76,
      w: 128,
      h: 128,
      title: t("canvasRelay"),
      sub: sandbox.e2eeEnabled ? t("canvasZeroKnowledge") : t("canvasAliasRemap"),
      accent: sandbox.e2eeEnabled ? "#4ade80" : "#fbbf24",
    },
    {
      x: 482,
      y: 76,
      w: 134,
      h: 128,
      title: t("canvasSubscriber"),
      sub: t("canvasWasmClient"),
      accent: "#a78bfa",
    },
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
    ctx.font =
      '700 15px ui-sans-serif, system-ui, "PingFang SC", "Microsoft YaHei", sans-serif';
    ctx.textAlign = "center";
    ctx.fillText(n.title, n.x + n.w / 2, n.y + 52);

    ctx.fillStyle = "#9fb3d1";
    ctx.font =
      '500 12px ui-monospace, "PingFang SC", "Microsoft YaHei", monospace';
    ctx.fillText(n.sub, n.x + n.w / 2, n.y + 76);
  }

  // Top telemetry banner inside canvas
  ctx.fillStyle = "#94a3b8";
  ctx.font =
    '600 12px ui-monospace, "PingFang SC", "Microsoft YaHei", monospace';
  ctx.textAlign = "left";
  ctx.fillText(
    t("canvasBanner", {
      bytes: sandbox.stats.wireBytesRelayed,
      e2eeEnabled: sandbox.e2eeEnabled,
      epoch: sandbox.getE2eeState().epoch,
    }),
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

  els.mHandshake.textContent = s.handshakeComplete
    ? t("handshakeEstablished")
    : wasmStatus.state === "loading"
      ? t("handshakeStarting")
      : t("handshakeConnecting");
  els.mVideo.textContent = `${s.videoTx} / ${s.videoRx}`;
  els.mAudio.textContent = `${s.audioTx} / ${s.audioRx}`;
  els.mE2ee.textContent = `${s.e2eeDecrypted} / ${s.tamperRejected + s.replayRejected}`;
  els.mClock.textContent = `${s.lastSlewOffsetUs} us`;
  els.mAborts.textContent = String(s.subgroupsAborted);

  els.e2eeStatusPill.textContent = e2ee.enabled
    ? t("e2eeOn", { epoch: e2ee.epoch, fp: e2ee.fingerprintHex })
    : t("e2eeOff");
  els.e2eeStatusPill.className = e2ee.enabled ? "pill ok" : "pill";

  els.btnToggleE2ee.textContent = e2ee.enabled ? t("btnE2eeDisable") : t("btnE2eeEnable");
  els.btnToggleE2ee.setAttribute("aria-pressed", String(e2ee.enabled));
  const passDraft = els.e2eePassphrase.value.trim();
  els.btnApplyPassphrase.disabled = !e2ee.enabled || !passDraft || passDraft === sandbox.passphrase;
  els.btnRotateEpoch.disabled = !e2ee.enabled;
  els.btnTamper.disabled = !e2ee.enabled;
  els.btnReplay.disabled = !e2ee.enabled;

  els.e2eeSuiteCell.textContent = e2ee.enabled ? e2ee.cipherSuite : t("e2eeSuiteNone");
  els.e2eeEpochCell.textContent = String(e2ee.epoch);
  els.e2eeFpCell.textContent = e2ee.enabled ? e2ee.fingerprintHex : t("e2eeFpDisabled");
  els.e2eeKidCtrCell.textContent =
    s.lastSframeKid !== null ? `0x${s.lastSframeKid.toString(16)} / ${s.lastSframeCtr}` : "-";
  els.e2eeBlockedCell.textContent = `${s.tamperRejected} / ${s.replayRejected}`;

  els.btnCatalogAdd1080p.disabled = sandbox.hasSimulcast1080p;
  els.btnCatalogRemove1080p.disabled = !sandbox.hasSimulcast1080p;
  const gzText = s.catalogGzipSavings
    ? `${s.catalogGzipSavings.raw} B -> ${s.catalogGzipSavings.gzip} B (-${s.catalogGzipSavings.ratio}%)`
    : t("catalogGzipUntested");
  els.catalogStatusNote.textContent = t("catalogStatusNote", {
    deltas: s.catalogDeltasApplied,
    rejects: s.catalogInvalidRejected,
    gzText,
  });

  if (reducedMotion) drawPipelineFrame();
}

function renderCatalog(tracks) {
  els.catalogTableBody.replaceChildren();
  for (const trk of tracks) {
    const tr = document.createElement("tr");
    const cells = [
      `${trk.namespace ? `${trk.namespace}/` : ""}${trk.name}`,
      trk.packaging || "-",
      trk.role || "-",
      trk.codec || trk.eventType || "-",
      trk.encryptionScheme
        ? `${trk.encryptionScheme} (${trk.cipherSuite || ""})`
        : t("catalogCleartext"),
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
      appendLine(eventLines, els.eventLog, t("logConnected"));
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
      appendLine(eventLines, els.eventLog, t("logCatalogUpdated", { count: ev.tracks.length }));
    } else if (ev.type === "CatalogRejected") {
      appendLine(eventLines, els.eventLog, `[WASM MSF REJECTED] ${ev.reason}`);
    } else if (ev.type === "FrameShed") {
      appendLine(
        eventLines,
        els.eventLog,
        t("logFrameShed", { track: ev.track, groupId: ev.groupId }),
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
            : t("logVideoBitstream", {
                bytes: ev.decryptedBytes ? ev.decryptedBytes.byteLength : ev.payload.byteLength,
              });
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
      const tab = tabs.find((tb) => tb.id === tabId);
      if (tab) selectTab(tab, false);
    });
  }
}

function wireControls() {
  if (els.btnLangZh) {
    els.btnLangZh.addEventListener("click", () => {
      if (currentLang !== "zh-CN") {
        applyLanguage("zh-CN", { persist: true, announceChange: true });
      }
    });
  }
  if (els.btnLangEn) {
    els.btnLangEn.addEventListener("click", () => {
      if (currentLang !== "en") {
        applyLanguage("en", { persist: true, announceChange: true });
      }
    });
  }

  els.agentText.addEventListener("input", () => {
    agentTextCustomized = true;
  });

  els.btnVideoToggle.addEventListener("click", () => {
    if (!videoPipe) return;
    if (videoPipe.running) {
      videoPipe.stop();
      announce(t("announceVideoPaused"));
    } else {
      videoPipe.start();
      announce(t("announceVideoStarted"));
    }
  });

  els.btnWebcamToggle.addEventListener("click", async () => {
    if (!videoPipe) return;
    if (videoPipe.sourceMode === "webcam") {
      videoPipe.disableWebcam();
      announce(t("announceWebcamBack"));
      return;
    }
    els.btnWebcamToggle.disabled = true;
    try {
      await videoPipe.enableWebcam();
      announce(t("announceWebcamLive"));
    } catch (err) {
      appendLine(eventLines, els.eventLog, `[WEBCAM] ${String(err.message || err)}`);
      announce(t("announceWebcamUnavailable"));
    } finally {
      els.btnWebcamToggle.disabled = false;
    }
  });

  els.btnVideoForceIdr.addEventListener("click", async () => {
    if (!videoPipe) return;
    await videoPipe.requestKeyframe();
    announce(t("announceForceIdr"));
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
    announce(t("announceSentKeyframe", { groupId: res.groupId }));
  });

  els.btnSendDelta.addEventListener("click", async () => {
    const res = await sandbox.sendVideoFrame({
      isKeyframe: false,
      dropIfDelta: els.chkCongestion.checked,
    });
    spawnPacket(res.dropped ? "SHED P" : "P-FRM", res.dropped ? "#f87171" : "#38bdf8", res.dropped);
    renderStats();
    announce(
      res.dropped
        ? t("announceRelayShed")
        : t("announceSentDelta", { objectId: res.objectId }),
    );
  });

  els.btnAutoStream.addEventListener("click", () => {
    if (autoTimer !== null) {
      clearInterval(autoTimer);
      autoTimer = null;
      els.btnAutoStream.textContent = t("btnAutoStart");
      els.btnAutoStream.setAttribute("aria-pressed", "false");
      announce(t("announceAutoStopped"));
      return;
    }
    els.btnAutoStream.textContent = t("btnAutoStop");
    els.btnAutoStream.setAttribute("aria-pressed", "true");
    announce(t("announceAutoStarted"));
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
    announce(t("announceSentAudio"));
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
          ? t("announceE2eeEnabled", { epoch: st.epoch, fp: st.fingerprintHex })
          : t("announceE2eeDisabled"),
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
      announce(t("announcePassApplied", { epoch: st.epoch, fp: st.fingerprintHex }));
    } finally {
      renderStats();
    }
  });

  els.btnRotateEpoch.addEventListener("click", async () => {
    const st = await sandbox.rotateEpoch();
    if (videoPipe) videoPipe.requestKeyframe();
    spawnPacket(`EPOCH ${st.epoch}`, "#c084fc", false);
    renderStats();
    announce(t("announceEpochRotated", { epoch: st.epoch, fp: st.fingerprintHex }));
  });

  els.btnTamper.addEventListener("click", async () => {
    if (videoPipe && videoPipe.running) {
      await videoPipe.injectTamperNextFrame();
    } else {
      await sandbox.sendVideoFrame({ isKeyframe: false, tamperBit: true });
    }
    spawnPacket("TAMPER!", "#f87171", false);
    renderStats();
    announce(t("announceTamperBlocked"));
  });

  els.btnReplay.addEventListener("click", async () => {
    await sandbox.simulateReplayAttack();
    spawnPacket("REPLAY!", "#fb923c", false);
    renderStats();
    announce(t("announceReplayBlocked"));
  });

  els.btnSendEvent.addEventListener("click", async () => {
    const text = els.agentText.value.trim() || t("agentFallbackText");
    await sandbox.sendEventTimeline({
      role: "assistant",
      text,
      ts_ms: Date.now(),
    });
    spawnPacket("EVENT", "#fbbf24", false);
    renderStats();
    announce(t("announceEventPublished"));
  });

  els.btnBargeIn.addEventListener("click", async () => {
    await sandbox.triggerBargeInReset();
    spawnPacket("RESET 0x10", "#f87171", true);
    renderStats();
    announce(t("announceBargeIn"));
  });

  els.btnCatalogAdd1080p.addEventListener("click", async () => {
    const res = await sandbox.pushCatalogDeltaAddSimulcast();
    spawnPacket("DELTA +1080p", "#a78bfa", false);
    renderStats();
    announce(
      res.added
        ? t("announceCatalogAdded", { count: res.tracks.length })
        : t("announceCatalogAlreadyAdded"),
    );
  });

  els.btnCatalogRemove1080p.addEventListener("click", async () => {
    const res = await sandbox.pushCatalogDeltaRemoveSimulcast();
    spawnPacket("DELTA -1080p", "#fbbf24", false);
    renderStats();
    announce(
      res.removed
        ? t("announceCatalogRemoved", { count: res.tracks.length })
        : t("announceCatalogAlreadyRemoved"),
    );
  });

  els.btnCatalogGzip.addEventListener("click", async () => {
    const res = await sandbox.pushGzipCatalogSnapshot();
    spawnPacket(`GZIP -${res.ratio}%`, "#4ade80", false);
    renderStats();
    announce(t("announceCatalogGzip", { rawBytes: res.rawBytes, gzipBytes: res.gzipBytes }));
  });

  els.btnCatalogInvalid.addEventListener("click", async () => {
    const res = await sandbox.pushMalformedCatalogTest();
    spawnPacket("MSF REJECT", "#f87171", true);
    renderStats();
    announce(
      res.rejected
        ? t("announceCatalogRejected", { count: res.activeTrackCount })
        : t("announceCatalogUnexpected"),
    );
  });

  els.btnClearLogs.addEventListener("click", () => {
    eventLines.length = 0;
    wireLines.length = 0;
    logsCleared = true;
    renderEmptyLogPlaceholders();
  });
}

async function boot() {
  initTabs();
  wireControls();
  applyLanguage(currentLang);
  try {
    const startMs = performance.now();
    await sandbox.init("./lunacast_wasm.wasm");
    const elapsed = Math.round(performance.now() - startMs);
    wasmStatus = { state: "ready", ms: elapsed };
    renderWasmStatus();
    // Send one initial audio frame and boot real WebCodecs live video stage
    await sandbox.sendAudioFrame({ dbov: 18, label: "Welcome-Opus-20ms" });
    spawnPacket("OPUS", "#4ade80", false);

    videoPipe = new LiveVideoPipeline({
      sandbox,
      pubCanvas: els.pubVideoCanvas,
      subCanvas: els.subVideoCanvas,
      getCongestion: () => els.chkCongestion.checked,
      t,
      onStats(st) {
        renderVideoStats(st);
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
    wasmStatus = { state: "failed", ms: 0 };
    renderWasmStatus();
    appendLine(eventLines, els.eventLog, `[ERROR] ${String(err.message || err)}`);
  }
}

boot();
