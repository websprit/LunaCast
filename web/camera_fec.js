// Opt-in, two-party netem experiment. Source frames stay on the existing
// encrypted track. Each independent MSF event carries an XOR equation over
// the IDR and its first delta (v1), or four consecutive deltas (v2).
// Reliable delivery can make this slower than waiting for QUIC recovery.
import {decodeSFrameHeader} from "./e2ee_crypto.js";

export const REPAIR_KIND = "lc-fec-v1";
export function repairKind(windowSize = 0) {
  if (windowSize === 0) return REPAIR_KIND;
  if (windowSize === 4) return "lc-fec-v2-w4";
  throw new RangeError("Expected FEC window size 0 or 4");
}

const MAX_SOURCE = 16 * 1024;
const MAX_EVENT = 24 * 1024;
const MAX_GROUPS = 8;
const MAX_AGE_MS = 2000;
const MAX_ORIGINALS = 48; // 2 s at 24 fps, even for an unclosed GOP.
const MAX_EQUATIONS = 12;
const MAX_SPAN_US = 320000n;
const MAX_ID = 0xffffffffffffffffn;
const VIDEO = /^video-720p(-h265)?-sframe$/;
const AUDIO = /^audio(-stereo)?-sframe$/;
const sameBytes = (a, b) => a.length === b.length && a.every((v, i) => v === b[i]);

// Keep the v1 layout. v2 adds the source group and first object to the
// authenticated equation because several events may cover the same GOP.
export function equation(frames, width) {
  const n = frames.length;
  const header = 10 * n + 8 + (width ? 16 : 0);
  const bytes = new Uint8Array(header + Math.max(...frames.map(f => f.payload.length)));
  const view = new DataView(bytes.buffer);
  view.setBigUint64(10 * n, frames[0].kid);
  if (width) {
    view.setBigUint64(10 * n + 8, frames[0].groupId);
    view.setBigUint64(10 * n + 16, frames[0].objectId);
  }
  for (let i = 0; i < n; i++) {
    const {payload, timestampUs} = frames[i];
    view.setUint16(2 * i, payload.length);
    view.setBigUint64(2 * n + 8 * i, timestampUs);
    for (let p = 0; p < payload.length; p++) bytes[header + p] ^= payload[p];
  }
  return bytes;
}

export function parseEquation(bytes, width, eventGroup, minFirst = 2n) {
  const n = width || 2;
  const header = 10 * n + 8 + (width ? 16 : 0);
  if (bytes.length < header) throw new Error("Short repair equation");
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.length);
  const lengths = Array.from({length: n}, (_, i) => view.getUint16(2 * i));
  const pts = Array.from({length: n}, (_, i) => view.getBigUint64(2 * n + 8 * i));
  const groupId = width ? view.getBigUint64(10 * n + 8) : eventGroup;
  const first = width ? view.getBigUint64(10 * n + 16) : 0n;
  if ((width && (first < minFirst || first + BigInt(n - 1) > MAX_ID)) ||
      lengths.some(size => size < 1 || size > MAX_SOURCE) ||
      Math.max(...lengths) !== bytes.length - header ||
      pts.some((ts, i) => i && ts <= pts[i - 1]) ||
      pts.at(-1) > BigInt(Number.MAX_SAFE_INTEGER) || pts.at(-1) - pts[0] > MAX_SPAN_US) {
    throw new Error("Invalid repair equation");
  }
  return {groupId, first, lengths, pts, kid: view.getBigUint64(10 * n), parity: bytes.subarray(header)};
}

// Callers check that exactly one source is missing and the other authenticated
// sources match their declared lengths, timestamps and KID. The result must
// still pass the original video SFrame authenticator and replay checks.
export function restoreEquation(eq, originals, missing) {
  const restored = eq.parity.slice();
  for (const bytes of originals) {
    for (let i = 0; i < bytes.length; i++) restored[i] ^= bytes[i];
  }
  const payload = restored.subarray(0, eq.lengths[missing]);
  if (restored.subarray(payload.length).some(byte => byte !== 0) ||
      decodeSFrameHeader(payload).kid !== eq.kid) throw new Error("Invalid recovered SFrame");
  return payload;
}

