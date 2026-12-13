// Opt-in, two-party netem experiment. Source frames stay on the existing
// encrypted track. One independent MSF event object carries a single XOR
// equation over an IDR and its first reference, never an entire second GOP.
// Reliable delivery can make this slower than waiting for QUIC recovery.
import {decodeSFrameHeader} from "./e2ee_crypto.js";

export const REPAIR_KIND = "lc-fec-v1";
const MAX_SOURCE = 16 * 1024;
const MAX_EVENT = 24 * 1024;
const MAX_GROUPS = 8;
const MAX_AGE_MS = 2000;
const HEADER = 28;
const VIDEO = /^video-720p(-h265)?-sframe$/;
const AUDIO = /^audio(-stereo)?-sframe$/;
const sameBytes = (a, b) => a.length === b.length && a.every((v, i) => v === b[i]);

function equation(key, delta) {
  const a = key.payload, b = delta.payload;
  const bytes = new Uint8Array(HEADER + Math.max(a.length, b.length));
  const view = new DataView(bytes.buffer);
  view.setUint16(0, a.length);
  view.setUint16(2, b.length);
  view.setBigUint64(4, key.timestampUs);
  view.setBigUint64(12, delta.timestampUs);
  view.setBigUint64(20, key.kid);
  for (let i = 0; i < bytes.length - HEADER; i++) {
    bytes[HEADER + i] = (a[i] ?? 0) ^ (b[i] ?? 0);
  }
  return bytes;
}

