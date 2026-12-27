// Zero-server in-browser MOQT draft-23 loopback relay wiring two real
// MoonBit Wasm-GC `WasmLunaClient` instances (Publisher & Subscriber)
// together with RFC 9605 SFrame WebCrypto (`web/e2ee_crypto.js`).
// Runs identically in modern browsers and Node.js (>= 22).

import { loadLunaCastWasm } from "./lunacast_wasm.js";
import {
  createRoomE2eeContext,
  decodeSFrameHeader,
  E2EE_EPOCH_EVENT_TYPE,
  SFRAME_SUITE_AES_128_GCM_SHA256_128,
} from "./e2ee_crypto.js";

const te = new TextEncoder();
const td = new TextDecoder();

export const MOQT_MSG_SUBSCRIBE = 0x03n;
export const MOQT_MSG_SUBSCRIBE_OK = 0x04n;
export const MOQT_MSG_REQUEST_OK = 0x07n;
export const MOQT_MSG_PUBLISH_DONE = 0x0bn;
export const MOQT_MSG_PUBLISH = 0x1dn;
export const MOQT_MSG_SETUP = 0x2f00n;

export const MOQT_RESET_BARGE_IN = 0x10n;

/**
 * Encode an unsigned integer using MOQT draft-23 §8.1 `vi64` (leading-ones length prefix).
 */
export function encodeVi64(value) {
  const v = typeof value === "bigint" ? value : BigInt(value);
  if (v < 0n || v > 0xffff_ffff_ffff_ffffn) {
    throw new RangeError(`vi64 out of range: ${value}`);
  }
  if (v <= 0x7fn) return Uint8Array.of(Number(v));
  if (v <= 0x3fffn) {
    return Uint8Array.of(0x80 | Number(v >> 8n), Number(v & 0xffn));
  }
  if (v <= 0x1f_ffffn) {
    return Uint8Array.of(
      0xc0 | Number(v >> 16n),
      Number((v >> 8n) & 0xffn),
      Number(v & 0xffn),
    );
  }
  if (v <= 0x0fff_ffffn) {
    return Uint8Array.of(
      0xe0 | Number(v >> 24n),
      Number((v >> 16n) & 0xffn),
      Number((v >> 8n) & 0xffn),
      Number(v & 0xffn),
    );
  }
  if (v <= 0x07_ffff_ffffn) {
    return Uint8Array.of(
      0xf0 | Number(v >> 32n),
      Number((v >> 24n) & 0xffn),
      Number((v >> 16n) & 0xffn),
      Number((v >> 8n) & 0xffn),
      Number(v & 0xffn),
    );
  }
  const out = new Uint8Array(9);
  out[0] = 0xff;
  for (let i = 0; i < 8; i++) {
    out[1 + i] = Number((v >> BigInt((7 - i) * 8)) & 0xffn);
  }
  return out;
}

/**
 * Decode one MOQT draft-23 §8.1 `vi64` starting at `offset`.
 * Returns `{ value: bigint, nextOff: number }` or `null` if truncated.
 */
export function decodeVi64(u8, offset = 0) {
  if (offset >= u8.length) return null;
  const b0 = u8[offset];
  let ones = 0;
  for (let bit = 7; bit >= 0; bit--) {
    if ((b0 & (1 << bit)) !== 0) ones++;
    else break;
  }
  const size = ones === 8 ? 9 : ones + 1;
  if (offset + size > u8.length) return null;
  if (size === 1) return { value: BigInt(b0), nextOff: offset + 1 };
  if (size === 9) {
    let acc = 0n;
    for (let i = 1; i < 9; i++) acc = (acc << 8n) | BigInt(u8[offset + i]);
    return { value: acc, nextOff: offset + 9 };
  }
  const mask = (1 << (7 - ones)) - 1;
  let acc = BigInt(b0 & mask);
  for (let i = 1; i < size; i++) {
    acc = (acc << 8n) | BigInt(u8[offset + i]);
  }
  return { value: acc, nextOff: offset + size };
}

export function concatBytes(...chunks) {
  let total = 0;
  for (const c of chunks) total += c.length;
  const out = new Uint8Array(total);
  let off = 0;
  for (const c of chunks) {
    out.set(c, off);
    off += c.length;
  }
  return out;
}