// Use the existing two-party playhead without advancing the media clock on
// synthetic arrivals. Preserve the SDK's 120 ms delta display cutoff.
function schedule(session, pts, key) {
  const now = BigInt(Math.floor(performance.now() * 1000));
  const target = pts + session.clockOffsetUs() + BigInt(session.targetBufferMs * 1000);
  if (!key && now - target > 120000n) return {kind: "DropLate", lateByUs: now - target};
  const presentAtUs = target > now ? target : now;
  return {kind: "RenderAt", presentAtUs, delayUs: presentAtUs - now};
}

export class CameraFec {
  constructor({uid, room, videoMode, pct, session, context, encryptor, deliver, onRecovered, advertise, windowSize = 0}) {
    if (room !== "netem" || !["sender1", "sender2"].includes(uid) || videoMode !== "single720" ||
        session.transportKind !== "webtransport" || !context || !encryptor ||
        !Number.isInteger(pct) || pct < 1 || pct > 25) {
      throw new Error("Camera FEC requires an encrypted single720 netem pair and 1–25% budget");
    }
    if (typeof advertise !== "function") throw new Error("Missing repair publication callback");
    this.pct = pct;
    this.peer = uid === "sender1" ? "sender2" : "sender1";
    this.ns = "room/netem/" + this.peer;
    this.localNs = "room/netem/" + uid;
    this.advertise = advertise;
    this.txAudio = this.txVideo = this.rxAudio = this.rxVideo = false;
    this.kind = repairKind(windowSize);
    this.name = "events-" + this.kind + "-" + pct + "-sframe";
    this.windowSize = windowSize;
    this.window = [];
    this.eventGroup = 0n;
    this.alias = 3n;
    this.session = session;
    this.context = context;
    this.encryptor = encryptor;
    this.deliver = deliver;
    this.onRecovered = onRecovered;
    this.track = null;
    this.groups = new Map();
    this.recent = new Map();
    this.credit = 0;
    this.generation = 0;
    this.stats = {
      enabled: true, ready: false, pct, videoBytes: 0, parityBytes: 0, payloadBytes: 0,
      paritySent: 0, parityReceived: 0, budgetSkipped: 0, busySkipped: 0,
      originals: 0, recoveredKey: 0, recoveredDelta: 0, recoveredP5: 0, duplicates: 0, invalid: 0,
      pressureSkipped: 0,
      expired: 0, late: 0, held: 0, heldRecovered: 0, heldExpired: 0,
    };
  }

  // PUBLISH completing its local write does not mean that the SFU accepted
  // it. Keep the extra request off the control path until both ordinary
  // publications have a server ACK and both remote tracks passed SFrame.
  accepted(kind) {
    if (kind === "audio") this.txAudio = true;
    if (kind === "video") this.txVideo = true;
    this.maybeAdvertise();
  }

  maybeAdvertise() {
    if (!this.advertise || !this.txAudio || !this.txVideo || !this.rxAudio || !this.rxVideo) return;
    const publish = this.advertise;
    this.advertise = null;
    publish().catch(() => this.stats.invalid++);
  }

  // Only subscribe and reserve bandwidth after the SFU's room snapshot
  // lists both matching repair publications. The peer can be ready first.
  catalog(tracks) {
    const remote = tracks.filter(t => t?.namespace === this.ns);
    const repair = t => t?.name === this.name && t.packaging === "eventtimeline";
    const match = !this.advertise && tracks.some(t => t?.namespace === this.localNs && repair(t)) &&
      remote.some(repair) && remote.some(t => AUDIO.test(t.name));
    const video = remote.filter(t => VIDEO.test(t.name));
    const track = match && video.length === 1 ? video[0].name : null;
    if (this.track !== track) {
      this.reset();
      this.track = track;
      this.stats.ready = Boolean(track);
    }
  }

