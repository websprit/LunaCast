// LunaCast Browser Transport & Session Driver (`web/lunacast_client.js`).
// All MOQT `draft-23`, LOC-05, MSF Catalog/Delta, and 500 ppm `SlewClock` logic runs directly
// inside the compiled MoonBit Wasm-GC module (`./lunacast_wasm.wasm` via `./lunacast_wasm.js`).

import { loadLunaCastWasm } from "./lunacast_wasm.js";

export { loadLunaCastWasm } from "./lunacast_wasm.js";
export const MOQT_PROTO = "moqt-23";

export const QMUX_STREAM_DATA = 0x01;
export const QMUX_RESET_STREAM = 0x02;
export const QMUX_STOP_SENDING = 0x03;
export const QMUX_DATAGRAM = 0x04;
export const QMUX_CLOSE = 0x05;

const te = new TextEncoder();

const MAX_UNI_QUEUE_SOFT = 64;
const MAX_UNI_QUEUE_HARD = 192;
const MAX_UNI_IN_FLIGHT = 32;
// At 50 audio objects/s a delayed FIN can occupy a slot for much longer
// than the write. Cover 800 ms of audio while bounding unresolved streams
// at 72 and concurrent opens/writes at 32. Large payloads keep their slot.
const MAX_UNI_FIN_LOANS = 40;
// Even at the FIN loan limit leave two ordinary writes inside the
// camera's nine-slot recovery watermark. Excess FINs pay full cost.
const MAX_CAMERA_FIN_COST = 7;
const MAX_CLOSING_BYTES = 16 * 1024;
// More than a typical long-haul RTT. No close progress in this interval
// means the camera must treat even completed writes as backpressure.
const FIN_PROGRESS_MS = 500;
const AUDIO_HEADROOM = 7;
const MAX_OPEN_FOR_PROBE = 4;
// WebTransport schedules larger orders first. Keep the small control and
// request streams ahead of audio (100), keyframes (50) and deltas (10).
const CONTROL_SEND_ORDER = 200;
const MAX_WS_BUFFERED_SOFT = 2 * 1024 * 1024;
const MAX_WS_BUFFERED_HARD = 8 * 1024 * 1024;

function withTimeout(promise, ms, message, onTimeout = null) {
  let timer = null;
  const timeoutPromise = new Promise((_, rej) => {
    timer = setTimeout(() => {
      if (onTimeout) {
        try { onTimeout(); } catch {}
      }
      rej(new Error(message));
    }, ms);
  });
  return Promise.race([promise, timeoutPromise]).finally(() => {
    if (timer !== null) clearTimeout(timer);
  });
}

/** Encode unsigned integer as MOQT/QMUX vi64 for WebSocket `QMUX-v1` stream-ID framing. */
function encodeQmuxVarInt(v) {
  const n = BigInt(v);
  if (n <= 0x7fn) return new Uint8Array([Number(n)]);
  if (n <= 0x3fffn) return new Uint8Array([0x80 | Number(n >> 8n), Number(n & 0xffn)]);
  if (n <= 0x1fffffn) {
    return new Uint8Array([
      0xc0 | Number(n >> 16n),
      Number((n >> 8n) & 0xffn),
      Number(n & 0xffn),
    ]);
  }
  if (n <= 0x0fffffffn) {
    return new Uint8Array([
      0xe0 | Number(n >> 24n),
      Number((n >> 16n) & 0xffn),
      Number((n >> 8n) & 0xffn),
      Number(n & 0xffn),
    ]);
  }
  const out = new Uint8Array(9);
  out[0] = 0xff;
  for (let i = 0; i < 8; i++) out[8 - i] = Number((n >> BigInt(i * 8)) & 0xffn);
  return out;
}

function decodeQmuxVarInt(buf, off = 0) {
  if (off >= buf.length) return null;
  const b0 = buf[off];
  if ((b0 & 0x80) === 0) return { value: BigInt(b0), size: 1, next: off + 1 };
  let len = 9;
  let mask = 0x00;
  if ((b0 & 0xc0) === 0x80) { len = 2; mask = 0x3f; }
  else if ((b0 & 0xe0) === 0xc0) { len = 3; mask = 0x1f; }
  else if ((b0 & 0xf0) === 0xe0) { len = 4; mask = 0x0f; }
  else if ((b0 & 0xf8) === 0xf0) { len = 5; mask = 0x07; }
  else if ((b0 & 0xfc) === 0xf8) { len = 6; mask = 0x03; }
  else if ((b0 & 0xfe) === 0xfc) { len = 7; mask = 0x01; }
  else if (b0 === 0xfe) { len = 8; mask = 0x00; }
  if (off + len > buf.length) return null;
  let acc = BigInt(b0 & mask);
  for (let i = 1; i < len; i++) acc = (acc << 8n) | BigInt(buf[off + i]);
  return { value: acc, size: len, next: off + len };
}

function concatBytes(...parts) {
  let total = 0;
  for (const p of parts) total += p.length;
  const out = new Uint8Array(total);
  let pos = 0;
  for (const p of parts) {
    out.set(p, pos);
    pos += p.length;
  }
  return out;
}

/** Parse a validated 64-char SHA-256 hex digest into a 32-byte `Uint8Array`. */
export function hexToCertBytes(rawHex) {
  const hex = (rawHex || "").trim();
  if (!/^[0-9a-fA-F]{64}$/.test(hex)) {
    throw new Error("Invalid certificate SHA-256 hex digest");
  }
  const out = new Uint8Array(32);
  for (let i = 0; i < 32; i++) out[i] = parseInt(hex.slice(i * 2, i * 2 + 2), 16);
  return out;
}

/** Fetch hex SHA-256 cert digest from LunaCast DX endpoint `/certificate.sha256`. */
export async function fetchServerCertHash(adminBaseUrl, timeoutMs = 3000) {
  const url = `${adminBaseUrl.replace(/\/$/, "")}/certificate.sha256`;
  const parsed = new URL(
    url,
    typeof location !== "undefined" ? location.href : "https://localhost/",
  );
  const hostLower = (parsed.hostname || "").toLowerCase();
  const isLoopback =
    hostLower === "localhost" ||
    hostLower === "127.0.0.1" ||
    hostLower === "::1" ||
    hostLower === "[::1]";
  if (parsed.protocol === "http:" && !isLoopback) {
    throw new Error(
      "Refusing to fetch /certificate.sha256 over plaintext HTTP from a non-loopback host",
    );
  }
  if (parsed.protocol !== "https:" && parsed.protocol !== "http:") {
    throw new Error(`Unsupported protocol for /certificate.sha256: ${parsed.protocol}`);
  }
  const hasNativeTimeout =
    typeof AbortSignal !== "undefined" && typeof AbortSignal.timeout === "function";
  const ctl =
    !hasNativeTimeout && typeof AbortController !== "undefined"
      ? new AbortController()
      : null;
  const timer = ctl ? setTimeout(() => ctl.abort(), timeoutMs) : null;
  const signal = hasNativeTimeout
    ? AbortSignal.timeout(timeoutMs)
    : ctl
      ? ctl.signal
      : undefined;
  try {
    const resp = await fetch(url, { signal, redirect: "error", cache: "no-store" });
    if (!resp.ok) throw new Error(`HTTP ${resp.status} fetching /certificate.sha256`);
    const hex = (await resp.text()).trim();
    return { hex, bytes: hexToCertBytes(hex) };
  } finally {
    if (timer !== null) clearTimeout(timer);
  }
}

/** WebSocket `QMUX-v1` framing adapter matching `server/ws_qmux.mbt`. */
export class WsQmuxTransport {
  constructor(wsUrl) {
    this.wsUrl = wsUrl;
    this.ws = null;
    this.pendingUpdates = new Set();
    this.nextClientUni = 6n;
    this.onUniChunk = () => {};
    this.onBidiChunk = () => {};
    this.onStreamReset = () => {};
    this.onStopSending = () => {};
    this.onDatagram = () => {};
    this.onClose = () => {};
  }

