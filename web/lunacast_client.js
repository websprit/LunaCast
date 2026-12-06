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
  if ((b0 & 0x80) === 0) return { value: BigInt(b0), size: 1 };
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
  return { value: acc, size: len };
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

/** Fetch hex SHA-256 cert digest from LunaCast DX endpoint `/certificate.sha256`. */
export async function fetchServerCertHash(adminBaseUrl) {
  const resp = await fetch(`${adminBaseUrl.replace(/\/$/, "")}/certificate.sha256`);
  if (!resp.ok) throw new Error(`HTTP ${resp.status} fetching /certificate.sha256`);
  const hex = (await resp.text()).trim();
  const out = new Uint8Array(hex.length / 2);
  for (let i = 0; i < out.length; i++) out[i] = parseInt(hex.slice(i * 2, i * 2 + 2), 16);
  return { hex, bytes: out };
}

/** WebSocket `QMUX-v1` framing adapter matching `server/ws_qmux.mbt`. */
export class WsQmuxTransport {
  constructor(wsUrl) {
    this.wsUrl = wsUrl;
    this.ws = null;
    this.nextClientUni = 6n;
    this.onUniChunk = () => {};
    this.onBidiChunk = () => {};
    this.onStreamReset = () => {};
    this.onStopSending = () => {};
    this.onDatagram = () => {};
    this.onClose = () => {};
  }