export function formatHex(bytes, maxBytes = 40) {
  const n = Math.min(bytes.length, maxBytes);
  const parts = [];
  for (let i = 0; i < n; i++) {
    parts.push(bytes[i].toString(16).padStart(2, "0"));
  }
  return bytes.length > maxBytes
    ? `${parts.join(" ")} ... (+${bytes.length - maxBytes} B)`
    : parts.join(" ");
}

function trackKey(nsParts, name) {
  return `${nsParts.join("/")}/${name}`;
}

function decodeFullTrackName(u8, offset) {
  const nsCount = decodeVi64(u8, offset);
  if (!nsCount) return null;
  let off = nsCount.nextOff;
  const ns = [];
  for (let i = 0n; i < nsCount.value; i++) {
    const fLen = decodeVi64(u8, off);
    if (!fLen) return null;
    off = fLen.nextOff;
    const len = Number(fLen.value);
    if (off + len > u8.length) return null;
    ns.push(td.decode(u8.subarray(off, off + len)));
    off += len;
  }
  const nLen = decodeVi64(u8, off);
  if (!nLen) return null;
  off = nLen.nextOff;
  const len = Number(nLen.value);
  if (off + len > u8.length) return null;
  const name = td.decode(u8.subarray(off, off + len));
  off += len;
  return { ns, name, key: trackKey(ns, name), nextOff: off };
}

function encodeControlFrame(msgType, body) {
  return concatBytes(encodeVi64(msgType), encodeVi64(body.length), body);
}

function encodeServerSetup() {
  // SETUP (0x2F00) with empty Setup Options KVP list
  return encodeControlFrame(MOQT_MSG_SETUP, new Uint8Array(0));
}

function encodeRequestOk() {
  // REQUEST_OK (0x07): param_count = 0, empty track_properties
  return encodeControlFrame(MOQT_MSG_REQUEST_OK, Uint8Array.of(0x00));
}

function encodeSubscribeOk(trackAlias) {
  // SUBSCRIBE_OK (0x04): vi64(track_alias), param_count = 0, empty track_properties
  return encodeControlFrame(
    MOQT_MSG_SUBSCRIBE_OK,
    concatBytes(encodeVi64(trackAlias), Uint8Array.of(0x00)),
  );
}

function encodeCatalogSubgroupObject(trackAlias, groupId, objectId, jsonText) {
  const payload = te.encode(jsonText);
  // SUBGROUP_HEADER: 0x10 | 0x01(has_properties) | 0x08(end_of_group) | 0x40(first_object) = 0x59
  // SubgroupIdMode::Zero, explicit priority byte 0x20
  const hdr = concatBytes(
    encodeVi64(0x59n),
    encodeVi64(trackAlias),
    encodeVi64(groupId),
    Uint8Array.of(0x20),
  );
  // Object: delta = objectId (first object), props_len = 0, payload_len, payload
  const obj = concatBytes(
    encodeVi64(objectId),
    encodeVi64(0n),
    encodeVi64(payload.length),
    payload,
  );
  return concatBytes(hdr, obj);
}

function parseSubgroupHeaderAlias(wire) {
  const t = decodeVi64(wire, 0);
  if (!t || t.value >= 0x80n || (t.value & 0x10n) === 0n) return null;
  const alias = decodeVi64(wire, t.nextOff);
  if (!alias) return null;
  const group = decodeVi64(wire, alias.nextOff);
  if (!group) return null;
  return {
    streamType: t.value,
    aliasStart: t.nextOff,
    aliasEnd: alias.nextOff,
    trackAlias: alias.value,
    groupId: group.value,
  };
}

function rewriteSubgroupAlias(wire, newAlias) {
  const parsed = parseSubgroupHeaderAlias(wire);
  if (!parsed) return null;
  return {
    ...parsed,
    wire: concatBytes(
      wire.subarray(0, parsed.aliasStart),
      encodeVi64(newAlias),
      wire.subarray(parsed.aliasEnd),
    ),
  };
}