function parseEquation(bytes) {
  if (bytes.length < HEADER) throw new Error("Short repair equation");
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.length);
  const lengths = [view.getUint16(0), view.getUint16(2)];
  const pts = [view.getBigUint64(4), view.getBigUint64(12)];
  if (lengths.some(n => n < 1 || n > MAX_SOURCE) ||
      Math.max(...lengths) !== bytes.length - HEADER ||
      pts[1] <= pts[0] || pts[1] > BigInt(Number.MAX_SAFE_INTEGER) || pts[1] - pts[0] > 320000n) {
    throw new Error("Invalid repair equation");
  }
  return {lengths, pts, kid: view.getBigUint64(20), parity: bytes.subarray(HEADER)};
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
  constructor({uid, room, videoMode, pct, session, context, encryptor, deliver, onRecovered, advertise}) {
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
    this.name = "events-" + REPAIR_KIND + "-" + pct;
    this.alias = 3n;
    this.session = session;
    this.context = context;
    this.encryptor = encryptor;
    this.deliver = deliver;
    this.onRecovered = onRecovered;
    this.track = null;
    this.groups = new Map();
    this.credit = 0;
    this.generation = 0;
    this.stats = {
      enabled: true, ready: false, pct, videoBytes: 0, parityBytes: 0, payloadBytes: 0,
      paritySent: 0, parityReceived: 0, budgetSkipped: 0, busySkipped: 0,
      originals: 0, recoveredKey: 0, recoveredDelta: 0, duplicates: 0, invalid: 0,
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
    this.groups.clear();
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
        frame.timestampUs <= key.timestampUs || frame.timestampUs - key.timestampUs > 320000n) return;
    if (this.sending || this.session.mediaSendOccupancy >= 17 / 32) {
      this.stats.busySkipped++;
      return;
    }
    if (this.credit < 100 * Math.max(length, key.payload.length)) {
      this.stats.budgetSkipped++;
      return;
    }
    this.sending = true;
    return this.send(key, frame, this.generation).catch(() => this.stats.invalid++)
      .finally(() => { this.sending = false; });
  }

  async send(key, delta, generation) {
    // A separate SFrame kind authenticates the group, lengths, timestamps,
    // source KID and equation. Video replay counters remain independent.
    const bytes = await this.encryptor.fn(equation(key, delta), key.groupId, 0n, false);
    if (generation !== this.generation) return;
    const data = btoa(String.fromCharCode(...bytes));
    const records = JSON.stringify([{T: 0, data}]);
    if (records.length > MAX_EVENT || this.credit < 100 * records.length) {
      this.stats.budgetSkipped++;
      return;
    }
    this.credit -= 100 * records.length;
    if (await this.session.publishEventTimeline({trackAlias: this.alias, groupId: key.groupId, records})) {
      this.stats.paritySent++;
      this.stats.parityBytes += records.length;
      this.stats.payloadBytes += bytes.length;
    } else {
      this.stats.busySkipped++;
    }
  }

  isSource(ev) {
    return this.track && ev.track?.name === this.track && ev.track.namespace.join("/") === this.ns &&
      (ev.objectId === 0n || ev.objectId === 1n) && ev.isKeyframe === (ev.objectId === 0n) &&
      ev.payload.length <= MAX_SOURCE;
  }

  // Optional erasure injection after wire observation but before SFrame.
  // Release the exact late original to exercise authenticated deduplication.
  holdForTest(kind) {
    if (kind !== "key" && kind !== "delta") throw new Error("Expected key or delta");
    this.testObject = kind === "key" ? 0n : 1n;
  }

  holdOriginal(ev) {
    if (!this.isSource(ev) || ev.recovered || ev.released) return false;
    this.stats.originals++;
    if (this.held || ev.objectId !== this.testObject) return false;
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
      slot = {until: now + MAX_AGE_MS, originals: [null, null], equation: null};
      this.groups.set(groupId, slot);
    }
    return slot;
  }

  // Run on the same serialized decrypt chain as normal camera frames.
  // Same IDs with different ciphertext still go through replay/auth checks.
  duplicate(ev) {
    if (!this.isSource(ev)) return false;
    const existing = this.group(ev.groupId, false)?.originals[Number(ev.objectId)];
    if (!existing || (!existing.recovered && !ev.recovered) ||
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
    const slot = this.group(ev.groupId, true);
    slot.originals[Number(ev.objectId)] = {
      kid, timestampUs: ev.timestampUs, payload: ev.payload, recovered: ev.recovered,
    };
    if (ev.recovered) {
      if (ev.isKeyframe) this.stats.recoveredKey++;
      else this.stats.recoveredDelta++;
      if (this.held?.groupId === ev.groupId && this.held.objectId === ev.objectId) this.release(true);
      try {
        this.onRecovered?.({
          group: Number(ev.groupId), object: Number(ev.objectId), pts: Number(ev.timestampUs),
          at: performance.timeOrigin + performance.now(),
        });
      } catch { /* Diagnostic listeners cannot interrupt the decode chain. */ }
    }
    this.recover(ev.groupId, slot);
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
    const {plaintext} = await this.context.decryptFrameWithMeta(wire, this.peer, REPAIR_KIND, ev.groupId, 0n, false);
    if (generation !== this.generation) return;
    const equation = parseEquation(plaintext);
    this.stats.parityReceived++;
    const slot = this.group(ev.groupId, true);
    slot.equation = equation;
    this.recover(ev.groupId, slot);
  }

  recover(groupId, slot) {
    const eq = slot.equation;
    const [key, delta] = slot.originals;
    if (!eq || (!key && !delta)) return;
    slot.equation = null;
    if (key && delta) { this.stats.late++; return; }
    const known = key ?? delta;
    const i = key ? 0 : 1;
    if (known.kid !== eq.kid || known.timestampUs !== eq.pts[i] || known.payload.length !== eq.lengths[i]) {
      this.stats.invalid++;
      return;
    }
    const j = 1 - i;
    const payload = new Uint8Array(eq.lengths[j]);
    for (let p = 0; p < eq.parity.length; p++) {
      const byte = eq.parity[p] ^ (known.payload[p] ?? 0);
      if (p < payload.length) payload[p] = byte;
      else if (byte !== 0) { this.stats.invalid++; return; }
    }
    try {
      if (decodeSFrameHeader(payload).kid !== eq.kid) { this.stats.invalid++; return; }
    } catch {
      this.stats.invalid++;
      return;
    }
    const timestampUs = eq.pts[j];
    this.deliver({
      type: "MediaFrame", track: {name: this.track, namespace: this.ns.split("/")},
      groupId, subgroupId: BigInt(j), objectId: BigInt(j), isKeyframe: j === 0,
      timestampUs, payload, recovered: true,
      schedule: schedule(this.session, timestampUs, j === 0),
    });
  }
}
