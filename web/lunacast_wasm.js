// Thin JS loader & binary TLV bridge for the MoonBit `wasm-gc` artifact (`web/lunacast_wasm.wasm`).
// Built from `wasm_sdk/` (`moqt/wire` + `moqt/session` + `loc` + `msf` + `SlewClock`).
// Zero third-party dependencies; requires zero host imports.

const te = new TextEncoder();
const td = new TextDecoder();

function readU16LE(u8, off) {
  return u8[off] | (u8[off + 1] << 8);
}

function readU32LE(u8, off) {
  return (
    (u8[off] |
      (u8[off + 1] << 8) |
      (u8[off + 2] << 16) |
      (u8[off + 3] << 24)) >>>
    0
  );
}

function readU64LE(u8, off) {
  const lo = BigInt(readU32LE(u8, off));
  const hi = BigInt(readU32LE(u8, off + 4));
  return lo | (hi << 32n);
}

function readI64LE(u8, off) {
  const u = readU64LE(u8, off);
  return u >= 0x8000000000000000n ? u - 0x10000000000000000n : u;
}

function toI64BigInt(v, clampNonNegative = false) {
  let b = typeof v === "bigint" ? v : BigInt(Math.floor(Number(v) || 0));
  if (clampNonNegative && b < 0n) b = 0n;
  return BigInt.asIntN(64, b);
}

function requireStreamIdI64(v) {
  if (typeof v === "bigint") {
    if (v < 0n) throw new TypeError("streamId BigInt must be non-negative");
    return BigInt.asIntN(64, v);
  }
  if (typeof v === "number" && Number.isInteger(v) && v >= 0) {
    return BigInt.asIntN(64, BigInt(v));
  }
  throw new TypeError(`Invalid MOQT streamId: ${String(v)}`);
}

function requireObjectNumber(v) {
  if (typeof v !== "bigint" && !Number.isSafeInteger(v)) throw new TypeError("Expected an integer ID");
  const id = BigInt(v);
  if (id < 0n || id > 0xffffffffffffffffn) throw new RangeError("ID outside uint64");
  return id;
}

function encodeTrackNameLE(nsParts, trackName) {
  const encodedParts = nsParts.map((p) => (typeof p === "string" ? te.encode(p) : p));
  const nameBytes = typeof trackName === "string" ? te.encode(trackName) : trackName;
  let total = 2 + 2 + nameBytes.length;
  for (const p of encodedParts) total += 2 + p.length;
  const out = new Uint8Array(total);
  let off = 0;
  out[off++] = encodedParts.length & 0xff;
  out[off++] = (encodedParts.length >> 8) & 0xff;
  for (const p of encodedParts) {
    out[off++] = p.length & 0xff;
    out[off++] = (p.length >> 8) & 0xff;
    out.set(p, off);
    off += p.length;
  }
  out[off++] = nameBytes.length & 0xff;
  out[off++] = (nameBytes.length >> 8) & 0xff;
  out.set(nameBytes, off);
  return out;
}

function decodeTrackNameLE(u8, off) {
  if (off + 2 > u8.length) return null;
  const nsCount = readU16LE(u8, off);
  off += 2;
  const namespace = [];
  for (let i = 0; i < nsCount; i++) {
    if (off + 2 > u8.length) return null;
    const slen = readU16LE(u8, off);
    off += 2;
    if (off + slen > u8.length) return null;
    namespace.push(td.decode(u8.subarray(off, off + slen)));
    off += slen;
  }
  if (off + 2 > u8.length) return null;
  const nlen = readU16LE(u8, off);
  off += 2;
  if (off + nlen > u8.length) return null;
  const name = td.decode(u8.subarray(off, off + nlen));
  off += nlen;
  return { track: { namespace, name }, nextOff: off };
}