  async connect(timeoutMs = 8000) {
    const ws = new WebSocket(this.wsUrl);
    ws.binaryType = "arraybuffer";
    this.ws = ws;
    await new Promise((res, rej) => {
      let settled = false;
      const timer = setTimeout(() => {
        if (!settled) {
          settled = true;
          ws.onopen = null;
          ws.onerror = null;
          ws.onclose = null;
          try { ws.close(); } catch {}
          rej(new Error("WebSocket QMUX connect timed out"));
        }
      }, timeoutMs);
      ws.onopen = () => {
        if (!settled) {
          settled = true;
          clearTimeout(timer);
          res();
        }
      };
      ws.onerror = () => {
        if (!settled) {
          settled = true;
          clearTimeout(timer);
          try { ws.close(); } catch {}
          rej(new Error("WebSocket QMUX connect failed"));
        }
      };
      ws.onclose = () => {
        if (!settled) {
          settled = true;
          clearTimeout(timer);
          rej(new Error("WebSocket QMUX closed during handshake"));
        }
      };
    });
    this.ws.onmessage = (ev) => {
      const raw = new Uint8Array(ev.data);
      if (raw.length === 0) return;
      const tag = raw[0];
      if (tag === QMUX_STREAM_DATA) {
        const sid = decodeQmuxVarInt(raw, 1);
        if (!sid || 1 + sid.size >= raw.length) return;
        const fin = (raw[1 + sid.size] & 1) !== 0;
        const payload = raw.subarray(2 + sid.size);
        if ((sid.value & 2n) !== 0n) {
          this.onUniChunk(sid.value, payload, fin);
        } else {
          this.onBidiChunk(sid.value, payload, fin);
        }
      } else if (tag === QMUX_RESET_STREAM) {
        const sid = decodeQmuxVarInt(raw, 1);
        if (!sid) return;
        const code = decodeQmuxVarInt(raw, 1 + sid.size);
        if (!code) return;
        this.onStreamReset(sid.value, code.value);
      } else if (tag === QMUX_STOP_SENDING) {
        const sid = decodeQmuxVarInt(raw, 1);
        if (!sid) return;
        const code = decodeQmuxVarInt(raw, 1 + sid.size);
        if (!code) return;
        this.onStopSending(sid.value, code.value);
      } else if (tag === QMUX_DATAGRAM) {
        this.onDatagram(raw.subarray(1));
      } else if (tag === QMUX_CLOSE) {
        this.onClose();
      }
    };
    this.ws.onclose = () => this.onClose();
  }

  sendStreamData(streamId, data, fin = false) {
    if (!this.ws || this.ws.readyState !== WebSocket.OPEN) return false;
    const CHUNK_CAP = 32_768;
    const sidBytes = encodeQmuxVarInt(streamId);
    if (data.length <= CHUNK_CAP) {
      this.ws.send(
        concatBytes(
          new Uint8Array([QMUX_STREAM_DATA]),
          sidBytes,
          new Uint8Array([fin ? 1 : 0]),
          data,
        ),
      );
      return true;
    }
    for (let off = 0; off < data.length; off += CHUNK_CAP) {
      const end = Math.min(off + CHUNK_CAP, data.length);
      const isLast = end === data.length;
      this.ws.send(
        concatBytes(
          new Uint8Array([QMUX_STREAM_DATA]),
          sidBytes,
          new Uint8Array([fin && isLast ? 1 : 0]),
          data.subarray(off, end),
        ),
      );
    }
    return true;
  }

  sendReset(streamId, code) {
    if (!this.ws || this.ws.readyState !== WebSocket.OPEN) return;
    this.ws.send(
      concatBytes(
        new Uint8Array([QMUX_RESET_STREAM]),
        encodeQmuxVarInt(streamId),
        encodeQmuxVarInt(code),
      ),
    );
  }

  sendStopSending(streamId, code) {
    if (!this.ws || this.ws.readyState !== WebSocket.OPEN) return;
    this.ws.send(
      concatBytes(
        new Uint8Array([QMUX_STOP_SENDING]),
        encodeQmuxVarInt(streamId),
        encodeQmuxVarInt(code),
      ),
    );
  }

  sendUni(data, fin = true) {
    const sid = this.nextClientUni;
    this.nextClientUni += 4n;
    this.sendStreamData(sid, data, fin);
  }

  sendUniParts(header, payload, fin = true) {
    if (!this.ws || this.ws.readyState !== WebSocket.OPEN) return;
    const sid = this.nextClientUni;
    this.nextClientUni += 4n;
    const hLen = header ? header.length : 0;
    const pLen = payload ? payload.length : 0;
    const total = hLen + pLen;
    const CHUNK_CAP = 32_768;
    const sidBytes = encodeQmuxVarInt(sid);
    if (total <= CHUNK_CAP) {
      const frame = new Uint8Array(1 + sidBytes.length + 1 + total);
      let off = 0;
      frame[off++] = QMUX_STREAM_DATA;
      frame.set(sidBytes, off);
      off += sidBytes.length;
      frame[off++] = fin ? 1 : 0;
      if (hLen > 0) {
        frame.set(header, off);
        off += hLen;
      }
      if (pLen > 0) {
        frame.set(payload, off);
      }
      this.ws.send(frame);
      return;
    }
    const joined = concatBytes(header || new Uint8Array(0), payload || new Uint8Array(0));
    this.sendStreamData(sid, joined, fin);
  }

  sendClose(code = 0n, reason = "") {
    if (this.ws && this.ws.readyState === WebSocket.OPEN) {
      this.ws.send(
        concatBytes(
          new Uint8Array([QMUX_CLOSE]),
          encodeQmuxVarInt(code),
          te.encode(reason),
        ),
      );
      this.ws.close();
    }
  }

  close() {
    this.pendingUpdates.clear();
    if (this.ws) this.ws.close();
  }
}

/**
 * Full-stack browser MOQT `draft-23` session driven directly by `web/lunacast_wasm.wasm`.
 * Supports WebTransport (HTTP/3 QUIC) and automatic WebSocket `QMUX-v1` (`/ws`) fallback.
 */
export class LunaCastSession {
  constructor({
    wasmUrl = "./lunacast_wasm.wasm",
    authJwt = "",
    targetBufferMs = 60,
    liveMedia = false,
    onEvent = () => {},
    onClose = () => {},
  } = {}) {
    this.wasmUrl = wasmUrl;
    this.authJwt = authJwt;
    this.targetBufferMs = targetBufferMs;
    this.onEvent = onEvent;
    this.onClose = onClose;
    this.wasmMod = null;
    this.client = null;
    this.transportKind = null;
    this.wtCloseRequested = false;
    this.negotiatedProtocol = "";
    this.wt = null;
    this.wtCtrlWriter = null;
    this.wtBidiWriters = new Map();
    this.wtBidiReaders = new Map();
    this.wtControlReads = 0;
    this.wtUniReaders = new Map();
    this.rxUniFast = new Map();
    this.catalogStreamIds = new Set();
    this.mediaTrackAliases = new Set();
    this.eventTimelineTrackKeys = new Set();
    this.streamIdToTrack = new Map();
    this.publicationAcks = new Map();
    this.publicationStop = new AbortController();
    this.streamIdToAlias = new Map();
    this.aliasToTrack = new Map();
    this.nextServerUniId = 3n;
    this.nextServerBidiId = 1n;
    this.qmux = null;
    this.actionChain = Promise.resolve();
    this.uniInFlight = 0;
    this.liveMedia = liveMedia;
    this.cameraSpare = null;
    this.openingSpare = false;
    this.spareBackoffUntil = 0;
    this.uniClosing = 0;
    this.lastCloseProgress = -Infinity;
    this.uniQueue = [];
    this.uniIdleResolvers = [];
    this.pendingTransport = null;
    this.resolvePeerSetup = null;
    this.rejectConnect = null;
    this.closed = false;
  }