function buildDemoCatalogJson(roomId, publisherUid, e2eeEnabled, catalogVersion = 1) {
  const ns = `room/${roomId}/${publisherUid}`;
  const videoTrack = {
    name: "video-720p",
    namespace: ns,
    packaging: "loc",
    isLive: true,
    role: "video",
    codec: "avc1.42001f",
    width: 1280,
    height: 720,
    framerate: 30,
    bitrate: 1500000,
    altGroup: 1,
  };
  const audioTrack = {
    name: "audio-opus",
    namespace: ns,
    packaging: "loc",
    isLive: true,
    role: "audio",
    codec: "opus",
    samplerate: 48000,
    channelConfig: "2",
    bitrate: 64000,
  };
  if (e2eeEnabled) {
    videoTrack.encryptionScheme = "sframe";
    videoTrack.cipherSuite = "AES_128_GCM_SHA256_128";
    audioTrack.encryptionScheme = "sframe";
    audioTrack.cipherSuite = "AES_128_GCM_SHA256_128";
  }
  const eventsTrack = {
    name: "agent-events",
    namespace: ns,
    packaging: "eventtimeline",
    isLive: true,
    role: "data",
    eventType: "lunacast.playground.v1",
  };
  return JSON.stringify({
    version: "draft-02",
    generatedAt: Date.now() + catalogVersion,
    tracks: [videoTrack, audioTrack, eventsTrack],
  });
}

/**
 * Full in-browser sandbox hosting two live MoonBit Wasm-GC `WasmLunaClient` instances
 * (Publisher & Subscriber) connected via a zero-copy alias-translating MOQT draft-23
 * loopback relay and optional RFC 9605 SFrame WebCrypto E2EE.
 */
export class PlaygroundSandbox {
  constructor({
    roomId = "wasm-sandbox",
    publisherUid = "alice",
    onWireFrame = null,
    onEvent = null,
  } = {}) {
    this.roomId = roomId;
    this.publisherUid = publisherUid;
    this.ns = ["room", roomId, publisherUid];
    this.catalogTrackKey = trackKey(["lunacast", "v1", "room", roomId], "catalog");
    this.onWireFrame = onWireFrame;
    this.onEvent = onEvent;

    this.mod = null;
    this.publisher = null;
    this.subscriber = null;

    this.pubAliasToKey = new Map(); // bigint -> string
    this.subKeyToAlias = new Map(); // string -> bigint
    this.nextSubAlias = 101n;
    this.nextRelayUniSid = 7n; // server uni stream IDs: 3 (SETUP), 7, 11, 15...
    this.catalogGroupId = 1n;

    this.videoGroupId = 1n;
    this.videoObjectId = 0n;
    this.audioGroupId = 1n;
    this.audioObjectId = 0n;
    this.eventGroupId = 1n;
    this.eventObjectId = 0n;
    this.clockOriginUs = BigInt(Date.now()) * 1000n;
    this.simTimeUs = 0n;

    // E2EE state (zero-knowledge relay: relay NEVER sees pubE2ee or subE2ee)
    this.e2eeEnabled = false;
    this.passphrase = "luna-demo-sframe-2026";
    this.pubE2ee = null;
    this.subE2ee = null;
    this.pubVideoEnc = null;
    this.pubAudioEnc = null;
    this.lastEncryptedVideoWire = null;
    this.lastEncryptedVideoMeta = null;

    this.catalogTracks = [];
    this.wireLog = [];
    this.stats = {
      handshakeComplete: false,
      videoTx: 0,
      videoRx: 0,
      audioTx: 0,
      audioRx: 0,
      eventsTx: 0,
      eventsRx: 0,
      subgroupsAborted: 0,
      e2eeEncrypted: 0,
      e2eeDecrypted: 0,
      tamperRejected: 0,
      replayRejected: 0,
      droppedDeltaFrames: 0,
      wireBytesRelayed: 0,
      lastSlewOffsetUs: 0n,
      lastScheduleDelayUs: 0n,
      lastAudioDbov: null,
      lastSframeKid: null,
      lastSframeCtr: null,
    };
  }

  _logWire(direction, kind, bytes, detail = "") {
    const entry = {
      seq: this.wireLog.length + 1,
      tsMs: Date.now(),
      direction,
      kind,
      byteLength: bytes.length,
      hex: formatHex(bytes, 36),
      detail,
    };
    this.wireLog.push(entry);
    if (this.wireLog.length > 120) this.wireLog.shift();
    if (this.onWireFrame) this.onWireFrame(entry);
  }

  _emit(ev) {
    if (this.onEvent) this.onEvent(ev);
  }

  _allocRelayUniSid() {
    const sid = this.nextRelayUniSid;
    this.nextRelayUniSid += 4n;
    return sid;
  }