  reset() {
    this.generation++;
    clearTimeout(this.timer);
    this.held = this.key = this.track = null;
    this.window.length = 0;
    this.sinceParity = Infinity;
    this.groups.clear();
    this.recent.clear();
    this.credit = 0;
    this.stats.ready = false;
  }

  // Called only after admission of the unmodified camera ciphertext.
  source(frame) {
    if (!this.track) return;
    const length = frame.payload.length;
    this.stats.videoBytes += length;
    // Integer hundredths of a byte. Cap accumulated credit at one event.
    this.credit = Math.min(100 * MAX_EVENT, this.credit + length * this.pct);
    if (this.windowSize) return this.windowSource(frame);
    if (frame.objectId > 1n || frame.isKeyframe !== (frame.objectId === 0n)) return;
    const key = this.key;
    this.key = null;
    if (length > MAX_SOURCE) return;
    const {kid} = decodeSFrameHeader(frame.payload);
    if (frame.isKeyframe) {
      this.key = {...frame, kid};
      return;
    }
    if (!key || key.kid !== kid || key.groupId !== frame.groupId ||
        frame.timestampUs <= key.timestampUs || frame.timestampUs - key.timestampUs > MAX_SPAN_US) return;
    return this.protect([key, frame]);
  }

  // Slide one frame when a candidate cannot be sent. Only spend bandwidth
  // on contiguous, same-key windows and avoid a large IDR in the XOR.
  windowSource(frame) {
    this.sinceParity++;
    const window = this.window;
    if (frame.isKeyframe || frame.objectId < 2n || frame.payload.length > MAX_SOURCE) {
      window.length = 0;
      return;
    }
    const {kid} = decodeSFrameHeader(frame.payload);
    const last = window.at(-1);
    if (last && (last.groupId !== frame.groupId || last.kid !== kid ||
        last.objectId + 1n !== frame.objectId || last.timestampUs >= frame.timestampUs)) window.length = 0;
    if (window.length === this.windowSize) window.shift();
    window.push({...frame, kid});
    if (window.length === this.windowSize && frame.timestampUs - window[0].timestampUs <= MAX_SPAN_US) {
      return this.protect(window);
    }
  }

  protect(frames) {
    const occupancy = this.session.mediaSendOccupancy;
    if (this.sending || occupancy >= 17 / 32) {
      this.stats.busySkipped++;
      return;
    }
    // At the camera controller's busy watermark halve the maximum event
    // rate. Admission pressure is a local signal, not a packet loss sample.
    if (this.windowSize && occupancy >= 11 / 32 && this.sinceParity < 2 * this.windowSize) {
      this.stats.pressureSkipped++;
      return;
    }
    if (this.credit < 100 * Math.max(...frames.map(f => f.payload.length))) {
      this.stats.budgetSkipped++;
      return;
    }
    const groupId = this.windowSize ? this.eventGroup + 1n : frames[0].groupId;
    const last = frames.at(-1);
    const data = equation(frames, this.windowSize);
    this.sending = true;
    return this.send(data, groupId, last, this.generation).catch(() => this.stats.invalid++)
      .finally(() => { this.sending = false; });
  }

  async send(plain, groupId, last, generation) {
    // A separate SFrame kind authenticates the group, lengths, timestamps,
    // source KID and equation. Video replay counters remain independent.
    const bytes = await this.encryptor.fn(plain, groupId, 0n, false);
    if (generation !== this.generation) return;
    const data = btoa(String.fromCharCode(...bytes));
    const records = JSON.stringify([{T: 0, data}]);
    if (records.length > MAX_EVENT || this.credit < 100 * records.length) {
      this.stats.budgetSkipped++;
      return;
    }
    if (this.windowSize) {
      if (this.session.mediaSendOccupancy >= 17 / 32) {
        this.stats.busySkipped++;
        return;
      }
      // Encrypting can yield to newer captures. Keep their suffix only.
      const index = this.window.indexOf(last);
      if (index >= 0) this.window.splice(0, index + 1);
      this.sinceParity = 0;
      this.eventGroup = groupId;
    }
    this.credit -= 100 * records.length;
    if (await this.session.publishEventTimeline({trackAlias: this.alias, groupId, records})) {
      this.stats.paritySent++;
      this.stats.parityBytes += records.length;
      this.stats.payloadBytes += bytes.length;
    } else {
      this.stats.busySkipped++;
    }
  }