  async connect({ mode = "auto", wtUrl = "", adminUrl = "", wsUrl = "", serverCertHashBytes = null } = {}) {
    if (this.closed || this.client || this.rejectConnect) throw new Error("Session is closed or already in use");
    // Register before starting either transport's read pump. The peer's
    // control stream can arrive before the local SETUP write completes.
    const peerSetup = new Promise(resolve => { this.resolvePeerSetup = resolve; });
    const cancelled = new Promise((_, reject) => { this.rejectConnect = reject; });
    const wait = promise => Promise.race([promise, cancelled]);
    try {
      this.wasmMod = await wait(loadLunaCastWasm(this.wasmUrl));
      if (this.closed) throw new Error("Session closed during Wasm load");
      this.client = this.wasmMod.createClient({
        transport: "webtransport",
        authJwt: this.authJwt,
        targetBufferMs: this.targetBufferMs,
      });

      const wsTarget = wsUrl || adminUrl;
      if (mode === "ws") {
        await wait(this._connectWs(wsTarget));
      } else if (mode === "wt") {
        await wait(this._connectWt(wtUrl, adminUrl, serverCertHashBytes, 8000, true));
      } else {
        try {
          await wait(this._connectWt(wtUrl, adminUrl, serverCertHashBytes, 3500));
        } catch (err) {
          if (!wsTarget || this.closed) throw err;
          await wait(this._connectWs(wsTarget));
        }
      }

      // Waiting only for our own write allows a SUBSCRIBE_OK or catalog
      // subgroup to outrun the peer SETUP on independently ordered streams.
      if (this.closed) throw new Error("Session closed during transport setup");
      this.client.startHandshake();
      const sent = this.flushActions();
      this.drainEvents();
      await withTimeout(wait(Promise.all([sent, peerSetup])), 8000, "MOQT SETUP timed out");
      if (this.closed) throw new Error("Session closed during MOQT SETUP");
      return {
        transport: this.transportKind,
        protocol: this.negotiatedProtocol,
      };
    } catch (err) {
      this.close({ notify: false });
      throw err;
    } finally {
      this.rejectConnect = null;
      this.resolvePeerSetup = null;
    }
  }

  async _connectWt(wtUrl, adminUrl, serverCertHashBytes, readyTimeoutMs = 8000, retryOpening = false) {
    if (typeof WebTransport === "undefined") {
      throw new Error("WebTransport API unavailable in this browser");
    }
    const opts = { protocols: [MOQT_PROTO] };
    // The server's congestion controller only governs its own sends.
    if (this.liveMedia) opts.congestionControl = "low-latency";
    if (serverCertHashBytes) {
      opts.serverCertificateHashes = [{ algorithm: "sha-256", value: serverCertHashBytes }];
    } else if (adminUrl) {
      try {
        const cert = await fetchServerCertHash(adminUrl, 3000);
        opts.serverCertificateHashes = [{ algorithm: "sha-256", value: cert.bytes }];
      } catch {
        // Allow system CA certificates if `/certificate.sha256` is not exposed.
      }
    }
    if (this.closed) throw new Error("Session closed during certificate lookup");
    const deadline = performance.now() + readyTimeoutMs;
    const pinnedRetry = retryOpening && Boolean(opts.serverCertificateHashes);
    const open = async (options, timeout, onTimeout = null) => {
      const transport = new WebTransport(wtUrl, options);
      this.pendingTransport = transport;
      // Both promises can reject on an opening failure. The active session
      // installs its normal close handler only after ready has resolved.
      transport.closed?.catch(() => {});
      try {
        await withTimeout(transport.ready, timeout, "WebTransport handshake timed out", onTimeout);
        return transport;
      } catch (err) {
        try { transport.close(); } catch {}
        if (this.pendingTransport === transport) this.pendingTransport = null;
        throw err;
      }
    };
    let wt;
    let firstTimedOut = false;
    try {
      // A stalled pinned handshake can consume the entire opening budget.
      // Leave 40% for one fresh connection when there is no WSS fallback.
      wt = pinnedRetry
        ? await open(opts, Math.ceil(readyTimeoutMs * 0.6), () => { firstTimedOut = true; })
        : await open(opts, readyTimeoutMs);
    } catch (err) {
      if (this.closed || performance.now() >= deadline) throw err;
      // Forced WT has no WSS fallback. Allow one fresh connection under
      // the same pin and deadline, before SETUP or any application write.
      const transient = pinnedRetry &&
        (firstTimedOut || err.name === "WebTransportError" || err.name === "NetworkError");
      let rotated = false;
      if (!firstTimedOut && serverCertHashBytes && adminUrl) {
        const remaining = Math.floor(deadline - performance.now());
        if (remaining <= 0) throw err;
        const fresh = await fetchServerCertHash(adminUrl, Math.min(3000, remaining)).catch(() => null);
        if (fresh && (fresh.bytes.length !== serverCertHashBytes.length ||
            fresh.bytes.some((byte, i) => byte !== serverCertHashBytes[i]))) {
          opts.serverCertificateHashes = [{algorithm: "sha-256", value: fresh.bytes}];
          rotated = true;
        }
      }
      const remaining = Math.floor(deadline - performance.now());
      if (this.closed || remaining <= 0 || (!rotated && !transient)) throw err;
      wt = await open(opts, remaining);
    }
    if (this.closed) throw new Error("Session closed during WebTransport handshake");
    this.pendingTransport = null;
    this.wt = wt;
    this.transportKind = "webtransport";
    this.negotiatedProtocol = wt.protocol || MOQT_PROTO;

    // A resolved closed promise is an orderly shutdown. Only an unexpected
    // rejection on a live transport is eligible for the meeting's fallback.
    const finish = failed => this.close({
      notify: true, reason: "WebTransport closed", transportFailed: failed && !this.wtCloseRequested,
    });
    wt.closed.then(() => finish(false), () => finish(true));

    // Pump incoming server-initiated unidirectional streams (control SETUP/GOAWAY + Subgroup data).
    (async () => {
      const reader = wt.incomingUnidirectionalStreams.getReader();
      while (!this.closed) {
        const { value: stream, done } = await reader.read();
        if (done) break;
        const sid = this.nextServerUniId;
        this.nextServerUniId += 4n;
        this._pumpWtUniStream(sid, stream);
      }
    })().catch(() => {});

    // Requests from the SFU (notably a cache-miss FETCH) have their own
    // writable half. Mirror the logical server bidi IDs used by QMUX.
    if (wt.incomingBidirectionalStreams) {
      this._acceptWtRequests(wt.incomingBidirectionalStreams).catch(() => {});
    }

    // Pump incoming WebTransport datagrams into Wasm-GC `onDatagram`.
    if (wt.datagrams && wt.datagrams.readable) {
      (async () => {
        const dReader = wt.datagrams.readable.getReader();
        while (!this.closed) {
          const { value, done } = await dReader.read();
          if (done) break;
          if (!this.closed && this.client) {
            this.client.onDatagram(value, this._nowUs());
            this.drainEvents();
            this.flushActions().catch(() => {});
          }
        }
      })().catch(() => {});
    }
  }