  _nowUs() {
    this.simTimeUs += 33_333n;
    return this.clockOriginUs + this.simTimeUs;
  }

  async init(wasmSource = "./lunacast_wasm.wasm") {
    this.mod = await loadLunaCastWasm(wasmSource);
    this.publisher = this.mod.createClient({ transport: "webtransport", targetBufferMs: 60 });
    this.subscriber = this.mod.createClient({ transport: "webtransport", targetBufferMs: 60 });

    // 1. MOQT draft-23 SETUP handshake for both real Wasm-GC clients
    this.publisher.startHandshake();
    this.subscriber.startHandshake();
    this._pumpClientActions("publisher", this.publisher);
    this._pumpClientActions("subscriber", this.subscriber);

    const pubEvents = this.publisher.pollEvents();
    const subEvents = this.subscriber.pollEvents();
    const pubConn = pubEvents.some((e) => e.type === "Connected");
    const subConn = subEvents.some((e) => e.type === "Connected");
    this.stats.handshakeComplete = pubConn && subConn;
    for (const e of [...pubEvents, ...subEvents]) this._emit({ peer: "setup", ...e });

    // 2. Publisher announces 3 live tracks (video, audio, eventtimeline)
    this.publisher.publishTrack(this.ns, "video-720p", 1n);
    this.publisher.publishTrack(this.ns, "audio-opus", 2n);
    this.publisher.publishTrack(this.ns, "agent-events", 3n);
    this._pumpClientActions("publisher", this.publisher);
    for (const e of this.publisher.pollEvents()) this._emit({ peer: "publisher", ...e });

    // 3. Subscriber subscribes to MSF Room Catalog + all 3 tracks
    this.subscriber.subscribeRoomCatalog(this.roomId);
    this.subscriber.subscribeTrack(this.ns, "video-720p");
    this.subscriber.subscribeTrack(this.ns, "audio-opus");
    this.subscriber.subscribeEventTimeline(this.ns, "agent-events");
    this._pumpClientActions("subscriber", this.subscriber);
    await this._drainSubscriberEvents();

    return {
      handshakeComplete: this.stats.handshakeComplete,
      catalogCount: this.catalogTracks.length,
    };
  }

  _pumpClientActions(role, client, { tamperBit = false, dropFrame = false } = {}) {
    const actions = client.pollActions();
    for (const act of actions) {
      if (act.type === "OpenControlStream") {
        this._logWire(`${role} -> relay`, "SETUP (0x2F00)", act.data, "MOQT draft-23 Client SETUP");
        const srvSetup = encodeServerSetup();
        this._logWire(`relay -> ${role}`, "SETUP (0x2F00)", srvSetup, "MOQT draft-23 Server SETUP");
        client.onUniData(3n, srvSetup, false);
      } else if (act.type === "WriteStream") {
        this._handleBidiControl(role, client, act.streamId, act.data);
      } else if (act.type === "OpenUniDataStream") {
        this._forwardPublisherSubgroup(act.data, act.fin, { tamperBit, dropFrame });
      }
    }
  }

  _handleBidiControl(role, client, streamId, data) {
    const t = decodeVi64(data, 0);
    if (!t) return;
    const len = decodeVi64(data, t.nextOff);
    if (!len) return;
    const bodyStart = len.nextOff;
    const body = data.subarray(bodyStart, bodyStart + Number(len.value));

    if (t.value === MOQT_MSG_PUBLISH) {
      const reqId = decodeVi64(body, 0);
      if (!reqId) return;
      const tr = decodeFullTrackName(body, reqId.nextOff);
      if (!tr) return;
      const alias = decodeVi64(body, tr.nextOff);
      if (!alias) return;
      this.pubAliasToKey.set(alias.value, tr.key);
      this._logWire(
        `${role} -> relay`,
        "PUBLISH (0x1D)",
        data,
        `track=${tr.key} pubAlias=${alias.value}`,
      );
      const okWire = encodeRequestOk();
      this._logWire(`relay -> ${role}`, "REQUEST_OK (0x07)", okWire, `stream=${streamId}`);
      client.onBidiData(streamId, okWire, false);
    } else if (t.value === MOQT_MSG_SUBSCRIBE) {
      const reqId = decodeVi64(body, 0);
      if (!reqId) return;
      const tr = decodeFullTrackName(body, reqId.nextOff);
      if (!tr) return;
      const subAlias = this.nextSubAlias++;
      this.subKeyToAlias.set(tr.key, subAlias);
      this._logWire(
        `${role} -> relay`,
        "SUBSCRIBE (0x03)",
        data,
        `track=${tr.key}`,
      );
      const okWire = encodeSubscribeOk(subAlias);
      this._logWire(
        `relay -> ${role}`,
        "SUBSCRIBE_OK (0x04)",
        okWire,
        `track=${tr.key} subAlias=${subAlias}`,
      );
      client.onBidiData(streamId, okWire, false);

      if (tr.key === this.catalogTrackKey) {
        this._pushCatalogSnapshot();
      }
    }
  }

