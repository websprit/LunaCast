import { LunaCastSession } from "./lunacast_client.js";

const $ = (id) => document.getElementById(id);
const logEl = $("log");
let activeSession = null;
let localStream = null;
let encoder = null;
let decoder = null;
let rxFrames = 0;
const subscribedTrackKeys = new Set();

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
  if (encoder) {
    try {
      if (encoder.state !== "closed") encoder.close();
    } catch {}
    encoder = null;
  }
  if (decoder) {
    try {
      if (decoder.state !== "closed") decoder.close();
    } catch {}
    decoder = null;
  }
}

function initRemoteDecoder() {
  if (typeof VideoDecoder === "undefined") {
    log("WebCodecs VideoDecoder unavailable in this browser");
    return null;
  }
  const ctx = $("remoteCanvas").getContext("2d");
  const dec = new VideoDecoder({
    output: (frame) => {
      ctx.drawImage(frame, 0, 0, $("remoteCanvas").width, $("remoteCanvas").height);
      frame.close();
    },
    error: (e) => log(`VideoDecoder error: ${e.message}`),
  });
  // Annex-B H.264 stream carries inline SPS/PPS on IDR keyframes without out-of-band description.
  dec.configure({ codec: "avc1.42001f" });
  return dec;
}

async function startLocalPublish(session, roomId, uid) {
  if (!navigator.mediaDevices || typeof VideoEncoder === "undefined") {
    log("Camera or WebCodecs VideoEncoder unavailable; staying in receive-only mode");
    return;
  }
  try {
    localStream = await navigator.mediaDevices.getUserMedia({
      video: { width: 640, height: 360 },
      audio: false,
    });
    $("localVideo").srcObject = localStream;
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
            trackAlias: 0n,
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
      error: (e) => log(`VideoEncoder error: ${e.message}`),
    });
    // Explicitly configure Annex-B output so keyframes carry inline SPS/PPS matching VideoDecoder!
    enc.configure({
      codec: "avc1.42001f",
      width: 640,
      height: 360,
      bitrate: 800_000,
      framerate: 24,
      avc: { format: "annexb" },
    });
    encoder = enc;
    const track = localStream.getVideoTracks()[0];
    const processor = new MediaStreamTrackProcessor({ track });
    const reader = processor.readable.getReader();
    let frameCount = 0;
    (async () => {
      try {
        while (activeSession === session) {
          const { value: frame, done } = await reader.read();
          if (done || !frame) break;
          if (activeSession !== session || !encoder || encoder.state !== "configured") {
            frame.close();
            break;
          }
          encoder.encode(frame, { keyFrame: frameCount % 48 === 0 });
          frame.close();
          frameCount += 1;
        }
      } catch {
        // Track stopped or encoder closed during disconnect.
      }
    })();
    log(`Publishing Annex-B H.264 stream via Wasm-GC SDK on room/${roomId}/${uid}/video`);
  } catch (e) {
    log(`Camera publish skipped: ${e.message}`);
  }
}

$("btnConnect").onclick = async () => {
  const mode = $("transportMode").value;
  const wtUrl = $("wtUrl").value.trim();
  const adminUrl = $("adminUrl").value.trim();
  const roomId = $("roomId").value.trim() || "demo";
  const uid = $("uid").value.trim() || "alice";
  const jwt = $("jwt").value.trim();

  cleanupMediaAndSession();
  rxFrames = 0;
  $("mFrames").textContent = "0";

  try {
    decoder = initRemoteDecoder();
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
          log(`MSF Catalog updated (${ev.tracks.length} tracks): ${JSON.stringify(ev.tracks).slice(0, 200)}`);
          // Automatically subscribe to newly discovered remote room participant tracks!
          for (const tr of ev.tracks) {
            if (!tr || !tr.namespace || !tr.name || tr.namespace === selfNs) continue;
            const key = `${tr.namespace}/${tr.name}`;
            if (!subscribedTrackKeys.has(key)) {
              subscribedTrackKeys.add(key);
              const nsParts = tr.namespace.split("/").filter(Boolean);
              session.subscribeTrack(nsParts, tr.name, { rendezvousMs: 5000 }).catch(() => {});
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
          if (decoder && decoder.state === "configured" && ev.payload.length > 0) {
            try {
              decoder.decode(
                new EncodedVideoChunk({
                  type: ev.isKeyframe ? "key" : "delta",
                  timestamp: Number(ev.timestampUs),
                  data: ev.payload,
                }),
              );
            } catch {}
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

    await session.publishTrack(["room", roomId, uid], "video", 0n);
    await session.subscribeRoomCatalog(roomId);
    subscribedTrackKeys.add(`${selfNs}/video`);
    await session.subscribeTrack(["room", roomId, uid], "video", { rendezvousMs: 5000 });
    await startLocalPublish(session, roomId, uid);
  } catch (e) {
    cleanupMediaAndSession();
    setStatus("Error", false);
    log(`Connect error: ${e.message}`);
  }
};

$("btnDisconnect").onclick = () => {
  cleanupMediaAndSession();
  setStatus("Disconnected", false);
  $("mTransport").textContent = "-";
  $("mEngine").textContent = "-";
  log("Disconnected");
};