  /**
   * Plan A Control/Data Split RX fast-path: parses MOQT `SUBGROUP_HEADER` + objects in JS
   * for confirmed media aliases and passes ONLY the ~16B LOC-05 properties into Wasm
   * `scheduleLocMeta` (0 media payload bytes cross the Wasm boundary).
   */
  _handleUniChunk(streamId, chunk, fin) {
    if (this.closed || !this.client) return;
    let st = this.rxUniFast.get(streamId);
    if (st === "wasm") {
      this.client.onUniData(streamId, chunk, fin, this._nowUs());
      this.drainEvents();
      this.flushActions().catch(() => {});
      if (fin) this.rxUniFast.delete(streamId);
      return;
    }
    const buf = st && st.buf.length > 0
      ? (chunk.length > 0 ? concatBytes(st.buf, chunk) : st.buf)
      : chunk;
    if (!st) {
      if (buf.length === 0) {
        if (fin) this.rxUniFast.delete(streamId);
        return;
      }
      const b0 = buf[0];
      if (b0 < 0x10 || b0 >= 0x80 || (b0 & 0x10) === 0) {
        this.rxUniFast.set(streamId, "wasm");
        this.client.onUniData(streamId, buf, fin, this._nowUs());
        this.drainEvents();
        this.flushActions().catch(() => {});
        if (fin) this.rxUniFast.delete(streamId);
        return;
      }
      st = { parsed: false, buf: new Uint8Array(0), trackAlias: 0n, groupId: 0n, subgroupId: 0n, firstObjMode: false, hasProps: false, prevOid: null };
      this.rxUniFast.set(streamId, st);
    }
    let off = 0;
    if (!st.parsed) {
      const tRes = decodeQmuxVarInt(buf, off);
      if (!tRes) {
        st.buf = buf;
        if (fin) {
          this.rxUniFast.delete(streamId);
          this.client.onUniData(streamId, buf, true, this._nowUs());
          this.drainEvents();
          this.flushActions().catch(() => {});
        }
        return;
      }
      const t = Number(tRes.value);
      off = tRes.next;
      const mode = (t >> 1) & 0x3;
      if (mode === 3) {
        this.rxUniFast.set(streamId, "wasm");
        this.client.onUniData(streamId, buf, fin, this._nowUs());
        this.drainEvents();
        this.flushActions().catch(() => {});
        if (fin) this.rxUniFast.delete(streamId);
        return;
      }
      const alRes = decodeQmuxVarInt(buf, off);
      if (!alRes) { st.buf = buf; return; }
      off = alRes.next;
      const gRes = decodeQmuxVarInt(buf, off);
      if (!gRes) { st.buf = buf; return; }
      off = gRes.next;
      let sgId = 0n;
      if (mode === 2) {
        const sgRes = decodeQmuxVarInt(buf, off);
        if (!sgRes) { st.buf = buf; return; }
        sgId = sgRes.value;
        off = sgRes.next;
      }
      const defaultPrio = (t & 0x20) !== 0;
      if (!defaultPrio) {
        if (off >= buf.length) { st.buf = buf; return; }
        off += 1;
      }
      if (!this.mediaTrackAliases.has(alRes.value)) {
        this.rxUniFast.set(streamId, "wasm");
        this.client.onUniData(streamId, buf, fin, this._nowUs());
        this.drainEvents();
        this.flushActions().catch(() => {});
        if (fin) this.rxUniFast.delete(streamId);
        return;
      }
      st.parsed = true;
      st.trackAlias = alRes.value;
      st.groupId = gRes.value;
      st.subgroupId = sgId;
      st.firstObjMode = mode === 1;
      st.hasProps = (t & 0x01) !== 0;
    }
    const nowUs = this._nowUs();
    while (off < buf.length) {
      const startOff = off;
      const dRes = decodeQmuxVarInt(buf, off);
      if (!dRes) break;
      off = dRes.next;
      let propsView = new Uint8Array(0);
      if (st.hasProps) {
        const plRes = decodeQmuxVarInt(buf, off);
        if (!plRes) { off = startOff; break; }
        const pLen = Number(plRes.value);
        off = plRes.next;
        if (off + pLen > buf.length) { off = startOff; break; }
        propsView = buf.subarray(off, off + pLen);
        off += pLen;
      }
      const lenRes = decodeQmuxVarInt(buf, off);
      if (!lenRes) { off = startOff; break; }
      const payLen = Number(lenRes.value);
      off = lenRes.next;
      if (payLen === 0) {
        const stRes = decodeQmuxVarInt(buf, off);
        if (!stRes) { off = startOff; break; }
        off = stRes.next;
        const oid = st.prevOid === null ? dRes.value : st.prevOid + dRes.value + 1n;
        if (st.prevOid === null && st.firstObjMode) st.subgroupId = oid;
        st.prevOid = oid;
        continue;
      }
      if (off + payLen > buf.length) {
        // The first object of a camera group is its IDR. Even though LOC
        // waits for the complete payload, the FEC decoder can use whole
        // ciphertext shards now. Keep normal reassembly for late originals.
        if (this.keyFec && st.prevOid === null && dRes.value === 0n) {
          this.keyFec.prefix(st.trackAlias, st.groupId, st.subgroupId,
            propsView, payLen, buf.subarray(off));
        }
        off = startOff;
        break;
      }
      const payloadView = buf.subarray(off, off + payLen);
      off += payLen;
      const oid = st.prevOid === null ? dRes.value : st.prevOid + dRes.value + 1n;
      if (st.prevOid === null && st.firstObjMode) st.subgroupId = oid;
      st.prevOid = oid;
      const meta = this.client.scheduleLocMeta({
        trackAlias: st.trackAlias,
        groupId: st.groupId,
        subgroupId: st.subgroupId,
        objectId: oid,
        props: propsView,
        nowLocalUs: nowUs,
      });
      if (meta) {
        this.onEvent({
          type: "MediaFrame",
          track: meta.track,
          groupId: st.groupId,
          subgroupId: st.subgroupId,
          objectId: oid,
          isKeyframe: meta.isKeyframe,
          audioLevelDbov: meta.audioLevelDbov,
          audioConfig: meta.audioConfig ?? null,
          timestampUs: meta.timestampUs,
          schedule: meta.schedule,
          // scheduleLocMeta just selected this publisher's playhead. Capture
          // its offset before another participant can change that selection.
          clockOffsetUs: this.slidingFec ? this.clockOffsetUs() : undefined,
          payload: payloadView,
        });
      }
    }
    st.buf = off < buf.length ? buf.subarray(off) : new Uint8Array(0);
    if (fin) this.rxUniFast.delete(streamId);
  }

  _pumpWtUniStream(streamId, readable) {
    (async () => {
      const r = readable.getReader();
      this.wtUniReaders.set(streamId, r);
      try {
        while (!this.closed) {
          const { value, done } = await r.read();
          if (done) {
            this._handleUniChunk(streamId, new Uint8Array(0), true);
            break;
          }
          this._handleUniChunk(streamId, value, false);
        }
      } catch (err) {
        const fastSt = this.rxUniFast.get(streamId);
        this.rxUniFast.delete(streamId);
        if (!this.closed && this.client) {
          const resetCode = err && typeof err.streamErrorCode === "number" ? BigInt(err.streamErrorCode >>> 0) : 0n;
          if (fastSt && typeof fastSt === "object" && fastSt.parsed) {
            const tr = this.aliasToTrack.get(fastSt.trackAlias) || null;
            this.onEvent({
              type: "SubgroupAborted",
              track: tr,
              trackAlias: fastSt.trackAlias,
              groupId: fastSt.groupId,
              subgroupId: fastSt.subgroupId,
              code: resetCode,
            });
          } else {
            this.client.onStreamReset(streamId, resetCode);
            this.drainEvents();
            this.flushActions().catch(() => {});
          }
        }
      } finally {
        this.wtUniReaders.delete(streamId);
        this.rxUniFast.delete(streamId);
      }
    })();
  }

  async _acceptWtRequests(streams) {
    const reader = streams.getReader();
    try {
      while (!this.closed) {
        const {value, done} = await reader.read();
        if (done || this.closed) break;
        const sid = this.nextServerBidiId;
        this.nextServerBidiId += 4n;
        this.wtBidiWriters.set(sid, value.writable.getWriter());
        this._pumpWtBidiReadable(sid, value.readable);
      }
    } finally {
      reader.releaseLock();
    }
  }

  _pumpWtBidiReadable(streamId, readable) {
    (async () => {
      const r = readable.getReader();
      this.wtBidiReaders.set(streamId, r);
      try {
        while (!this.closed) {
          const { value, done } = await r.read();
          if (this.wtBidiReaders.get(streamId) !== r) break;
          if (done) {
            if (!this.closed && this.client) {
              this.client.onBidiData(streamId, new Uint8Array(0), true);
              this.drainEvents();
              this.flushActions().catch(() => {});
            }
            break;
          }
          if (!this.closed && this.client) {
            if (value.byteLength) this.wtControlReads++;
            this.client.onBidiData(streamId, value, false);
            this.drainEvents();
            this.flushActions().catch(() => {});
          }
        }
      } catch (err) {
        if (this.wtBidiReaders.get(streamId) !== r) return;
        this.wtBidiWriters.delete(streamId);
        if (!this.closed && this.client) {
          const resetCode = err && typeof err.streamErrorCode === "number" ? BigInt(err.streamErrorCode >>> 0) : 0n;
          this.client.onStreamReset(streamId, resetCode);
          this.drainEvents();
          this.flushActions().catch(() => {});
        }
      } finally {
        this.wtBidiReaders.delete(streamId);
      }
    })();
  }