  _pushCatalogSnapshot() {
    const subAlias = this.subKeyToAlias.get(this.catalogTrackKey);
    if (subAlias === undefined) return;
    const gid = this.catalogGroupId++;
    const json = buildDemoCatalogJson(this.roomId, this.publisherUid, this.e2eeEnabled, Number(gid));
    const wire = encodeCatalogSubgroupObject(subAlias, gid, 0n, json);
    const uniSid = this._allocRelayUniSid();
    this._logWire(
      "relay -> subscriber",
      "MSF CATALOG (Subgroup)",
      wire,
      `group=${gid} tracks=3 e2ee=${this.e2eeEnabled}`,
    );
    this.subscriber.onUniData(uniSid, wire, true, this._nowUs());
  }

  _forwardPublisherSubgroup(wire, fin, { tamperBit = false, dropFrame = false } = {}) {
    const parsed = parseSubgroupHeaderAlias(wire);
    if (!parsed) return;
    const key = this.pubAliasToKey.get(parsed.trackAlias);
    if (!key) return;
    const subAlias = this.subKeyToAlias.get(key);
    if (subAlias === undefined) return;

    this._logWire(
      "publisher -> relay",
      "SUBGROUP_OBJ",
      wire,
      `track=${key} pubAlias=${parsed.trackAlias} group=${parsed.groupId}`,
    );

    if (dropFrame) {
      this.stats.droppedDeltaFrames += 1;
      this._logWire(
        "relay [SHED]",
        "TID>0 PACER DROP",
        wire.subarray(0, Math.min(16, wire.length)),
        `Congestion shedding dropped non-keyframe on ${key}`,
      );
      this._emit({ peer: "relay", type: "FrameShed", track: key, groupId: parsed.groupId });
      return;
    }

    const remapped = rewriteSubgroupAlias(wire, subAlias);
    if (!remapped) return;
    let outWire = remapped.wire;
    if (tamperBit && outWire.length > 4) {
      // Flip 1 bit in the final byte (AEAD GCM authentication tag) to prove zero-trust detection!
      outWire = new Uint8Array(outWire);
      outWire[outWire.length - 1] ^= 0x01;
      this._logWire(
        "relay [TAMPER]",
        "BIT-FLIP INJECTED",
        outWire,
        `Flipped 1 bit in AEAD tag on ${key} (subAlias=${subAlias})`,
      );
    } else {
      this._logWire(
        "relay -> subscriber",
        "SUBGROUP_OBJ",
        outWire,
        `alias ${parsed.trackAlias} -> ${subAlias} (${outWire.length} B)`,
      );
    }

    this.stats.wireBytesRelayed += outWire.length;
    const uniSid = this._allocRelayUniSid();
    this.subscriber.onUniData(uniSid, outWire, fin, this._nowUs());
  }