  isSource(ev) {
    return this.track && ev.track?.name === this.track && ev.track.namespace.join("/") === this.ns &&
      (this.windowSize ? ev.objectId >= 2n : ev.objectId === 0n || ev.objectId === 1n) &&
      ev.isKeyframe === (ev.objectId === 0n) &&
      ev.payload.length <= MAX_SOURCE;
  }

  // Optional erasure injection after wire observation but before SFrame.
  // Release the exact late original to exercise authenticated deduplication.
  holdForTest(kind) {
    if (this.windowSize ? kind !== "p5" : kind !== "key" && kind !== "delta") {
      throw new Error("Incompatible camera FEC erasure target");
    }
    this.testObject = kind === "p5" ? 5n : kind === "key" ? 0n : 1n;
  }

  holdOriginal(ev) {
    if (!this.isSource(ev) || ev.recovered || ev.released) return false;
    this.stats.originals++;
    if (this.held || ev.objectId !== this.testObject) return false;
    if (this.group(ev.groupId, false)?.originals.get(ev.objectId)?.recovered) return false;
    this.stats.held++;
    this.held = {...ev, payload: new Uint8Array(ev.payload), released: true, receivedAtMs: performance.now()};
    this.timer = setTimeout(() => this.release(false), 1200);
    return true;
  }

  release(recovered) {
    const ev = this.held;
    this.held = null;
    clearTimeout(this.timer);
    if (recovered) {
      this.testObject = null;
      this.stats.heldRecovered++;
    } else {
      this.stats.heldExpired++;
    }
    this.deliver(ev);
  }

  // Group state is only populated after authentication, bounded both in
  // lifetime and count. The map stores original wire bytes, never plaintext.
  group(groupId, create) {
    const now = performance.now();
    for (const [id, slot] of this.groups) {
      if (slot.until > now) break;
      this.groups.delete(id);
      this.stats.expired++;
    }
    let slot = this.groups.get(groupId);
    if (!slot && create) {
      if (this.groups.size >= MAX_GROUPS) {
        this.groups.delete(this.groups.keys().next().value);
        this.stats.expired++;
      }
      slot = {until: now + MAX_AGE_MS, originals: new Map(), equations: new Map()};
      this.groups.set(groupId, slot);
    }
    return slot;
  }

  // Run on the same serialized decrypt chain as normal camera frames.
  // Same IDs with different ciphertext still go through replay/auth checks.
  duplicate(ev) {
    if (!this.isSource(ev)) return false;
    // The last delta can be repaired just before its two-second GOP
    // expires. Its late original must still race that authenticated copy.
    const existing = this.recent.get(`${ev.groupId}/${ev.objectId}`);
    if (!existing || (!existing.recovered && !ev.recovered) ||
        existing.until <= performance.now() ||
        !sameBytes(existing.payload, ev.payload)) return false;
    if (ev.recovered) this.stats.late++;
    else this.stats.duplicates++;
    return true;
  }