function decodeActionsTLV(u8) {
  if (u8.length < 4) return [];
  const count = readU32LE(u8, 0);
  let off = 4;
  const actions = [];
  for (let i = 0; i < count && off < u8.length; i++) {
    const tag = u8[off++];
    if (tag === 1) {
      if (off + 4 > u8.length) break;
      const len = readU32LE(u8, off); off += 4;
      if (off + len > u8.length) break;
      const data = u8.subarray(off, off + len); off += len;
      actions.push({ type: "OpenControlStream", data });
    } else if (tag === 2) {
      if (off + 13 > u8.length) break;
      const streamId = readU64LE(u8, off); off += 8;
      const fin = u8[off++] !== 0;
      const len = readU32LE(u8, off); off += 4;
      if (off + len > u8.length) break;
      const data = u8.subarray(off, off + len); off += len;
      actions.push({ type: "WriteStream", streamId, fin, data });
    } else if (tag === 3) {
      if (off + 5 > u8.length) break;
      const fin = u8[off++] !== 0;
      const len = readU32LE(u8, off); off += 4;
      if (off + len > u8.length) break;
      const data = u8.subarray(off, off + len); off += len;
      const act = { type: "OpenUniDataStream", fin, data };
      // The Wasm writer emits canonical one-byte FETCH_HEADER (0x05).
      // Preserve the original order for callers without selective repair.
      if (data[0] === 0x05) Object.assign(act, {repair: true, sendOrder: 75, isVital: true});
      actions.push(act);
    } else if (tag === 4) {
      if (off + 16 > u8.length) break;
      const streamId = readU64LE(u8, off); off += 8;
      const code = readU64LE(u8, off); off += 8;
      actions.push({ type: "ResetStream", streamId, code });
    } else if (tag === 5) {
      if (off + 16 > u8.length) break;
      const streamId = readU64LE(u8, off); off += 8;
      const code = readU64LE(u8, off); off += 8;
      actions.push({ type: "StopSending", streamId, code });
    } else if (tag === 6) {
      if (off + 12 > u8.length) break;
      const code = readU64LE(u8, off); off += 8;
      const len = readU32LE(u8, off); off += 4;
      if (off + len > u8.length) break;
      const reason = td.decode(u8.subarray(off, off + len)); off += len;
      actions.push({ type: "CloseSession", code, reason });
    } else {
      break;
    }
  }
  return actions;
}