  async _drainSubscriberEvents() {
    const events = this.subscriber.pollEvents();
    const processed = [];
    for (const ev of events) {
      if (ev.type === "CatalogUpdated") {
        this.catalogTracks = ev.tracks;
        this._emit({ peer: "subscriber", ...ev });
        processed.push(ev);
      } else if (ev.type === "EventTimelineUpdated") {
        this.stats.eventsRx += 1;
        this._emit({ peer: "subscriber", ...ev });
        processed.push(ev);
      } else if (ev.type === "SubgroupAborted") {
        this.stats.subgroupsAborted += 1;
        this._emit({ peer: "subscriber", ...ev });
        processed.push(ev);
      } else if (ev.type === "MediaFrame") {
        const kind = ev.track.name.startsWith("audio") ? "audio" : "video";
        if (kind === "audio") {
          this.stats.audioRx += 1;
          this.stats.lastAudioDbov = ev.audioLevelDbov;
        } else {
          this.stats.videoRx += 1;
        }
        this.stats.lastSlewOffsetUs = this.subscriber.clockOffsetUs();
        if (ev.schedule.kind === "RenderAt") {
          this.stats.lastScheduleDelayUs = ev.schedule.delayUs;
        }

        let decryptedText = null;
        let e2eeError = null;
        let sframeHeader = null;
        if (this.e2eeEnabled && this.subE2ee) {
          try {
            sframeHeader = decodeSFrameHeader(ev.payload, { strictCanonical: true });
            this.stats.lastSframeKid = sframeHeader.kid;
            this.stats.lastSframeCtr = sframeHeader.ctr;
            const plain = await this.subE2ee.decryptFrame(
              ev.payload,
              this.publisherUid,
              kind,
              ev.groupId,
              ev.objectId,
              ev.isKeyframe,
            );
            this.stats.e2eeDecrypted += 1;
            decryptedText = td.decode(plain);
          } catch (err) {
            e2eeError = String(err.message || err);
            if (/replay/i.test(e2eeError)) {
              this.stats.replayRejected += 1;
            } else {
              this.stats.tamperRejected += 1;
            }
          }
        } else {
          decryptedText = td.decode(ev.payload);
        }

        const enriched = {
          peer: "subscriber",
          ...ev,
          kind,
          decryptedText,
          e2eeError,
          sframeHeader,
          clockOffsetUs: this.stats.lastSlewOffsetUs,
        };
        this._emit(enriched);
        processed.push(enriched);
      } else {
        this._emit({ peer: "subscriber", ...ev });
        processed.push(ev);
      }
    }
    return processed;
  }

  async setE2eeEnabled(enabled, passphrase = this.passphrase) {
    this.e2eeEnabled = Boolean(enabled);
    if (passphrase) this.passphrase = passphrase;
    if (this.e2eeEnabled) {
      this.pubE2ee = await createRoomE2eeContext(this.roomId, this.passphrase, {
        cipherSuite: SFRAME_SUITE_AES_128_GCM_SHA256_128,
        antiReplay: true,
        epoch: 0,
      });
      this.subE2ee = await createRoomE2eeContext(this.roomId, this.passphrase, {
        cipherSuite: SFRAME_SUITE_AES_128_GCM_SHA256_128,
        antiReplay: true,
        epoch: 0,
      });
      this.pubVideoEnc = this.pubE2ee.createStreamEncryptor(this.publisherUid, "video");
      this.pubAudioEnc = this.pubE2ee.createStreamEncryptor(this.publisherUid, "audio");
      this.lastEncryptedVideoWire = null;
      this.lastEncryptedVideoMeta = null;
    } else {
      this.pubE2ee = null;
      this.subE2ee = null;
      this.pubVideoEnc = null;
      this.pubAudioEnc = null;
      this.lastEncryptedVideoWire = null;
      this.lastEncryptedVideoMeta = null;
    }
    if (this.subscriber) {
      this._pushCatalogSnapshot();
      await this._drainSubscriberEvents();
    }
    return this.getE2eeState();
  }

  getE2eeState() {
    return {
      enabled: this.e2eeEnabled,
      epoch: this.pubE2ee ? this.pubE2ee.epoch : 0,
      fingerprintHex: this.pubE2ee ? this.pubE2ee.fingerprintHex : "disabled",
      cipherSuite: this.pubE2ee ? this.pubE2ee.cipherSuiteName : "none",
    };
  }

  async rotatePassphrase(newPassphrase) {
    if (!this.e2eeEnabled || !this.pubE2ee || !this.subE2ee) {
      throw new Error("Enable RFC 9605 SFrame E2EE before rotating passphrase");
    }
    const clean = String(newPassphrase || "").trim();
    if (!clean) throw new Error("Passphrase must not be empty");
    this.passphrase = clean;
    const nextEpoch = await this.pubE2ee.rotatePassphrase(clean, { graceMs: 10_000 });
    await this.subE2ee.rotatePassphrase(clean, { graceMs: 10_000 });
    this.pubVideoEnc = this.pubE2ee.createStreamEncryptor(this.publisherUid, "video");
    this.pubAudioEnc = this.pubE2ee.createStreamEncryptor(this.publisherUid, "audio");
    this.lastEncryptedVideoWire = null;
    this.lastEncryptedVideoMeta = null;
    await this.sendEventTimeline({
      eventType: E2EE_EPOCH_EVENT_TYPE,
      epoch: nextEpoch,
      scheme: "sframe",
      key_delivery: "passphrase-pcs",
      fingerprint: this.pubE2ee.fingerprintHex,
      grace_ms: 10_000,
    });
    return this.getE2eeState();
  }