  async connect() {
    this.ws = new WebSocket(this.wsUrl);
    this.ws.binaryType = "arraybuffer";
    await new Promise((res, rej) => {
      let settled = false;
      this.ws.onopen = () => {
        if (!settled) {
          settled = true;
          res();
        }
      };
      this.ws.onerror = () => {
        if (!settled) {
          settled = true;
          rej(new Error("WebSocket QMUX connect failed"));
        }
      };
      this.ws.onclose = () => {
        if (!settled) {
          settled = true;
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
    if (!this.ws || this.ws.readyState !== WebSocket.OPEN) return;
    const frame = concatBytes(
      new Uint8Array([QMUX_STREAM_DATA]),
      encodeQmuxVarInt(streamId),
      new Uint8Array([fin ? 1 : 0]),
      data,
    );
    this.ws.send(frame);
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
    onEvent = () => {},
  } = {}) {
    this.wasmUrl = wasmUrl;
    this.authJwt = authJwt;
    this.targetBufferMs = targetBufferMs;
    this.onEvent = onEvent;
    this.wasmMod = null;
    this.client = null;
    this.transportKind = null;
    this.negotiatedProtocol = "";
    this.wt = null;
    this.wtCtrlWriter = null;
    this.wtBidiWriters = new Map();
    this.wtUniReaders = new Map();
    this.nextServerUniId = 3n;
    this.qmux = null;
    this.actionChain = Promise.resolve();
    this.closed = false;
  }

  async connect({ mode = "auto", wtUrl = "", adminUrl = "", serverCertHashBytes = null } = {}) {
    this.wasmMod = await loadLunaCastWasm(this.wasmUrl);
    this.client = this.wasmMod.createClient({
      transport: "webtransport",
      authJwt: this.authJwt,
      targetBufferMs: this.targetBufferMs,
    });

    if (mode === "ws") {
      await this._connectWs(adminUrl);
    } else if (mode === "wt") {
      await this._connectWt(wtUrl, adminUrl, serverCertHashBytes);
    } else {
      try {
        await this._connectWt(wtUrl, adminUrl, serverCertHashBytes);
      } catch (err) {
        if (!adminUrl) throw err;
        await this._connectWs(adminUrl);
      }
    }

    // Trigger Wasm-GC MOQT `SETUP (0x2F00)` and flush `OpenControlStream`.
    this.client.startHandshake();
    await this.flushActions();
    this.drainEvents();
    return {
      transport: this.transportKind,
      protocol: this.negotiatedProtocol,
    };
  }

  async _connectWt(wtUrl, adminUrl, serverCertHashBytes) {
    const opts = { protocols: [MOQT_PROTO] };
    if (serverCertHashBytes) {
      opts.serverCertificateHashes = [{ algorithm: "sha-256", value: serverCertHashBytes }];
    } else if (adminUrl) {
      try {
        const cert = await fetchServerCertHash(adminUrl);
        opts.serverCertificateHashes = [{ algorithm: "sha-256", value: cert.bytes }];
      } catch {
        // Allow system CA certificates if `/certificate.sha256` is not exposed.
      }
    }
    const wt = new WebTransport(wtUrl, opts);
    await wt.ready;
    this.wt = wt;
    this.transportKind = "webtransport";
    this.negotiatedProtocol = wt.protocol || MOQT_PROTO;

    wt.closed
      .then(() => {
        if (!this.closed) this.close();
      })
      .catch(() => {
        if (!this.closed) this.close();
      });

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
            this.flushActions();
          }
        }
      })().catch(() => {});
    }
  }

  _pumpWtUniStream(streamId, readable) {
    (async () => {
      const r = readable.getReader();
      this.wtUniReaders.set(streamId, r);
      try {
        while (!this.closed) {
          const { value, done } = await r.read();
          if (done) {
            if (!this.closed && this.client) {
              this.client.onUniData(streamId, new Uint8Array(0), true, this._nowUs());
              this.drainEvents();
              this.flushActions();
            }
            break;
          }
          if (!this.closed && this.client) {
            this.client.onUniData(streamId, value, false, this._nowUs());
            this.drainEvents();
            this.flushActions();
          }
        }
      } catch (err) {
        if (!this.closed && this.client) {
          const resetCode = err && typeof err.streamErrorCode === "number" ? BigInt(err.streamErrorCode >>> 0) : 0n;
          this.client.onStreamReset(streamId, resetCode);
          this.drainEvents();
          this.flushActions();
        }
      } finally {
        this.wtUniReaders.delete(streamId);
      }
    })();
  }

  _pumpWtBidiReadable(streamId, readable) {
    (async () => {
      const r = readable.getReader();
      try {
        while (!this.closed) {
          const { value, done } = await r.read();
          if (done) {
            if (!this.closed && this.client) {
              this.client.onBidiData(streamId, new Uint8Array(0), true);
              this.drainEvents();
              this.flushActions();
            }
            break;
          }
          if (!this.closed && this.client) {
            this.client.onBidiData(streamId, value, false);
            this.drainEvents();
            this.flushActions();
          }
        }
      } catch (err) {
        this.wtBidiWriters.delete(streamId);
        if (!this.closed && this.client) {
          const resetCode = err && typeof err.streamErrorCode === "number" ? BigInt(err.streamErrorCode >>> 0) : 0n;
          this.client.onStreamReset(streamId, resetCode);
          this.drainEvents();
          this.flushActions();
        }
      }
    })();
  }

  async _connectWs(adminUrl) {
    const wsUrl = adminUrl.replace(/^http/, "ws").replace(/\/$/, "") + "/ws";
    const qmux = new WsQmuxTransport(wsUrl);
    await qmux.connect();
    this.qmux = qmux;
    this.transportKind = "ws";
    this.negotiatedProtocol = "qmux-v1";
    qmux.onUniChunk = (sid, chunk, fin) => {
      if (this.closed || !this.client) return;
      this.client.onUniData(sid, chunk, fin, this._nowUs());
      this.drainEvents();
      this.flushActions();
    };
    qmux.onBidiChunk = (sid, chunk, fin) => {
      if (this.closed || !this.client) return;
      this.client.onBidiData(sid, chunk, fin);
      this.drainEvents();
      this.flushActions();
    };
    qmux.onStreamReset = (sid, code) => {
      if (this.closed || !this.client) return;
      this.client.onStreamReset(sid, code);
      this.drainEvents();
      this.flushActions();
    };
    qmux.onStopSending = (sid, code) => {
      if (this.closed || !this.client) return;
      this.client.onStopSending(sid, code);
      this.drainEvents();
      this.flushActions();
    };
    qmux.onDatagram = (dg) => {
      if (this.closed || !this.client) return;
      this.client.onDatagram(dg, this._nowUs());
      this.drainEvents();
      this.flushActions();
    };
    qmux.onClose = () => {
      if (!this.closed) this.close();
    };
  }

  _nowUs() {
    return BigInt(Math.floor(performance.now() * 1000));
  }

  flushActions() {
    if (this.closed || !this.client) return this.actionChain;
    const actions = this.client.pollActions();
    if (actions.length === 0) return this.actionChain;
    this.actionChain = this.actionChain
      .then(async () => {
        for (const act of actions) {
          if (this.closed) break;
          await this._execAction(act);
        }
      })
      .catch(() => {});
    return this.actionChain;
  }

  async _execAction(act) {
    if (this.transportKind === "webtransport" && this.wt) {
      if (act.type === "OpenControlStream") {
        if (!this.wtCtrlWriter) {
          const u = await this.wt.createUnidirectionalStream();
          this.wtCtrlWriter = u.getWriter();
        }
        await this.wtCtrlWriter.write(act.data);
      } else if (act.type === "WriteStream") {
        let writer = this.wtBidiWriters.get(act.streamId);
        if (!writer) {
          const bidi = await this.wt.createBidirectionalStream();
          writer = bidi.writable.getWriter();
          this.wtBidiWriters.set(act.streamId, writer);
          this._pumpWtBidiReadable(act.streamId, bidi.readable);
        }
        if (act.data.length > 0) await writer.write(act.data);
        if (act.fin) {
          await writer.close();
          this.wtBidiWriters.delete(act.streamId);
        }
      } else if (act.type === "OpenUniDataStream") {
        const u = await this.wt.createUnidirectionalStream();
        const w = u.getWriter();
        if (act.data.length > 0) await w.write(act.data);
        if (act.fin) await w.close();
      } else if (act.type === "ResetStream") {
        const w = this.wtBidiWriters.get(act.streamId);
        if (w) {
          const code32 = Number(BigInt.asUintN(32, act.code));
          await w.abort(code32).catch(() => {});
          this.wtBidiWriters.delete(act.streamId);
        }
      } else if (act.type === "StopSending") {
        const r = this.wtUniReaders.get(act.streamId);
        if (r) {
          const code32 = Number(BigInt.asUintN(32, act.code));
          await r.cancel(code32).catch(() => {});
          this.wtUniReaders.delete(act.streamId);
        }
      } else if (act.type === "CloseSession") {
        const code32 = Number(BigInt.asUintN(32, act.code));
        this.wt.close({ closeCode: code32, reason: act.reason });
      }
    } else if (this.transportKind === "ws" && this.qmux) {
      if (act.type === "OpenControlStream") {
        this.qmux.sendStreamData(2n, act.data, false);
      } else if (act.type === "WriteStream") {
        this.qmux.sendStreamData(act.streamId, act.data, act.fin);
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

  drainEvents() {
    if (this.closed || !this.client) return;
    const events = this.client.pollEvents();
    for (const ev of events) {
      this.onEvent(ev);
    }
  }

  async publishTrack(nsParts, trackName, trackAlias = 0n) {
    const sid = this.client.publishTrack(nsParts, trackName, trackAlias);
    await this.flushActions();
    return sid;
  }

  async subscribeTrack(nsParts, trackName, opts = {}) {
    const sid = this.client.subscribeTrack(nsParts, trackName, opts);
    await this.flushActions();
    return sid;
  }

  async subscribeRoomCatalog(roomId) {
    const sid = this.client.subscribeRoomCatalog(roomId);
    await this.flushActions();
    return sid;
  }

  async updatePause(streamId, paused, requestKeyframe = false) {
    const ok = this.client.updatePause(streamId, paused, requestKeyframe);
    await this.flushActions();
    return ok;
  }

  async publishLocFrame(frameOpts) {
    this.client.publishLocFrame(frameOpts);
    await this.flushActions();
  }

  clockOffsetUs() {
    return this.client ? this.client.clockOffsetUs() : 0n;
  }

  close() {
    this.closed = true;
    if (this.wt) {
      try { this.wt.close(); } catch {}
      this.wt = null;
    }
    if (this.qmux) {
      this.qmux.close();
      this.qmux = null;
    }
    this.wtBidiWriters.clear();
    this.wtUniReaders.clear();
    this.wtCtrlWriter = null;
    if (this.client) {
      this.client.close();
      this.client = null;
    }
  }
}