function decodeEventsTLV(u8) {
  if (u8.length < 4) return [];
  const count = readU32LE(u8, 0);
  let off = 4;
  const events = [];
  for (let i = 0; i < count && off < u8.length; i++) {
    const tag = u8[off++];
    if (tag === 1) {
      events.push({ type: "Connected" });
    } else if (tag === 2) {
      if (off + 8 > u8.length) break;
      const streamId = readU64LE(u8, off); off += 8;
      events.push({ type: "PublishAccepted", streamId });
    } else if (tag === 3) {
      if (off + 16 > u8.length) break;
      const streamId = readU64LE(u8, off); off += 8;
      const trackAlias = readU64LE(u8, off); off += 8;
      events.push({ type: "SubscribeAccepted", streamId, trackAlias });
    } else if (tag === 4) {
      if (off + 20 > u8.length) break;
      const streamId = readU64LE(u8, off); off += 8;
      const code = readU64LE(u8, off); off += 8;
      const len = readU32LE(u8, off); off += 4;
      if (off + len > u8.length) break;
      const reason = td.decode(u8.subarray(off, off + len)); off += len;
      events.push({ type: "RequestRejected", streamId, code, reason });
    } else if (tag === 5) {
      if (off + 4 > u8.length) break;
      const len = readU32LE(u8, off); off += 4;
      if (off + len > u8.length) break;
      const jsonText = td.decode(u8.subarray(off, off + len)); off += len;
      events.push({ type: "CatalogUpdated", tracks: JSON.parse(jsonText) });
    } else if (tag === 6) {
      const trParsed = decodeTrackNameLE(u8, off);
      if (!trParsed) break;
      const { track, nextOff } = trParsed;
      off = nextOff;
      if (off + 54 > u8.length) break;
      const groupId = readU64LE(u8, off); off += 8;
      const subgroupId = readU64LE(u8, off); off += 8;
      const objectId = readU64LE(u8, off); off += 8;
      const flags = u8[off++];
      const audioDbovRaw = u8[off++];
      const timestampUs = readI64LE(u8, off); off += 8;
      const schedVal1 = readI64LE(u8, off); off += 8;
      const schedVal2 = readI64LE(u8, off); off += 8;
      const payLen = readU32LE(u8, off); off += 4;
      if (off + payLen > u8.length) break;
      const payload = u8.subarray(off, off + payLen); off += payLen;
      let audioConfig = null;
      if (flags & 8) {
        if (off + 4 > u8.length) break;
        const length = readU32LE(u8, off); off += 4;
        if (off + length > u8.length) break;
        audioConfig = u8.subarray(off, off + length); off += length;
      }
      const isKeyframe = (flags & 1) !== 0;
      const audioLevelDbov = (flags & 2) !== 0 ? audioDbovRaw : null;
      const schedule =
        (flags & 4) !== 0
          ? { kind: "DropLate", lateByUs: schedVal1 }
          : { kind: "RenderAt", presentAtUs: schedVal1, delayUs: schedVal2 };
      events.push({
        type: "MediaFrame",
        track,
        groupId,
        subgroupId,
        objectId,
        isKeyframe,
        audioLevelDbov,
        audioConfig,
        timestampUs,
        schedule,
        payload,
      });
    } else if (tag === 7) {
      if (off + 12 > u8.length) break;
      const timeoutMs = readU64LE(u8, off); off += 8;
      const len = readU32LE(u8, off); off += 4;
      if (off + len > u8.length) break;
      const newSessionUri = td.decode(u8.subarray(off, off + len)); off += len;
      events.push({ type: "Goaway", timeoutMs, newSessionUri });
    } else if (tag === 8) {
      if (off + 20 > u8.length) break;
      const streamId = readU64LE(u8, off); off += 8;
      const statusCode = readU64LE(u8, off); off += 8;
      const len = readU32LE(u8, off); off += 4;
      if (off + len > u8.length) break;
      const reason = td.decode(u8.subarray(off, off + len)); off += len;
      events.push({ type: "TrackEnded", streamId, statusCode, reason });
    } else if (tag === 9 || tag === 12) {
      if (off + (tag === 9 ? 10 : 18) > u8.length) break;
      const streamId = readU64LE(u8, off); off += 8;
      const pByte = u8[off++];
      const reqKf = u8[off++] !== 0;
      const paused = pByte === 0xff ? null : pByte !== 0;
      const requestedGroup = tag === 12 ? readU64LE(u8, off) : 0n;
      if (tag === 12) off += 8;
      events.push({ type: "PublisherUpdateRequested", streamId, paused, requestKeyframe: reqKf, requestedGroup });
    } else if (tag === 13 || tag === 14) {
      if (off + 8 > u8.length) break;
      const streamId = readU64LE(u8, off); off += 8;
      const parsed = decodeTrackNameLE(u8, off);
      if (!parsed) break;
      off = parsed.nextOff;
      if (off + 16 > u8.length) break;
      const groupId = readU64LE(u8, off); off += 8;
      const objectId = readU64LE(u8, off); off += 8;
      const request = {streamId, track: parsed.track, groupId, objectId};
      if (tag === 13) {
        events.push({type: "RepairRequested", ...request});
      } else {
        if (off + 20 > u8.length) break;
        const timestampUs = readI64LE(u8, off); off += 8;
        const clockOffsetUs = readI64LE(u8, off); off += 8;
        const len = readU32LE(u8, off); off += 4;
        if (off + len > u8.length) break;
        const payload = u8.subarray(off, off + len); off += len;
        events.push({type: "RepairFrame", ...request, timestampUs, clockOffsetUs, payload});
      }
    } else if (tag === 10) {
      const trParsed = decodeTrackNameLE(u8, off);
      if (!trParsed) break;
      const { track, nextOff } = trParsed;
      off = nextOff;
      if (off + 20 > u8.length) break;
      const groupId = readU64LE(u8, off); off += 8;
      const objectId = readU64LE(u8, off); off += 8;
      const len = readU32LE(u8, off); off += 4;
      if (off + len > u8.length) break;
      const jsonText = td.decode(u8.subarray(off, off + len)); off += len;
      events.push({
        type: "EventTimelineUpdated",
        track,
        groupId,
        objectId,
        records: JSON.parse(jsonText),
      });
    } else if (tag === 11) {
      const trParsed = decodeTrackNameLE(u8, off);
      if (!trParsed) break;
      const { track, nextOff } = trParsed;
      off = nextOff;
      if (off + 24 > u8.length) break;
      const groupId = readU64LE(u8, off); off += 8;
      const subgroupId = readU64LE(u8, off); off += 8;
      const code = readU64LE(u8, off); off += 8;
      events.push({ type: "SubgroupAborted", track, groupId, subgroupId, code });
    } else {
      break;
    }
  }
  return events;
}

export class WasmLunaModule {
  constructor(exports) {
    this.e = exports;
  }