  async _connectWs(baseOrWsUrl) {
    const trimmed = baseOrWsUrl.replace(/\/$/, "");
    const protoFixed = /^wss?:\/\//i.test(trimmed)
      ? trimmed
      : trimmed.replace(/^http/i, "ws");
    const wsUrl = protoFixed.endsWith("/ws") ? protoFixed : `${protoFixed}/ws`;
    const qmux = new WsQmuxTransport(wsUrl);
    this.pendingTransport = qmux;
    await qmux.connect(8000);
    if (this.closed) throw new Error("Session closed during WebSocket handshake");
    this.pendingTransport = null;
    this.qmux = qmux;
    this.transportKind = "ws";
    this.negotiatedProtocol = "qmux-v1";
    // A QMUX writer is shared by all streams. Retire only updates still
    // waiting on the control chain, without retaining closed stream IDs.
    const cancelUpdates = sid => {
      for (const update of qmux.pendingUpdates) {
        if (update.streamId === sid) qmux.pendingUpdates.delete(update);
      }
    };
    qmux.onUniChunk = (sid, chunk, fin) => {
      this._handleUniChunk(sid, chunk, fin);
    };
    qmux.onBidiChunk = (sid, chunk, fin) => {
      if (this.closed || !this.client) return;
      this.client.onBidiData(sid, chunk, fin);
      this.drainEvents();
      this.flushActions().catch(() => {});
    };
    qmux.onStreamReset = (sid, code) => {
      cancelUpdates(sid);
      const fastSt = this.rxUniFast.get(sid);
      this.rxUniFast.delete(sid);
      if (this.closed || !this.client) return;
      if (fastSt && typeof fastSt === "object" && fastSt.parsed) {
        const tr = this.aliasToTrack.get(fastSt.trackAlias) || null;
        this.onEvent({
          type: "SubgroupAborted",
          track: tr,
          trackAlias: fastSt.trackAlias,
          groupId: fastSt.groupId,
          subgroupId: fastSt.subgroupId,
          code,
        });
        return;
      }
      this.client.onStreamReset(sid, code);
      this.drainEvents();
      this.flushActions().catch(() => {});
    };
    qmux.onStopSending = (sid, code) => {
      cancelUpdates(sid);
      if (this.closed || !this.client) return;
      this.client.onStopSending(sid, code);
      this.drainEvents();
      this.flushActions().catch(() => {});
    };
    qmux.onDatagram = (dg) => {
      if (this.closed || !this.client) return;
      this.client.onDatagram(dg, this._nowUs());
      this.drainEvents();
      this.flushActions().catch(() => {});
    };
    qmux.onClose = () => {
      if (!this.closed) this.close({ notify: true, reason: "WebSocket QMUX closed" });
    };
  }

  _nowUs() {
    return BigInt(Math.floor(performance.now() * 1000));
  }

  _notifyUniIdleIfDrained() {
    if ((this.uniInFlight === 0 && this.uniQueue.length === 0) || this.closed) {
      while (this.uniIdleResolvers.length > 0) {
        const resolve = this.uniIdleResolvers.shift();
        resolve();
      }
    }
  }

  _waitForUniDrain(timeoutMs = 1500) {
    if (this.closed || (this.uniInFlight === 0 && this.uniQueue.length === 0)) {
      return Promise.resolve();
    }
    let waiter;
    return withTimeout(
      new Promise((res) => {
        waiter = res;
        this.uniIdleResolvers.push(res);
      }),
      timeoutMs,
      "uni drain timeout",
      () => {
        const idx = this.uniIdleResolvers.indexOf(waiter);
        if (idx >= 0) this.uniIdleResolvers.splice(idx, 1);
      },
    ).catch(() => {});
  }

  _uniCapacity() {
    // The unused stream takes a slot, but has no media bytes waiting.
    return MAX_UNI_IN_FLIGHT - (this.cameraSpare || this.openingSpare ? 1 : 0);
  }

  get mediaSendOccupancy() {
    if (this.closed || this.transportKind !== "webtransport") return 0;
    // Repair and parity have to leave room for every outstanding FIN.
    return this.uniQueue.length ? 1 : Math.min(1, this.uniInFlight / this._uniCapacity());
  }

  get hasMediaWriteBacklog() {
    return this.uniQueue.length > 0 || this.uniInFlight - this.uniClosing > MAX_OPEN_FOR_PROBE;
  }

  cameraSendOccupancy(now = performance.now()) {
    if (!this.liveMedia || this.closed || this.transportKind !== "webtransport" ||
        this.hasMediaWriteBacklog || !this.uniClosing ||
        now - this.lastCloseProgress >= FIN_PROGRESS_MS) return this.mediaSendOccupancy;
    // Only small, fully written streams can borrow a slot. Do not let
    // their steady RTT-dependent count pin the encoder at minimum rate.
    // Keep charging every open, write and large stream a full slot.
    const loans = Math.min(this.uniClosing, MAX_UNI_FIN_LOANS);
    const cost = this.uniClosing > loans ? loans / 4 : Math.min(loans / 4, MAX_CAMERA_FIN_COST);
    return Math.min(1, (this.uniInFlight - loans + cost) / this._uniCapacity());
  }

  _freeUniSlots() {
    return this._uniCapacity() + Math.min(this.uniClosing, MAX_UNI_FIN_LOANS) - this.uniInFlight;
  }

  get cameraProbeSlots() {
    // A control gate, a real write backlog or a full queue must still stop
    // capture. Reserve seven slots for audio, even when borrowing FIN slots.
    if (!this.liveMedia || this.closed || this.transportKind !== "webtransport" ||
        this.hasMediaWriteBacklog) return 0;
    return Math.max(0, this._freeUniSlots() - AUDIO_HEADROOM);
  }

  _queueUniAction(act, control) {
    // Evict only after encoding succeeds. A capacity probe must not drop a frame.
    if (this.transportKind === "webtransport" && act.isVital && this.uniQueue.length >= MAX_UNI_QUEUE_HARD) {
      const idx = this.uniQueue.findIndex(a => a.isVital === false);
      if (idx >= 0) this.uniQueue.splice(idx, 1);
    }
    // Reserve space immediately, but never open a stream ahead of SETUP/PUBLISH.
    // Share one continuation per batch so an evicted payload isn't retained by a stalled write.
    let gate = this.uniQueue.at(-1)?.gate;
    if (gate?.control !== control) {
      gate = {control};
      control.then(
        () => {
          gate.control = null;
          this._pumpUniQueue();
        },
        () => {
          this.uniQueue = this.uniQueue.filter(a => a.gate !== gate);
          this._pumpUniQueue();
        },
      );
    }
    act.gate = gate;
    this.uniQueue.push(act);
  }

  _pumpUniQueue() {
    while (!this.closed && this.uniQueue.length > 0 && this._freeUniSlots() > 0) {
      if (this.uniQueue[0].gate?.control) break;
      const act = this.uniQueue.shift();
      this.uniInFlight += 1;
      this._execUniAction(act)
        .catch(() => {})
        .finally(() => {
          this.uniInFlight -= 1;
          this._pumpUniQueue();
          this._notifyUniIdleIfDrained();
        });
    }
    this._notifyUniIdleIfDrained();
  }