  async rotateEpoch() {
    if (!this.e2eeEnabled || !this.pubE2ee || !this.subE2ee) {
      throw new Error("Enable RFC 9605 SFrame E2EE before rotating epochs");
    }
    const nextEpoch = await this.pubE2ee.rotateRatchet({ steps: 1, graceMs: 10_000 });
    await this.subE2ee.rotateRatchet({ steps: 1, graceMs: 10_000 });
    this.pubVideoEnc = this.pubE2ee.createStreamEncryptor(this.publisherUid, "video");
    this.pubAudioEnc = this.pubE2ee.createStreamEncryptor(this.publisherUid, "audio");

    // Emit a real zero-knowledge `lunacast.e2ee.epoch.v1` EventTimeline record (never carries keys!)
    await this.sendEventTimeline({
      eventType: E2EE_EPOCH_EVENT_TYPE,
      epoch: nextEpoch,
      scheme: "sframe",
      key_delivery: "ratchet",
      fingerprint: this.pubE2ee.fingerprintHex,
      grace_ms: 10_000,
    });
    return this.getE2eeState();
  }

  async sendVideoFrame({ isKeyframe = true, tamperBit = false, dropIfDelta = false, label = "" } = {}) {
    if (isKeyframe) {
      this.videoGroupId += 1n;
      this.videoObjectId = 0n;
    } else {
      this.videoObjectId += 1n;
    }
    const gid = this.videoGroupId;
    const oid = this.videoObjectId;
    const plainText =
      label ||
      `H264-${isKeyframe ? "IDR" : "P"}-NALU[g=${gid},o=${oid},ts=${this.simTimeUs}us]`;
    const plainBytes = te.encode(plainText);
    let payload = plainBytes;
    if (this.e2eeEnabled && this.pubVideoEnc) {
      payload = await this.pubVideoEnc(plainBytes, gid, oid, isKeyframe);
      this.stats.e2eeEncrypted += 1;
      if (!tamperBit && !(dropIfDelta && !isKeyframe)) {
        this.lastEncryptedVideoWire = payload;
        this.lastEncryptedVideoMeta = { groupId: gid, objectId: oid, isKeyframe };
      }
    }
    const tsUs = this._nowUs();
    this.publisher.publishLocFrame({
      trackAlias: 1n,
      groupId: gid,
      objectId: oid,
      payload,
      timestampUs: tsUs,
      isKeyframe,
      endOfGroup: false,
      priority: isKeyframe ? 0x40 : 0x90,
      audioLevelDbov: null,
      returnWire: false,
    });
    this.stats.videoTx += 1;
    const shouldDrop = dropIfDelta && !isKeyframe;
    this._pumpClientActions("publisher", this.publisher, { tamperBit, dropFrame: shouldDrop });
    const events = await this._drainSubscriberEvents();
    return {
      groupId: gid,
      objectId: oid,
      isKeyframe,
      dropped: shouldDrop,
      events,
    };
  }

  async simulateReplayAttack() {
    if (!this.e2eeEnabled) {
      throw new Error("Enable RFC 9605 SFrame E2EE before simulating a replay attack");
    }
    if (!this.lastEncryptedVideoWire || !this.lastEncryptedVideoMeta) {
      await this.sendVideoFrame({ isKeyframe: true, label: "E2EE-Seed-Frame" });
    }
    const { groupId, objectId, isKeyframe } = this.lastEncryptedVideoMeta;
    const tsUs = this._nowUs();
    this.publisher.publishLocFrame({
      trackAlias: 1n,
      groupId,
      objectId,
      payload: this.lastEncryptedVideoWire,
      timestampUs: tsUs,
      isKeyframe,
      endOfGroup: false,
      priority: 0x40,
      returnWire: false,
    });
    this._pumpClientActions("publisher", this.publisher);
    const events = await this._drainSubscriberEvents();
    return events;
  }