  authenticated(ev, kid) {
    if (this.advertise && ev.track?.namespace.join("/") === this.ns) {
      if (AUDIO.test(ev.track.name)) this.rxAudio = true;
      if (VIDEO.test(ev.track.name)) this.rxVideo = true;
      this.maybeAdvertise();
    }
    if (!this.isSource(ev)) return;
    const key = `${ev.groupId}/${ev.objectId}`;
    this.recent.delete(key);
    if (this.recent.size >= 128) this.recent.delete(this.recent.keys().next().value);
    this.recent.set(key, {until: performance.now() + MAX_AGE_MS, payload: ev.payload, recovered: ev.recovered});
    const slot = this.group(ev.groupId, true);
    if (slot.originals.size >= MAX_ORIGINALS) slot.originals.delete(slot.originals.keys().next().value);
    slot.originals.set(ev.objectId, {
      kid, timestampUs: ev.timestampUs, payload: ev.payload, recovered: ev.recovered,
    });
    if (ev.recovered) {
      if (ev.isKeyframe) this.stats.recoveredKey++;
      else this.stats.recoveredDelta++;
      if (ev.objectId === 5n) this.stats.recoveredP5++;
      if (this.held?.groupId === ev.groupId && this.held.objectId === ev.objectId) this.release(true);
      try {
        this.onRecovered?.({
          group: Number(ev.groupId), object: Number(ev.objectId), pts: Number(ev.timestampUs),
          at: performance.timeOrigin + performance.now(),
        });
      } catch { /* Diagnostic listeners cannot interrupt the decode chain. */ }
    }
    for (const eq of slot.equations.values()) {
      if (ev.objectId >= eq.first && ev.objectId < eq.first + BigInt(eq.lengths.length)) {
        this.recover(eq, slot);
      }
    }
  }

  repair(ev) {
    if (!this.track || ev.track?.name !== this.name || ev.track.namespace.join("/") !== this.ns) return;
    if (this.receiving) { this.stats.busySkipped++; return; }
    const generation = this.generation;
    this.receiving = true;
    return this.readRepair(ev, generation).catch(() => this.stats.invalid++)
      .finally(() => { this.receiving = false; });
  }

  async readRepair(ev, generation) {
    const data = ev.records[0]?.data;
    if (ev.objectId !== 0n || ev.records.length !== 1 || typeof data !== "string" || data.length > MAX_EVENT) {
      throw new Error("Invalid repair record");
    }
    const wire = Uint8Array.from(atob(data), c => c.charCodeAt(0));
    const {plaintext} = await this.context.decryptFrameWithMeta(wire, this.peer, this.kind, ev.groupId, 0n, false);
    if (generation !== this.generation) return;
    const eq = parseEquation(plaintext, this.windowSize, ev.groupId);
    this.stats.parityReceived++;
    const slot = this.group(eq.groupId, true);
    if (slot.equations.size >= MAX_EQUATIONS) slot.equations.delete(slot.equations.keys().next().value);
    slot.equations.set(eq.first, eq);
    this.recover(eq, slot);
  }

  recover(eq, slot) {
    let missing = -1;
    const originals = [];
    for (let i = 0; i < eq.lengths.length; i++) {
      const known = slot.originals.get(eq.first + BigInt(i));
      if (!known) {
        if (missing !== -1) return; // Two gaps cannot be resolved by a single XOR.
        missing = i;
      } else if (known.kid !== eq.kid || known.timestampUs !== eq.pts[i] ||
                 known.payload.length !== eq.lengths[i]) {
        slot.equations.delete(eq.first);
        this.stats.invalid++;
        return;
      } else {
        originals.push(known.payload);
      }
    }
    slot.equations.delete(eq.first);
    if (missing === -1) { this.stats.late++; return; }
    let payload;
    try {
      payload = restoreEquation(eq, originals, missing);
    } catch {
      this.stats.invalid++;
      return;
    }
    const timestampUs = eq.pts[missing];
    const objectId = eq.first + BigInt(missing);
    this.deliver({
      type: "MediaFrame", track: {name: this.track, namespace: this.ns.split("/")},
      groupId: eq.groupId, subgroupId: objectId, objectId, isKeyframe: objectId === 0n,
      timestampUs, payload, recovered: true,
      schedule: schedule(this.session, timestampUs, objectId === 0n),
    });
  }
}