  // An exhausted MAX_STREAMS limit can reject even a high-priority open.
  // Keep one unused stream for the current camera chain. Refill only after
  // a working open, never while the media queue needs the slot.
  async _reserveCameraStream(wt) {
    if (this.closed || this.cameraSpare || this.openingSpare || this.uniQueue.length ||
        this._freeUniSlots() <= AUDIO_HEADROOM || performance.now() < this.spareBackoffUntil) return;
    this.openingSpare = true;
    try {
      const stream = await wt.createUnidirectionalStream({sendOrder: 85});
      if (this.closed || wt !== this.wt) await stream.abort();
      else this.cameraSpare = stream;
    } catch {
      // A rejected speculative open must not add pressure or force an IDR.
      this.spareBackoffUntil = performance.now() + 100;
    } finally {
      this.openingSpare = false;
      if (!this.closed && !this.cameraSpare) this._pumpUniQueue();
    }
  }

  async _execUniAction(act) {
    if (this.closed) return;
    if (this.transportKind === "webtransport" && this.wt) {
      const opts = typeof act.sendOrder === "number" ? { sendOrder: act.sendOrder } : undefined;
      const meter = act.cameraWrites;
      const bytes = (act.header?.length ?? 0) + (act.payload?.length ?? act.data?.length ?? 0);
      const write = meter?.begin(bytes, act.isVital);
      let w;
      let completed = false;
      const wt = this.wt;
      const recovery = act.openRecovery;
      const current = () => !this.closed && this.wt === wt && recovery?.current();
      let retried = false;
      try {
        let u;
        try {
          u = await wt.createUnidirectionalStream(opts);
        } catch (err) {
          if (!current() || (err?.name !== "NetworkError" && err?.name !== "QuotaExceededError")) throw err;
          // No bytes were accepted. Reuse this queue entry, LOC header
          // and ciphertext exactly once, without re-encoding the frame.
          retried = true;
          u = this.cameraSpare;
          this.cameraSpare = null;
          if (u) this._pumpUniQueue();
          if (!u) u = await wt.createUnidirectionalStream({sendOrder: act.isVital ? 90 : 70});
          if (!current()) {
            await u.abort();
            return;
          }
        }
        if (!retried && current()) this._reserveCameraStream(wt);
        w = u.getWriter();
        // A separate tiny header write can put an otherwise single-packet
        // media object on two packets. Bound the copy for larger pictures.
        if (act.header?.length && act.payload?.length && bytes <= 16 * 1024) {
          const data = new Uint8Array(bytes);
          data.set(act.header);
          data.set(act.payload, act.header.length);
          await w.write(data);
        } else {
          if (act.header?.length) await w.write(act.header);
          if (act.payload?.length) await w.write(act.payload);
          else if (act.data?.length) await w.write(act.data);
        }
        if (write) write.written = true;
        if (act.fin) {
          const closed = w.close();
          if (this.liveMedia && bytes <= MAX_CLOSING_BYTES) {
            if (!this.uniClosing) this.lastCloseProgress = performance.now();
            this.uniClosing++;
            try {
              this._pumpUniQueue();
              await closed;
              this.lastCloseProgress = performance.now();
            } finally {
              this.uniClosing--;
            }
          } else await closed;
        }
        completed = true;
      } catch (err) {
        if (retried && current()) recovery.refresh();
        if (!w) throw err;
        try { await w.abort(0); } catch {}
      } finally {
        meter?.finish(write, completed);
      }
    } else if (this.transportKind === "ws" && this.qmux) {
      if (act.header) {
        this.qmux.sendUniParts(act.header, act.payload || null, act.fin);
      } else {
        this.qmux.sendUni(act.data, act.fin);
      }
    }
  }

  flushActions(media = null, update = null, request = null) {
    if (this.closed || !this.client) return Promise.resolve();
    const actions = this.client.pollActions();
    if (actions.length === 0) return this.actionChain;
    const ctrlActions = [];
    const uniActions = [];
    for (const act of actions) {
      if (act.type === "OpenUniDataStream") {
        // With selective FETCH, put a response below the IDR (50) and
        // its parity (40), but above a newly encoded camera delta (10).
        if (act.repair && this.cameraRepair?.selective) act.sendOrder = 30;
        uniActions.push(act);
      } else {
        ctrlActions.push(act);
      }
    }
    let runPromise = this.actionChain;
    if (ctrlActions.length > 0) {
      // The synchronous Wasm update appends its write to this batch.
      // Keep its local send result independent of other queued actions.
      if (update) {
        const write = ctrlActions.findLast(act => act.type === "WriteStream" &&
          act.streamId === update.streamId && act.data.length && !act.fin);
        if (write) write.update = update;
      }
      runPromise = this.actionChain.then(async () => {
        for (const act of ctrlActions) {
          if (this.closed) break;
          try {
            const sent = await this._execAction(act);
            if (request && act.type === "WriteStream" && act.streamId === request.streamId && act.data.length) {
              request.written = sent === true;
            }
          } catch (err) {
            if (act.type === "OpenControlStream" ||
                (request && act.type === "WriteStream" && act.streamId === request.streamId)) throw err;
          }
        }
      });
      // Only the direct caller observes the failed write. Later independent
      // requests still run in order.
      this.actionChain = runPromise.catch(() => {});
    }
    // The legacy Wasm encoder appends the LOC frame to the polled actions.
    if (media && uniActions.length) Object.assign(uniActions.at(-1), media);
    for (const act of uniActions) this._queueUniAction(act, runPromise);
    return runPromise;
  }

  async _execAction(act) {
    if (this.transportKind === "webtransport" && this.wt) {
      if (act.type === "OpenControlStream") {
        if (!this.wtCtrlWriter) {
          const u = await this.wt.createUnidirectionalStream({sendOrder: CONTROL_SEND_ORDER});
          this.wtCtrlWriter = u.getWriter();
        }
        await this.wtCtrlWriter.write(act.data);
      } else if (act.type === "WriteStream") {
        let writer = this.wtBidiWriters.get(act.streamId);
        if (!writer) {
          // A reset may have retired the subscription while this update
          // waited. REQUEST_UPDATE cannot start a new request stream.
          if (act.update || (act.streamId & 3n) === 1n) return;
          const bidi = await this.wt.createBidirectionalStream({sendOrder: CONTROL_SEND_ORDER});
          if (this.closed) {
            bidi.writable.abort().catch(() => {});
            bidi.readable.cancel().catch(() => {});
            return false;
          }
          writer = bidi.writable.getWriter();
          this.wtBidiWriters.set(act.streamId, writer);
          this._pumpWtBidiReadable(act.streamId, bidi.readable);
        }
        try {
          if (act.data.length > 0) await writer.write(act.data);
          if (act.update) act.update.written = this.wtBidiWriters.get(act.streamId) === writer;
          // An already-written FETCH response and its independent data
          // stream can race. Never serialize the media queue on its FIN ACK.
          if (act.fin && act.repair) writer.close().catch(() => {});
          else if (act.fin) await writer.close();
          return true;
        } finally {
          if (act.fin) this.wtBidiWriters.delete(act.streamId);
        }
      } else if (act.type === "OpenUniDataStream") {
        await this._execUniAction(act);
      } else if (act.type === "ResetStream") {
        const w = this.wtBidiWriters.get(act.streamId);
        if (w) {
          const code32 = Number(BigInt.asUintN(32, act.code));
          await w.abort(code32).catch(() => {});
          this.wtBidiWriters.delete(act.streamId);
        }
      } else if (act.type === "StopSending") {
        const code32 = Number(BigInt.asUintN(32, act.code));
        const ur = this.wtUniReaders.get(act.streamId);
        if (ur) {
          await ur.cancel(code32).catch(() => {});
          this.wtUniReaders.delete(act.streamId);
        }
        const br = this.wtBidiReaders.get(act.streamId);
        if (br) {
          await br.cancel(code32).catch(() => {});
          this.wtBidiReaders.delete(act.streamId);
        }
      } else if (act.type === "CloseSession") {
        const code32 = Number(BigInt.asUintN(32, act.code));
        this.wtCloseRequested = true;
        this.wt.close({ closeCode: code32, reason: act.reason });
      }
    } else if (this.transportKind === "ws" && this.qmux) {
      if (act.type === "OpenControlStream") {
        this.qmux.sendStreamData(2n, act.data, false);
      } else if (act.type === "WriteStream") {
        if (act.update && !this.qmux.pendingUpdates.delete(act.update)) return;
        const written = this.qmux.sendStreamData(act.streamId, act.data, act.fin);
        if (act.update) act.update.written = written;
        return written;
      } else if (act.type === "OpenUniDataStream") {
        this.qmux.sendUni(act.data, act.fin);
      } else if (act.type === "ResetStream") {
        this.qmux.sendReset(act.streamId, act.code);
      } else if (act.type === "StopSending") {
        this.qmux.sendStopSending(act.streamId, act.code);
      } else if (act.type === "CloseSession") {
        this.qmux.sendClose(act.code, act.reason);
      }
    }
  }