  async sendAudioFrame({ dbov = 18, label = "" } = {}) {
    this.audioGroupId += 1n;
    const gid = this.audioGroupId;
    const oid = 0n;
    const clampedDbov = Math.max(0, Math.min(127, Math.round(Number(dbov))));
    const plainText = label || `OPUS-20ms[g=${gid},o=${oid},dbov=-${clampedDbov}]`;
    const plainBytes = te.encode(plainText);
    let payload = plainBytes;
    // Matches LunaCast production E2EE privacy guarantee: omit cleartext LOC audio level when E2EE is ON!
    const wireDbov = this.e2eeEnabled ? null : clampedDbov;
    if (this.e2eeEnabled && this.pubAudioEnc) {
      payload = await this.pubAudioEnc(plainBytes, gid, oid, true);
      this.stats.e2eeEncrypted += 1;
    }
    const tsUs = this._nowUs();
    this.publisher.publishLocFrame({
      trackAlias: 2n,
      groupId: gid,
      objectId: oid,
      payload,
      timestampUs: tsUs,
      isKeyframe: true,
      endOfGroup: false,
      priority: 0x20,
      audioLevelDbov: wireDbov,
      omitVideoMarking: true,
      returnWire: false,
    });
    this.stats.audioTx += 1;
    this._pumpClientActions("publisher", this.publisher);
    const events = await this._drainSubscriberEvents();
    return { groupId: gid, objectId: oid, wireDbov, events };
  }

  async sendEventTimeline(dataPayload) {
    const gid = this.eventGroupId++;
    const records = [{ T: Date.now(), data: dataPayload }];
    this.publisher.publishEventTimeline({
      trackAlias: 3n,
      groupId: gid,
      objectId: 0n,
      records,
      gzip: false,
    });
    this.stats.eventsTx += 1;
    this._pumpClientActions("publisher", this.publisher);
    const events = await this._drainSubscriberEvents();
    return { groupId: gid, events };
  }

  /**
   * Simulate an AI Voice Agent Barge-In: open an active audio TTS Subgroup stream
   * (`fin = false`, partial payload) on the subscriber, then immediately cancel it
   * via QUIC `RESET_STREAM` (`0x10`), verifying the real Wasm `SubgroupAborted` event!
   */
  async triggerBargeInReset() {
    const audioKey = trackKey(this.ns, "audio-opus");
    const subAlias = this.subKeyToAlias.get(audioKey);
    if (subAlias === undefined) throw new Error("Audio track not subscribed");
    const gid = ++this.audioGroupId;
    const uniSid = this._allocRelayUniSid();

    // Open a Subgroup stream with a 256-byte declared payload, sending only the first 48 bytes (fin=false)
    const partialChunk = te.encode("AI-TTS-STREAMING-CHUNK-INTERRUPTED-BY-USER-VOICE");
    const wire = concatBytes(
      encodeVi64(0x51n), // 0x10 | 0x01(has_properties) | 0x40(first_object), end_of_group=false
      encodeVi64(subAlias),
      encodeVi64(gid),
      Uint8Array.of(0x20),
      encodeVi64(0n), // object_id delta
      encodeVi64(0n), // props_len = 0
      encodeVi64(256n), // declared payload_len = 256 (partial stream in-flight)
      partialChunk,
    );
    this._logWire(
      "relay -> subscriber",
      "TTS SUBGROUP (in-flight)",
      wire,
      `stream=${uniSid} group=${gid} sent=48/256 B (fin=false)`,
    );
    this.subscriber.onUniData(uniSid, wire, false, this._nowUs());

    // Immediately fire QUIC RESET_STREAM (barge-in cancellation)
    this._logWire(
      "relay -> subscriber",
      "RESET_STREAM (0x10)",
      Uint8Array.of(0x10),
      `Barge-In aborted stream=${uniSid} group=${gid} (zero tail latency)`,
    );
    this.subscriber.onStreamReset(uniSid, MOQT_RESET_BARGE_IN);
    const events = await this._drainSubscriberEvents();
    return { streamId: uniSid, groupId: gid, events };
  }

  close() {
    if (this.publisher) {
      this.publisher.close();
      this.publisher = null;
    }
    if (this.subscriber) {
      this.subscriber.close();
      this.subscriber = null;
    }
  }
}