  stageIn(bytes) {
    const u8 = typeof bytes === "string" ? te.encode(bytes) : bytes;
    this.e.lunacast_in_reset();
    const len = u8.length;
    let off = 0;
    while (off + 4 <= len) {
      const word =
        (u8[off] | (u8[off + 1] << 8) | (u8[off + 2] << 16) | (u8[off + 3] << 24)) >>> 0;
      this.e.lunacast_in_push_u32(word, 4);
      off += 4;
    }
    if (off < len) {
      const rem = len - off;
      let word = 0;
      for (let i = 0; i < rem; i++) word |= u8[off + i] << (i * 8);
      this.e.lunacast_in_push_u32(word >>> 0, rem);
    }
  }

  readOut() {
    const len = this.e.lunacast_out_len();
    const out = new Uint8Array(len);
    let off = 0;
    while (off < len) {
      const word = this.e.lunacast_out_read_u32(off) >>> 0;
      const take = Math.min(4, len - off);
      for (let i = 0; i < take; i++) {
        out[off + i] = (word >>> (i * 8)) & 0xff;
      }
      off += take;
    }
    if (typeof this.e.lunacast_out_clear === "function") {
      this.e.lunacast_out_clear();
    }
    return out;
  }

  createClient({ transport = "webtransport", authJwt = "", targetBufferMs = 60 } = {}) {
    this.stageIn(authJwt ? te.encode(authJwt) : new Uint8Array(0));
    const kind = transport === "quic" ? 1 : 0;
    const handle = this.e.lunacast_client_new(kind, targetBufferMs | 0);
    if (handle < 0) throw new Error("WasmLunaModule: client handle table exhausted");
    return new WasmLunaClient(this, handle);
  }
}

export class WasmLunaClient {
  constructor(mod, handle) {
    this.mod = mod;
    this.handle = handle;
    // Only these single-write requests can detach a slow WebTransport
    // FIN acknowledgement from the control queue.
    this.repairWrites = new Set();
    this.closed = false;
  }

  _ensureOpen() {
    if (this.closed) throw new Error("WasmLunaClient is closed");
  }

  rotateJwt(newJwt) {
    this._ensureOpen();
    this.mod.stageIn(newJwt ? te.encode(newJwt) : new Uint8Array(0));
    return this.mod.e.lunacast_client_rotate_jwt(this.handle) === 1;
  }

  startHandshake() {
    this._ensureOpen();
    const n = this.mod.e.lunacast_client_start_handshake(this.handle);
    if (n < 0) throw new Error("lunacast_client_start_handshake failed");
    return this.mod.readOut();
  }

  publishTrack(nsParts, trackName, trackAlias = 0n) {
    this._ensureOpen();
    this.mod.stageIn(encodeTrackNameLE(nsParts, trackName));
    const sid = this.mod.e.lunacast_client_publish_track(this.handle, toI64BigInt(trackAlias, true));
    if (sid < 0n) throw new Error("lunacast_client_publish_track rejected");
    return sid;
  }

  subscribeTrack(nsParts, trackName, { paused = false, rendezvousMs = 3000, deliveryTimeoutMs = 0 } = {}) {
    this._ensureOpen();
    if (!Number.isInteger(deliveryTimeoutMs) || deliveryTimeoutMs < 0 || deliveryTimeoutMs > 0x7fffffff) {
      throw new RangeError("deliveryTimeoutMs must be an integer in 0..2147483647");
    }
    if (deliveryTimeoutMs && typeof this.mod.e.lunacast_client_subscribe_live !== "function") {
      throw new Error("Object delivery timeouts require an updated LunaCast Wasm SDK");
    }
    this.mod.stageIn(encodeTrackNameLE(nsParts, trackName));
    const sid = deliveryTimeoutMs
      ? this.mod.e.lunacast_client_subscribe_live(this.handle, paused ? 1 : 0, rendezvousMs | 0, deliveryTimeoutMs)
      : this.mod.e.lunacast_client_subscribe_track(this.handle, paused ? 1 : 0, rendezvousMs | 0);
    if (sid < 0n) throw new Error("lunacast_client_subscribe_track rejected");
    return sid;
  }

  subscribeRoomCatalog(roomId) {
    this._ensureOpen();
    this.mod.stageIn(te.encode(roomId));
    const sid = this.mod.e.lunacast_client_subscribe_room_catalog(this.handle);
    if (sid < 0n) throw new Error("lunacast_client_subscribe_room_catalog rejected");
    return sid;
  }