  _cleanupSubStream(streamId) {
    this.catalogStreamIds.delete(streamId);
    const al = this.streamIdToAlias.get(streamId);
    if (al !== undefined) {
      const track = this.streamIdToTrack.get(streamId);
      if (track) this.cameraRepair?.releaseTrack(track);
      if (track) this.slidingFec?.releaseTrack(track);
      this.streamIdToAlias.delete(streamId);
      this.aliasToTrack.delete(al);
      this.mediaTrackAliases.delete(al);
    }
    this.streamIdToTrack.delete(streamId);
  }

  drainEvents() {
    if (this.closed || !this.client) return;
    const events = this.client.pollEvents();
    for (const ev of events) {
      if (ev.type === "Connected") {
        this.resolvePeerSetup?.();
      } else if (ev.type === "CatalogUpdated" && Array.isArray(ev.tracks)) {
        this.eventTimelineTrackKeys.clear();
        for (const t of ev.tracks) {
          if (t && t.packaging === "eventtimeline" && t.namespace && t.name) {
            this.eventTimelineTrackKeys.add(`${t.namespace}/${t.name}`);
          }
        }
      } else if (ev.type === "SubscribeAccepted") {
        const trInfo = this.streamIdToTrack.get(ev.streamId);
        this.streamIdToAlias.set(ev.streamId, ev.trackAlias);
        if (trInfo) this.aliasToTrack.set(ev.trackAlias, trInfo);
        const trKey = trInfo ? `${trInfo.namespace.join("/")}/${trInfo.name}` : "";
        if (this.catalogStreamIds.has(ev.streamId) || (trKey && this.eventTimelineTrackKeys.has(trKey))) {
          this.mediaTrackAliases.delete(ev.trackAlias);
        } else {
          this.mediaTrackAliases.add(ev.trackAlias);
        }
      } else if (ev.type === "RepairRequested") {
        const frame = this.cameraRepair?.lookup(ev);
        this.client.respondRepair(ev.streamId, frame?.timestampUs ?? 0n, frame?.payload ?? null);
        this.flushActions().catch(() => {});
        continue;
      } else if (ev.type === "RepairFrame") {
        this.cameraRepair?.receive(ev);
        continue;
      } else if (ev.type === "TrackEnded" || ev.type === "RequestRejected") {
        this.cameraRepair?.retire(ev.streamId);
        this._cleanupSubStream(ev.streamId);
      }
      if (ev.type === "PublishAccepted" || ev.type === "RequestRejected" || ev.type === "TrackEnded") {
        this.publicationAcks.get(ev.streamId)?.resolve(ev);
      }
      this.onEvent(ev);
    }
  }

  // A stream ID is allocated by Wasm before the transport opens the stream.
  // Resolve only after its first write. Remote acceptance/rejection still
  // arrives separately as an event.
  async _sendRequest(streamId) {
    const request = { streamId, written: false };
    try {
      await this.flushActions(null, null, request);
      if (!request.written || this.closed) throw new Error("Request stream was not written");
      return streamId;
    } catch (err) {
      this._cleanupSubStream(streamId);
      const reader = this.wtBidiReaders.get(streamId);
      const writer = this.wtBidiWriters.get(streamId);
      this.wtBidiReaders.delete(streamId);
      this.wtBidiWriters.delete(streamId);
      if (reader) reader.cancel().catch(() => {});
      if (writer) writer.abort().catch(() => {});
      // Release the pending request, publication and any in-flight token
      // registration. A reset cannot open a replacement request stream.
      if (!this.closed && this.client?.onStreamReset) {
        this.client.onStreamReset(streamId, 0n);
        this.drainEvents();
        this.flushActions().catch(() => {});
      }
      throw err;
    }
  }

  async publishTrack(nsParts, trackName, trackAlias = 0n, {onAllocated} = {}) {
    if (this.closed || !this.client) throw new Error("Session closed during publication");
    const sid = this.client.publishTrack(nsParts, trackName, trackAlias);
    onAllocated?.(sid);
    return this._sendRequest(sid);
  }

  // Register before flushing. A fast rejection can beat the first write's
  // promise, and a delayed response to a retired stream must never win.
  async publishConfirmedTrack(nsParts, trackName, trackAlias, {
    delays = [250, 500, 1000, 2000, 2000, 2000, 2000, 2000],
    timeoutMs = 5000, onRetry = () => {},
  } = {}) {
    const signal = this.publicationStop.signal;
    for (let attempt = 0; ; attempt++) {
      if (this.closed || !this.client) throw new Error("Session closed during publication");
      const ack = Promise.withResolvers();
      let sid;
      const onAllocated = id => { sid = id; this.publicationAcks.set(id, ack); };
      // A peer can answer while the last local write is still backpressured.
      // Bound both operations even if the acknowledgement has already settled.
      const deadline = Promise.withResolvers();
      const cancel = () => deadline.reject(new Error("Session closed during publication"));
      const timer = setTimeout(() => {
        // A timed-out write can still reach the peer, even after an ACK.
        // Never reuse this ordered control queue or wait on it to send FIN.
        deadline.reject(new Error("Publication timed out"));
        this.close();
      }, timeoutMs);
      signal.addEventListener("abort", cancel, {once: true});
      let response;
      try {
        const write = this.publishTrack(nsParts, trackName, trackAlias, {onAllocated});
        [, response] = await Promise.race([Promise.all([write, ack.promise]), deadline.promise]);
      } finally {
        signal.removeEventListener("abort", cancel);
        clearTimeout(timer);
        this.publicationAcks.delete(sid);
      }
      if (this.closed) throw new Error("Session closed during publication");
      if (response.type === "PublishAccepted") return sid;
      if (response.type !== "RequestRejected" || response.code !== 10n) {
        throw new Error("Publication rejected (MOQT " + (response.code ?? "closed") + ")");
      }
      if (attempt >= delays.length) throw new Error("Track still in use. Leave the previous session and rejoin.");
      onRetry(attempt + 1);
      await new Promise((resolve, reject) => {
        const cancel = () => {
          clearTimeout(wait);
          reject(new Error("Session closed during publication"));
        };
        const wait = setTimeout(() => {
          signal.removeEventListener("abort", cancel);
          resolve();
        }, delays[attempt]);
        if (signal.aborted) cancel();
        else signal.addEventListener("abort", cancel, {once: true});
      });
    }
  }

  async subscribeTrack(nsParts, trackName, opts = {}) {
    const sid = this.client.subscribeTrack(nsParts, trackName, opts);
    if (sid !== null && sid !== undefined) {
      if (trackName === "catalog") this.catalogStreamIds.add(sid);
      this.streamIdToTrack.set(sid, { namespace: [...nsParts], name: trackName });
    }
    return this._sendRequest(sid);
  }

  async subscribeEventTimeline(nsParts, trackName, opts = {}) {
    const sid = this.client.subscribeEventTimeline(nsParts, trackName, opts);
    if (sid !== null && sid !== undefined) {
      this.catalogStreamIds.add(sid);
      this.streamIdToTrack.set(sid, { namespace: [...nsParts], name: trackName });
    }
    return this._sendRequest(sid);
  }

