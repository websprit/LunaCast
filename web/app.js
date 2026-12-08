import { LunaCastSession } from "./lunacast_client.js";

const $ = (id) => document.getElementById(id);
const logEl = $("log");
let activeSession = null;
let localStream = null;
let synthTimer = null;
let encoders = [];
// Per-remote-track isolated WebCodecs VideoDecoders so concurrent publishers never corrupt each other!
const remoteDecoders = new Map();
let rxFrames = 0;
const subscribedTrackKeys = new Set();
const subscribedAltGroups = new Set();

// Populate fields from URL parameters (`?wt=...&admin=...&room=...&uid=...&pub=...#jwt=...`).
(function initFromQuery() {
  const q = new URLSearchParams(location.search);
  const h = new URLSearchParams(location.hash.replace(/^#/, ""));
  if (q.get("wt")) $("wtUrl").value = q.get("wt");
  if (q.get("admin")) $("adminUrl").value = q.get("admin");
  if (q.get("mode")) $("transportMode").value = q.get("mode");
  if (q.get("pub")) $("publishMode").value = q.get("pub");
  if (q.get("room")) $("roomId").value = q.get("room");
  if (q.get("uid")) $("uid").value = q.get("uid");
  const incomingJwt = h.get("jwt") || q.get("jwt") || "";
  if (incomingJwt) {
    $("jwt").value = incomingJwt;
    // Strip JWT from both query and hash in the browser address bar / history immediately after reading.
    try {
      const cleanUrl = new URL(location.href);
      cleanUrl.searchParams.delete("jwt");
      h.delete("jwt");
      const nextHash = h.toString();
      history.replaceState(
        null,
        "",
        cleanUrl.pathname + cleanUrl.search + (nextHash ? `#${nextHash}` : ""),
      );
    } catch {}
  }
})();

function log(msg) {
  const ts = new Date().toISOString().slice(11, 23);
  logEl.textContent = `[${ts}] ${msg}\n` + logEl.textContent.slice(0, 6000);
}

function setStatus(text, ok = false) {
  const b = $("statusBadge");
  b.textContent = text;
  b.className = ok ? "badge ok" : "badge";
}

function cleanupMediaAndSession() {
  subscribedTrackKeys.clear();
  subscribedAltGroups.clear();
  if (synthTimer) {
    clearInterval(synthTimer);
    synthTimer = null;
  }
  if (activeSession) {
    activeSession.close();
    activeSession = null;
  }
  if (localStream) {
    localStream.getTracks().forEach((t) => t.stop());
    localStream = null;
  }
  if ($("localVideo")) {
    $("localVideo").srcObject = null;
  }
  for (const item of encoders) {
    try {
      if (item && item.enc && item.enc.state !== "closed") item.enc.close();
    } catch {}
  }
  encoders = [];
  for (const entry of remoteDecoders.values()) {
    try {
      if (entry.decoder && entry.decoder.state !== "closed") entry.decoder.close();
    } catch {}
    if (entry.dynamicEl && entry.dynamicEl.parentNode) {
      entry.dynamicEl.parentNode.removeChild(entry.dynamicEl);
    }
  }
  remoteDecoders.clear();
  if ($("remotePlaceholder")) {
    $("remotePlaceholder").style.display = "";
  }
}

function createConfiguredDecoder(entry, trackKey) {
  if (entry.decoder && entry.decoder.state !== "closed") {
    try {
      entry.decoder.close();
    } catch {}
  }
  const dec = new VideoDecoder({
    output: (frame) => {
      try {
        const dispW = frame.displayWidth || frame.codedWidth;
        const dispH = frame.displayHeight || frame.codedHeight;
        if ($("mRes")) {
          $("mRes").textContent = `${dispW}x${dispH}`;
        }
        if (entry.canvas.width !== dispW || entry.canvas.height !== dispH) {
          entry.canvas.width = dispW;
          entry.canvas.height = dispH;
        }
        entry.canvas.classList.toggle("portrait", dispH > dispW);
        entry.ctx.drawImage(frame, 0, 0, entry.canvas.width, entry.canvas.height);
      } finally {
        frame.close();
      }
    },
    error: (e) => {
      log(`VideoDecoder (${trackKey}) error: ${e.message}; awaiting next keyframe to recover`);
      try {
        if (dec.state !== "closed") dec.close();
      } catch {}
      if (remoteDecoders.get(trackKey) === entry && entry.decoder === dec) {
        entry.needsRebuild = true;
        entry.awaitingKeyframe = true;
      }
    },
  });
  // Annex-B H.264 carries inline SPS/PPS on every IDR keyframe so cross-track Simulcast switches
  // (e.g. 640x360 <-> 320x180) decode seamlessly without out-of-band reconfiguration!
  dec.configure({ codec: "avc1.42001f" });
  entry.decoder = dec;
  entry.needsRebuild = false;
  entry.awaitingKeyframe = true;
  return dec;
}

function getOrCreateRemoteDecoder(trackKey) {
  let entry = remoteDecoders.get(trackKey);
  if (entry) return entry;
  if (typeof VideoDecoder === "undefined") {
    log("WebCodecs VideoDecoder unavailable in this browser");
    return null;
  }
  let canvas = $("remoteCanvas");
  let dynamicEl = null;
  if (remoteDecoders.size === 0 && canvas) {
    const lbl = $("remotePlaceholder")?.querySelector(".stage-label, label");
    if (lbl) lbl.textContent = `Remote: ${trackKey}`;
  } else {
    const wrap = document.createElement("div");
    const lbl = document.createElement("p");
    lbl.className = "stage-label";
    lbl.textContent = `Remote: ${trackKey}`;
    canvas = document.createElement("canvas");
    canvas.width = 640;
    canvas.height = 360;
    wrap.appendChild(lbl);
    wrap.appendChild(canvas);
    $("remoteStage")?.appendChild(wrap);
    dynamicEl = wrap;
  }
  const ctx = canvas.getContext("2d");
  entry = {
    decoder: null,
    canvas,
    ctx,
    dynamicEl,
    awaitingKeyframe: true,
    needsRebuild: true,
  };
  createConfiguredDecoder(entry, trackKey);
  remoteDecoders.set(trackKey, entry);
  return entry;
}

function createSyntheticVideoStream(uid) {
  const c = document.createElement("canvas");
  c.width = 640;
  c.height = 360;
  const ctx = c.getContext("2d");
  let tick = 0;
  synthTimer = setInterval(() => {
    tick += 1;
    const hue = (tick * 4) % 360;
    ctx.fillStyle = "#0f172a";
    ctx.fillRect(0, 0, c.width, c.height);
    ctx.fillStyle = `hsl(${hue}, 75%, 55%)`;
    const barX = (tick * 8) % (c.width - 120);
    ctx.fillRect(barX, 60, 120, 180);
    ctx.fillStyle = "#f8fafc";
    ctx.font = "bold 28px ui-monospace, monospace";
    ctx.fillText(`LunaCast · ${uid}`, 28, 44);
    ctx.font = "20px ui-monospace, monospace";
    ctx.fillText(`frame #${tick} · ${new Date().toISOString().slice(11, 23)}`, 28, 326);
  }, 1000 / 24);
  return c.captureStream(24);
}

function openRenditionEncoder(session, alias, width, height, bitrate, label) {
  let groupId = 1n;
  let objId = 0n;
  const enc = new VideoEncoder({
    output: (chunk) => {
      if (activeSession !== session) return;
      const isKf = chunk.type === "key";
      if (isKf) {
        groupId += 1n;
        objId = 0n;
      } else {
        objId += 1n;
      }
      const data = new Uint8Array(chunk.byteLength);
      chunk.copyTo(data);
      session
        .publishLocFrame({
          trackAlias: alias,
          groupId,
          objectId: objId,
          payload: data,
          timestampUs: BigInt(Math.max(0, Math.floor(chunk.timestamp))),
          isKeyframe: isKf,
          endOfGroup: false,
          priority: isKf ? 0x20 : 0x80,
        })
        .catch(() => {});
    },
    error: (e) => log(`VideoEncoder (${label}) error: ${e.message}`),
  });
  enc.configure({
    codec: "avc1.42001f",
    width,
    height,
    bitrate,
    framerate: 24,
    avc: { format: "annexb" },
  });
  return enc;
}

async function acquireSourceStream(uid) {
  if (navigator.mediaDevices && navigator.mediaDevices.getUserMedia) {
    try {
      return await navigator.mediaDevices.getUserMedia({
        video: { width: 640, height: 360 },
        audio: false,
      });
    } catch (e) {
      log(`Camera unavailable (${e.message}); falling back to synthetic 24fps canvas source`);
    }
  }
  return createSyntheticVideoStream(uid);
}

async function startLocalPublish(session, roomId, uid, pubMode) {
  if (pubMode === "recvonly") {
    log("Joined in receive-only subscriber mode");
    return;
  }
  if (typeof VideoEncoder === "undefined") {
    log("WebCodecs VideoEncoder unavailable; staying in receive-only mode");
    return;
  }
  localStream = await acquireSourceStream(uid);
  $("localVideo").srcObject = localStream;

  const renditions =
    pubMode === "simulcast"
      ? [
          { name: "video-180p", alias: 0n, w: 320, h: 180, bps: 180_000 },
          { name: "video-360p", alias: 1n, w: 640, h: 360, bps: 650_000 },
        ]
      : [{ name: "video", alias: 0n, w: 640, h: 360, bps: 750_000 }];

  for (const r of renditions) {
    const pubSid = await session.publishTrack(["room", roomId, uid], r.name, r.alias);
    subscribedTrackKeys.add(`room/${roomId}/${uid}/${r.name}`);
    encoders.push({
      ...r,
      encW: r.w,
      encH: r.h,
      streamId: pubSid,
      dynacastPaused: false,
      needsKeyframe: true,
      enc: openRenditionEncoder(session, r.alias, r.w, r.h, r.bps, r.name),
    });
  }

  // Feed captured frames into all active rendition encoders (synchronized IDR every 36 frames = 1.5s).
  let orientCanvas = null;
  let orientCtx = null;
  const localVidEl = $("localVideo");
  const track = localStream.getVideoTracks()[0];
  if (typeof MediaStreamTrackProcessor !== "undefined") {
    const processor = new MediaStreamTrackProcessor({ track });
    const reader = processor.readable.getReader();
    let frameCount = 0;
    (async () => {
      try {
        while (activeSession === session) {
          const { value: rawFrame, done } = await reader.read();
          if (done || !rawFrame) break;
          let frame = rawFrame;
          let owned = false;
          try {
            const rot = (((rawFrame.rotation || 0) % 360) + 360) % 360;
            const flip = Boolean(rawFrame.flip);
            const rawW = rawFrame.displayWidth || rawFrame.codedWidth || 0;
            const rawH = rawFrame.displayHeight || rawFrame.codedHeight || 0;
            const vidReady = Boolean(
              localVidEl &&
              localVidEl.readyState >= 2 &&
              localVidEl.videoWidth > 0 &&
              localVidEl.videoHeight > 0,
            );
            const orientDiffers =
              vidReady &&
              rawW > 0 &&
              rawH > 0 &&
              (localVidEl.videoWidth > localVidEl.videoHeight) !== (rawW > rawH);
            if ((rot !== 0 || flip || orientDiffers) && vidReady) {
              const w = localVidEl.videoWidth;
              const h = localVidEl.videoHeight;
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
              orientCtx.drawImage(localVidEl, 0, 0, w, h);
              frame = new VideoFrame(orientCanvas, { timestamp: rawFrame.timestamp });
              owned = true;
            }
            const fw = frame.displayWidth || frame.codedWidth || 0;
            const fh = frame.displayHeight || frame.codedHeight || 0;
            const isPortrait = fh > fw && fw > 0;
            if (localVidEl) localVidEl.classList.toggle("portrait", isPortrait);
            const periodicKf = frameCount % 36 === 0;
            for (const item of encoders) {
              const targetW = isPortrait ? item.h : item.w;
              const targetH = isPortrait ? item.w : item.h;
              if (item.encW !== targetW || item.encH !== targetH) {
                try {
                  if (item.enc && item.enc.state !== "closed") item.enc.close();
                } catch {}
                item.encW = targetW;
                item.encH = targetH;
                item.needsKeyframe = true;
                item.enc = openRenditionEncoder(
                  session,
                  item.alias,
                  targetW,
                  targetH,
                  item.bps,
                  item.name,
                );
              }
              if (!item.dynacastPaused && item.enc.state === "configured") {
                const forceKf = periodicKf || item.needsKeyframe;
                item.needsKeyframe = false;
                item.enc.encode(frame, { keyFrame: forceKf });
              }
            }
            frameCount += 1;
          } finally {
            if (owned) frame.close();
            rawFrame.close();
          }
        }
      } catch {}
    })();
  } else {
    log("MediaStreamTrackProcessor unavailable in this browser; local video capture disabled");
  }
  log(
    `Publishing ${renditions.map((r) => r.name).join(" + ")} under room/${roomId}/${uid}`,
  );
}

function handleCatalogTracks(session, selfNs, tracks) {
  if ($("mTracks")) $("mTracks").textContent = String(tracks.length);
  // Group remote tracks by `(namespace, altGroup)` so we subscribe ONCE per Simulcast ladder
  // (preferring the highest-bitrate rendition; server SFU handles seamless BWE down/up-switching!).
  const bestByAltGroup = new Map();
  const standalone = [];
  for (const tr of tracks) {
    if (!tr || !tr.namespace || !tr.name || tr.namespace === selfNs) continue;
    if (tr.altGroup !== undefined && tr.altGroup !== null) {
      const gk = `${tr.namespace}#alt${tr.altGroup}`;
      const prev = bestByAltGroup.get(gk);
      if (!prev || (Number(tr.bitrate) || 0) >= (Number(prev.bitrate) || 0)) {
        bestByAltGroup.set(gk, tr);
      }
    } else {
      standalone.push(tr);
    }
  }
  for (const [gk, tr] of bestByAltGroup.entries()) {
    if (!subscribedAltGroups.has(gk)) {
      subscribedAltGroups.add(gk);
      const nsParts = tr.namespace.split("/").filter(Boolean);
      log(`Subscribing Simulcast ladder ${gk} -> initial ${tr.name}`);
      session.subscribeTrack(nsParts, tr.name, { rendezvousMs: 5000 }).catch(() => {});
    }
  }
  for (const tr of standalone) {
    const key = `${tr.namespace}/${tr.name}`;
    if (!subscribedTrackKeys.has(key)) {
      subscribedTrackKeys.add(key);
      const nsParts = tr.namespace.split("/").filter(Boolean);
      session.subscribeTrack(nsParts, tr.name, { rendezvousMs: 5000 }).catch(() => {});
    }
  }
}

async function connectDemoRoom() {
  const mode = $("transportMode").value;
  const pubMode = $("publishMode").value;
  const wtUrl = $("wtUrl").value.trim();
  const adminUrl = $("adminUrl").value.trim();
  const roomId = $("roomId").value.trim() || "demo";
  const uid = $("uid").value.trim() || "alice";
  const jwt = $("jwt").value.trim();

  cleanupMediaAndSession();
  rxFrames = 0;
  $("mFrames").textContent = "0";
  if ($("mRes")) $("mRes").textContent = "-";
  if ($("mTracks")) $("mTracks").textContent = "0";

  try {
    const selfNs = `room/${roomId}/${uid}`;
    const session = new LunaCastSession({
      wasmUrl: "./lunacast_wasm.wasm",
      authJwt: jwt,
      targetBufferMs: 60,
      onEvent: (ev) => {
        if (ev.type === "Connected") {
          log("Wasm-GC MOQT SETUP complete (draft-23)");
        } else if (ev.type === "PublishAccepted") {
          log(`PUBLISH accepted (sid=${ev.streamId})`);
        } else if (ev.type === "SubscribeAccepted") {
          log(`SUBSCRIBE accepted (sid=${ev.streamId}, alias=${ev.trackAlias})`);
        } else if (ev.type === "RequestRejected") {
          log(`Request rejected (sid=${ev.streamId}, code=${ev.code}): ${ev.reason}`);
        } else if (ev.type === "CatalogUpdated") {
          log(
            `MSF Catalog (${ev.tracks.length} tracks): ${ev.tracks.map((t) => `${t.namespace}/${t.name}`).join(", ")}`,
          );
          handleCatalogTracks(session, selfNs, ev.tracks);
        } else if (ev.type === "PublisherUpdateRequested") {
          for (const item of encoders) {
            if (item.streamId === ev.streamId) {
              if (ev.paused !== null) item.dynacastPaused = ev.paused;
              if (ev.requestKeyframe || ev.paused === false) item.needsKeyframe = true;
            }
          }
        } else if (ev.type === "Goaway") {
          log(`GOAWAY received -> migrate to ${ev.newSessionUri} (timeout=${ev.timeoutMs}ms)`);
        } else if (ev.type === "MediaFrame") {
          rxFrames += 1;
          $("mFrames").textContent = String(rxFrames);
          const offMs = Number(session.clockOffsetUs()) / 1000;
          $("mSlew").textContent = `${offMs.toFixed(1)} ms`;
          if (ev.schedule.kind === "DropLate") {
            return;
          }
          if (ev.payload.length > 0) {
            const tk = ev.track
              ? `${(ev.track.namespace || []).join("/")}/${ev.track.name || "video"}`
              : "default";
            const slot = getOrCreateRemoteDecoder(tk);
            if (slot) {
              // Gate initial decode and post-error recovery strictly on an IDR keyframe so
              // WebCodecs VideoDecoder never receives a leading delta chunk and enters `closed`.
              if (slot.awaitingKeyframe) {
                if (!ev.isKeyframe) {
                  return;
                }
                if (
                  slot.needsRebuild ||
                  !slot.decoder ||
                  slot.decoder.state === "closed"
                ) {
                  createConfiguredDecoder(slot, tk);
                }
                slot.awaitingKeyframe = false;
              }
              if (slot.decoder && slot.decoder.state === "configured") {
                try {
                  slot.decoder.decode(
                    new EncodedVideoChunk({
                      type: ev.isKeyframe ? "key" : "delta",
                      timestamp: Number(ev.timestampUs),
                      data: ev.payload,
                    }),
                  );
                } catch (e) {
                  log(`VideoDecoder (${tk}) decode threw: ${e.message}; awaiting next keyframe`);
                  try {
                    if (slot.decoder.state !== "closed") slot.decoder.close();
                  } catch {}
                  slot.needsRebuild = true;
                  slot.awaitingKeyframe = true;
                }
              }
            }
          }
        }
      },
    });

    const info = await session.connect({ mode, wtUrl, adminUrl });
    activeSession = session;
    $("mEngine").textContent = "Wasm-GC";
    $("mTransport").textContent =
      info.transport === "webtransport" ? "WebTransport" : "WS QMUX-v1";
    setStatus(`${$("mTransport").textContent} (${info.protocol})`, true);
    log(`Connected via ${info.transport} (${info.protocol}) using lunacast_wasm.wasm`);

    await session.subscribeRoomCatalog(roomId);
    await startLocalPublish(session, roomId, uid, pubMode);
  } catch (e) {
    cleanupMediaAndSession();
    setStatus("Error", false);
    log(`Connect error: ${e.message}`);
  }
}

$("connectForm").addEventListener("submit", (e) => {
  e.preventDefault();
  connectDemoRoom();
});

$("btnDisconnect").addEventListener("click", () => {
  cleanupMediaAndSession();
  setStatus("Disconnected", false);
  $("mTransport").textContent = "-";
  $("mEngine").textContent = "-";
  if ($("mRes")) $("mRes").textContent = "-";
  log("Disconnected");
});