  subscribeEventTimeline(nsParts, trackName, { paused = false, rendezvousMs = 3000 } = {}) {
    this._ensureOpen();
    this.mod.stageIn(encodeTrackNameLE(nsParts, trackName));
    if (typeof this.mod.e.lunacast_client_subscribe_event_timeline !== "function") {
      return this.subscribeTrack(nsParts, trackName, { paused, rendezvousMs });
    }
    const sid = this.mod.e.lunacast_client_subscribe_event_timeline(
      this.handle,
      paused ? 1 : 0,
      rendezvousMs | 0,
    );
    if (sid < 0n) throw new Error("lunacast_client_subscribe_event_timeline rejected");
    return sid;
  }

  publishEventTimeline({ trackAlias = 0n, groupId = 0n, objectId = 0n, records = [], gzip = false }) {
    this._ensureOpen();
    if (typeof this.mod.e.lunacast_client_publish_event_timeline !== "function") {
      throw new Error("Wasm module missing lunacast_client_publish_event_timeline");
    }
    const jsonBytes = typeof records === "string" ? te.encode(records) : te.encode(JSON.stringify(records));
    this.mod.stageIn(jsonBytes);
    const ok = this.mod.e.lunacast_client_publish_event_timeline(
      this.handle,
      toI64BigInt(trackAlias, true),
      toI64BigInt(groupId, true),
      toI64BigInt(objectId, true),
      gzip ? 1 : 0,
    );
    if (ok !== 1) throw new Error("lunacast_client_publish_event_timeline rejected");
    return true;
  }

  unpublishTrack(streamId) {
    this._ensureOpen();
    if (typeof this.mod.e.lunacast_client_unpublish_track !== "function") return false;
    return this.mod.e.lunacast_client_unpublish_track(this.handle, requireStreamIdI64(streamId)) === 1;
  }

  unsubscribeTrack(streamId) {
    this._ensureOpen();
    if (typeof this.mod.e.lunacast_client_unsubscribe_track !== "function") return false;
    return (
      this.mod.e.lunacast_client_unsubscribe_track(this.handle, requireStreamIdI64(streamId)) === 1
    );
  }

  requestRepair(nsParts, trackName, groupId, objectId) {
    this._ensureOpen();
    const request = this.mod.e.lunacast_client_request_repair;
    if (typeof request !== "function") return null;
    const group = requireObjectNumber(groupId);
    const object = requireObjectNumber(objectId);
    this.mod.stageIn(encodeTrackNameLE(nsParts, trackName));
    const sid = request(this.handle, group, object);
    if (sid < 0n) return null;
    this.repairWrites.add(sid);
    return sid;
  }

  cancelRepair(streamId) {
    this._ensureOpen();
    return this.mod.e.lunacast_client_cancel_repair?.(this.handle, requireStreamIdI64(streamId)) === 1;
  }

  respondRepair(streamId, timestampUs, payload) {
    this._ensureOpen();
    const respond = this.mod.e.lunacast_client_respond_repair;
    if (typeof respond !== "function") return false;
    const sid = requireStreamIdI64(streamId);
    const valid = payload instanceof Uint8Array && payload.length > 0 && payload.length <= 16384;
    const pts = valid ? requireObjectNumber(timestampUs) : 0n;
    this.mod.stageIn(valid ? payload : new Uint8Array(0));
    const ok = respond(this.handle, sid, pts) === 1;
    if (ok) this.repairWrites.add(sid);
    return ok;
  }

  updatePause(streamId, paused, requestKeyframe = false, requestedGroup = 0n) {
    this._ensureOpen();
    if (!paused && requestKeyframe && requestedGroup && typeof this.mod.e.lunacast_client_request_group === "function") {
      return this.mod.e.lunacast_client_request_group(
        this.handle, requireStreamIdI64(streamId), requireObjectNumber(requestedGroup),
      ) === 1;
    }
    return (
      this.mod.e.lunacast_client_update_pause(
        this.handle,
        requireStreamIdI64(streamId),
        paused ? 1 : 0,
        requestKeyframe ? 1 : 0,
      ) === 1
    );
  }