  async publishEventTimeline(opts, scheduling = null) {
    if (!this.client || this.closed) return false;
    // Timeline objects use the same uni queue. Reserve space for audio and keyframes.
    if (this.transportKind === "webtransport" && this.uniQueue.length >= MAX_UNI_QUEUE_SOFT) return false;
    this.client.publishEventTimeline(opts);
    await this.flushActions(scheduling);
    return true;
  }

  async subscribeRoomCatalog(roomId) {
    const sid = this.client.subscribeRoomCatalog(roomId);
    if (sid !== null && sid !== undefined) {
      this.catalogStreamIds.add(sid);
    }
    return this._sendRequest(sid);
  }

  async unpublishTrack(streamId, {timeoutMs = 2000, drainMedia = true} = {}) {
    if (!this.client || this.closed) return false;
    const signal = this.publicationStop.signal;
    const stopped = Promise.withResolvers();
    const cancel = () => stopped.resolve(false);
    const finish = async () => {
      await this.actionChain;
      if (this.closed) return false;
      if (drainMedia) await this._waitForUniDrain(1500);
      if (!this.client || this.closed) return false;
      const ok = this.client.unpublishTrack(streamId);
      await this.flushActions();
      return ok && !this.closed;
    };
    // Bound the whole operation, including an earlier write and the final
    // FIN. An explicit close also releases any leave already in progress.
    signal.addEventListener("abort", cancel, {once: true});
    const timer = setTimeout(() => {
      this.close({notify: true, reason: "Unpublish timed out"});
    }, timeoutMs);
    try {
      return await Promise.race([finish(), stopped.promise]);
    } finally {
      clearTimeout(timer);
      signal.removeEventListener("abort", cancel);
    }
  }

  async unsubscribeTrack(streamId) {
    if (!this.client || this.closed) return false;
    this._cleanupSubStream(streamId);
    const ok = this.client.unsubscribeTrack(streamId);
    await this.flushActions();
    return ok;
  }

  // Reaffirm the existing room catalog subscription without requesting
  // media. Any control response proves the downstream path is still live.
  // A local error, a reset or a pending write is not a missing response.
  probeCatalog(streamId) {
    const writer = this.wtBidiWriters.get(streamId);
    if (this.closed || !writer || !this.catalogStreamIds.has(streamId) ||
        !this.streamIdToAlias.has(streamId)) return null;
    const before = this.wtControlReads;
    let sent = false;
    this.updatePause(streamId, false).then(ok => { sent = ok; }, () => {});
    return () => sent && !this.closed && this.wtControlReads === before &&
      this.wtBidiWriters.get(streamId) === writer && this.streamIdToAlias.has(streamId);
  }

  async updatePause(streamId, paused, requestKeyframe = false, requestedGroup = 0n) {
    if (!this.client || this.closed) return false;
    const ok = this.client.updatePause(streamId, paused, requestKeyframe, requestedGroup);
    const update = ok ? { streamId: BigInt(streamId), written: false } : null;
    const pending = update && this.qmux?.pendingUpdates;
    pending?.add(update);
    try {
      await this.flushActions(null, update);
    } finally {
      pending?.delete(update);
    }
    // This only confirms a local write. The peer responds asynchronously.
    return update?.written === true;
  }

  canSendMedia(isAudio, isKeyframe) {
    if (!this.client || this.closed) return false;
    if (this.transportKind === "webtransport") {
      if (this.uniQueue.length >= MAX_UNI_QUEUE_HARD) {
        return Boolean(isAudio || isKeyframe) && this.uniQueue.some(a => a.isVital === false);
      }
      if (!isAudio && !isKeyframe && this.uniQueue.length >= MAX_UNI_QUEUE_SOFT) {
        return false;
      }
    } else if (this.transportKind === "ws" && this.qmux && this.qmux.ws) {
      const buffered = this.qmux.ws.bufferedAmount || 0;
      if (buffered >= MAX_WS_BUFFERED_HARD) return false;
      if (!isAudio && !isKeyframe && buffered >= MAX_WS_BUFFERED_SOFT) return false;
    }
    return true;
  }

  async publishLocFrame(frameOpts) {
    if (!this.client || this.closed) return { sent: false };
    const isAudio = Boolean(frameOpts.isAudio) ||
      (frameOpts.audioLevelDbov !== undefined && frameOpts.audioLevelDbov !== null);
    const omitVideoMarking = Boolean(frameOpts.omitVideoMarking) ||
      Boolean(frameOpts.isAudio && frameOpts.omitAudioLevel);
    const isKeyframe = Boolean(frameOpts.isKeyframe);
    if (!this.canSendMedia(isAudio, isKeyframe)) {
      return { sent: false, backpressure: isAudio || isKeyframe ? "hard" : "soft" };
    }
    const payload = frameOpts.payload instanceof Uint8Array
      ? frameOpts.payload
      : new Uint8Array(frameOpts.payload || 0);
    const sendOrder = isAudio ? 100 : isKeyframe ? 50 : 10 - (frameOpts.temporalId ?? 0);
    const openRecovery = this.liveMedia && !isAudio ? frameOpts.openRecovery : null;
    if (typeof this.client.encodeLocFrameHeader === "function") {
      const header = this.client.encodeLocFrameHeader({
        trackAlias: frameOpts.trackAlias,
        groupId: frameOpts.groupId,
        objectId: frameOpts.objectId,
        payloadLen: payload.length,
        timestampUs: frameOpts.timestampUs,
        isKeyframe,
        endOfGroup: Boolean(frameOpts.endOfGroup),
        priority: frameOpts.priority ?? 0x80,
        audioLevelDbov: frameOpts.audioLevelDbov ?? null,
        omitVideoMarking,
        includeSubgroupHeader: true,
        temporalId: frameOpts.temporalId ?? 0,
        referenceFrame: frameOpts.referenceFrame === true,
      });
      const uact = {
        type: "OpenUniDataStream",
        header,
        payload,
        fin: true,
        sendOrder,
        isVital: isAudio || isKeyframe,
        cameraWrites: frameOpts.cameraWrites,
        openRecovery,
      };
      this._queueUniAction(uact, this.actionChain);
      return { sent: true };
    }
    this.client.publishLocFrame({ ...frameOpts, omitVideoMarking, returnWire: false });
    await this.flushActions({sendOrder, isVital: isAudio || isKeyframe, cameraWrites: frameOpts.cameraWrites, openRecovery});
    return { sent: true };
  }

  clockOffsetUs() {
    return this.client ? this.client.clockOffsetUs() : 0n;
  }

  close({ notify = false, reason = "", transportFailed = false } = {}) {
    if (this.closed) return;
    this.closed = true;
    this.publicationStop.abort();
    for (const ack of this.publicationAcks.values()) ack.reject(new Error("Session closed during publication"));
    this.publicationAcks.clear();
    this.rejectConnect?.(new Error(reason || "Session closed during connect"));
    this.cameraSpare?.abort().catch(() => {});
    this.cameraSpare = null;
    this.keyFec?.close();
    this.slidingFec?.close();
    this.cameraRepair?.close();
    if (this.pendingTransport) {
      try { this.pendingTransport.close(); } catch {}
      this.pendingTransport = null;
    }
    this.uniQueue.length = 0;
    this.streamIdToTrack.clear();
    this.streamIdToAlias.clear();
    this.aliasToTrack.clear();
    this.catalogStreamIds.clear();
    this.mediaTrackAliases.clear();
    this.eventTimelineTrackKeys.clear();
    this._notifyUniIdleIfDrained();
    if (this.wt) {
      try { this.wt.close(); } catch {}
      this.wt = null;
    }
    if (this.qmux) {
      this.qmux.close();
      this.qmux = null;
    }
    for (const reader of this.wtBidiReaders.values()) reader.cancel().catch(() => {});
    for (const writer of this.wtBidiWriters.values()) writer.abort().catch(() => {});
    this.wtBidiWriters.clear();
    this.wtBidiReaders.clear();
    this.wtUniReaders.clear();
    this.wtCtrlWriter = null;
    if (this.client) {
      this.client.close();
      this.client = null;
    }
    if (notify) {
      try { this.onClose(reason, {transportFailed}); } catch {}
    }
  }
}