  publishLocFrame({
    trackAlias = 0n,
    groupId,
    objectId,
    payload,
    timestampUs = 0n,
    isKeyframe = false,
    endOfGroup = true,
    priority = 0x80,
    audioLevelDbov = null,
    omitVideoMarking = false,
    returnWire = true,
  }) {
    this._ensureOpen();
    this.mod.stageIn(payload);
    let flags = 0;
    if (isKeyframe) flags |= 1;
    if (endOfGroup) flags |= 2;
    if (audioLevelDbov !== null && audioLevelDbov !== undefined) flags |= 4;
    if (omitVideoMarking) flags |= 32;
    const len = this.mod.e.lunacast_client_publish_loc_frame(
      this.handle,
      toI64BigInt(trackAlias, true),
      toI64BigInt(groupId, true),
      toI64BigInt(objectId, true),
      toI64BigInt(timestampUs, true),
      flags,
      priority & 0xff,
      audioLevelDbov !== null && audioLevelDbov !== undefined ? audioLevelDbov & 0xff : 0,
    );
    if (len < 0) throw new Error("lunacast_client_publish_loc_frame failed");
    if (returnWire) return this.mod.readOut();
    if (typeof this.mod.e.lunacast_out_clear === "function") {
      this.mod.e.lunacast_out_clear();
    }
    return null;
  }

  /** Plan A zero-copy TX: encodes ONLY the ~22B MOQT Subgroup + LOC-05 header in Wasm. */
  encodeLocFrameHeader({
    trackAlias,
    groupId,
    objectId,
    prevObjectId = null,
    payloadLen,
    timestampUs,
    isKeyframe = false,
    endOfGroup = false,
    priority = 0x80,
    audioLevelDbov = null,
    omitVideoMarking = false,
    includeSubgroupHeader = true,
    temporalId = 0,
    referenceFrame = false,
  }) {
    this._ensureOpen();
    if (!Number.isInteger(temporalId) || temporalId < 0 || temporalId > 7 || (isKeyframe && temporalId)) {
      throw new RangeError("Invalid video temporal ID");
    }
    let flags = temporalId << 6;
    if (referenceFrame) flags |= 512;
    if (isKeyframe) flags |= 1;
    if (endOfGroup) flags |= 2;
    if (audioLevelDbov !== null && audioLevelDbov !== undefined) flags |= 4;
    if (includeSubgroupHeader) flags |= 8;
    if (prevObjectId !== null && prevObjectId !== undefined) flags |= 16;
    if (omitVideoMarking) flags |= 32;
    const len = this.mod.e.lunacast_client_encode_loc_header(
      this.handle,
      toI64BigInt(trackAlias, true),
      toI64BigInt(groupId, true),
      toI64BigInt(objectId, true),
      prevObjectId !== null && prevObjectId !== undefined ? toI64BigInt(prevObjectId, true) : 0n,
      payloadLen | 0,
      toI64BigInt(timestampUs, true),
      flags,
      priority & 0xff,
      audioLevelDbov !== null && audioLevelDbov !== undefined ? audioLevelDbov & 0xff : 0,
    );
    if (len < 0) throw new Error("lunacast_client_encode_loc_header failed");
    return this.mod.readOut();
  }

  /** Plan A zero-copy RX: parses ~16B LOC properties and runs SlewClock in Wasm; payload stays in JS. */
  scheduleLocMeta({ trackAlias, groupId, subgroupId, objectId, props, nowLocalUs = 0n }) {
    this._ensureOpen();
    if (typeof this.mod.e.lunacast_client_schedule_loc_meta !== "function") return null;
    this.mod.stageIn(props);
    const ok = this.mod.e.lunacast_client_schedule_loc_meta(
      this.handle,
      toI64BigInt(trackAlias, true),
      toI64BigInt(groupId, true),
      toI64BigInt(subgroupId, true),
      toI64BigInt(objectId, true),
      toI64BigInt(nowLocalUs),
    );
    if (ok !== 1) return null;
    const u8 = this.mod.readOut();
    if (u8.length < 27) return null;
    const flags = u8[0];
    const audioDbovRaw = u8[1];
    const timestampUs = readI64LE(u8, 2);
    const schedKind = u8[10];
    const schedV1 = readI64LE(u8, 11);
    const schedV2 = readI64LE(u8, 19);
    const trParsed = decodeTrackNameLE(u8, 27);
    if (!trParsed) return null;
    return {
      track: trParsed.track,
      isKeyframe: (flags & 1) !== 0,
      audioLevelDbov: (flags & 2) !== 0 ? audioDbovRaw : null,
      audioConfig: (flags & 8) !== 0 ? u8.subarray(trParsed.nextOff) : null,
      timestampUs,
      schedule:
        schedKind === 2
          ? { kind: "DropLate", lateByUs: schedV1 }
          : { kind: "RenderAt", presentAtUs: schedV1, delayUs: schedV2 },
    };
  }

  onBidiData(streamId, bytes, fin = false) {
    this._ensureOpen();
    this.mod.stageIn(bytes);
    this.mod.e.lunacast_client_on_bidi_data(this.handle, toI64BigInt(streamId, true), fin ? 1 : 0);
  }

  onUniData(streamId, bytes, fin = false, nowLocalUs = 0n) {
    this._ensureOpen();
    this.mod.stageIn(bytes);
    this.mod.e.lunacast_client_on_uni_data(
      this.handle,
      toI64BigInt(streamId, true),
      fin ? 1 : 0,
      toI64BigInt(nowLocalUs),
    );
  }

  onDatagram(bytes, nowLocalUs = 0n) {
    this._ensureOpen();
    this.mod.stageIn(bytes);
    this.mod.e.lunacast_client_on_datagram(
      this.handle,
      toI64BigInt(nowLocalUs),
    );
  }

  onStreamReset(streamId, code = 0n) {
    this._ensureOpen();
    if (typeof this.mod.e.lunacast_client_on_stream_reset === "function") {
      this.mod.e.lunacast_client_on_stream_reset(
        this.handle,
        toI64BigInt(streamId, true),
        toI64BigInt(code, true),
      );
    }
  }

  onStopSending(streamId, code = 0n) {
    this._ensureOpen();
    if (typeof this.mod.e.lunacast_client_on_stop_sending === "function") {
      this.mod.e.lunacast_client_on_stop_sending(
        this.handle,
        toI64BigInt(streamId, true),
        toI64BigInt(code, true),
      );
    }
  }

  pollActions() {
    this._ensureOpen();
    const n = this.mod.e.lunacast_client_poll_actions(this.handle);
    if (n <= 0) return [];
    const actions = decodeActionsTLV(this.mod.readOut());
    if (this.repairWrites.size) {
      for (const act of actions) {
        if (act.type === "WriteStream" && act.fin && this.repairWrites.delete(act.streamId)) act.repair = true;
      }
    }
    return actions;
  }

  pollEvents() {
    this._ensureOpen();
    const n = this.mod.e.lunacast_client_poll_events(this.handle);
    if (n <= 0) return [];
    return decodeEventsTLV(this.mod.readOut());
  }

  clockOffsetUs() {
    this._ensureOpen();
    return this.mod.e.lunacast_client_clock_offset_us(this.handle);
  }

  close() {
    if (!this.closed) {
      this.closed = true;
      this.repairWrites.clear();
      this.mod.e.lunacast_client_free(this.handle);
    }
  }
}

const moduleCache = new Map();

/**
 * Load and instantiate the MoonBit `wasm-gc` SDK artifact (`web/lunacast_wasm.wasm`).
 * Caches compiled `WasmLunaModule` promises keyed by `wasmUrl`.
 */
export async function loadLunaCastWasm(wasmUrl = "./lunacast_wasm.wasm") {
  if (wasmUrl instanceof ArrayBuffer || ArrayBuffer.isView(wasmUrl)) {
    const bytes = wasmUrl instanceof ArrayBuffer
      ? wasmUrl
      : new Uint8Array(wasmUrl.buffer, wasmUrl.byteOffset, wasmUrl.byteLength);
    const result = await WebAssembly.instantiate(bytes, {});
    return new WasmLunaModule(result.instance.exports);
  }
  let promise = moduleCache.get(wasmUrl);
  if (!promise) {
    promise = (async () => {
      const resp = await fetch(wasmUrl);
      if (!resp.ok) {
        throw new Error(`HTTP ${resp.status} loading Wasm-GC SDK from ${wasmUrl}`);
      }
      let result;
      if (
        typeof WebAssembly.instantiateStreaming === "function" &&
        (resp.headers.get("content-type") || "").includes("application/wasm")
      ) {
        result = await WebAssembly.instantiateStreaming(resp, {});
      } else {
        const buf = await resp.arrayBuffer();
        result = await WebAssembly.instantiate(buf, {});
      }
      return new WasmLunaModule(result.instance.exports);
    })().catch((err) => {
      moduleCache.delete(wasmUrl);
      throw err;
    });
    moduleCache.set(wasmUrl, promise);
  }
  return promise;
}
