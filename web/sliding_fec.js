// Two overlapping four-delta equations per burst, e.g. P1–P4 and P3–P6.
// Both parity events and their source video have independent SFrame checks.
// A single camera track per publisher is eligible. Screen shares never enter.
import {equation, parseEquation, restoreEquation} from "./camera_fec.js";
import {decodeSFrameHeader} from "./e2ee_crypto.js";
import {REFERENCE_LIMIT_US} from "./video_reorder.js";

export const SLIDE_KIND = "lc-slide-v1";
export const SLIDE_TRACK = "events-" + SLIDE_KIND + "-sframe";
const CAMERA = /^video-720p(-h265)?-sframe$/;
const WIDTH = 4;
const MAX_RECORD = 4096;
const MAX_SOURCE = 2900;
const MAX_AGE = 600;
const MAX_GROUPS = 64;
const groupKey = (track, group, kid) =>
  JSON.stringify([track.namespace, track.name, String(group), String(kid)]);
const same = (a, b) => a.length === b.length && a.every((v, i) => b[i] === v);

function put(map, key, value, limit) {
  map.delete(key);
  if (map.size >= limit) map.delete(map.keys().next().value);
  map.set(key, value);
}

export class SlidingFec {
  constructor({session, room, uid, context, encryptor, alias, deliver, onRecovered, keyframeBusy = () => false}) {
    if (!context || !encryptor || session.transportKind !== "webtransport") {
      throw Error("Sliding FEC requires encrypted WebTransport");
    }
    Object.assign(this, {session, room, uid, context, encryptor, alias, deliver, onRecovered, keyframeBusy});
    this.accepted = false;
    this.window = [];
    this.counter = 0n;
    this.credit = 0;
    this.reading = 0;
    this.groups = new Map();
    this.seen = new Map();
    this.recent = new Map();
    this.stats = {videoBytes: 0, parityBytes: 0, paritySent: 0, parityReceived: 0,
      overlappingSent: 0, recovered: 0, duplicates: 0, invalid: 0, pressureSkipped: 0,
      budgetSkipped: 0, expired: 0, late: 0};
  }

  resetWindow() {
    this.window = [];
    this.next = null;
  }

  blocked(second) {
    return this.keyframeBusy() || this.session.mediaSendOccupancy >= (second ? 17 : 11) / 32;
  }

  source(frame) {
    if (this.closed || !CAMERA.test(frame.name)) return;
    const n = frame.payload.length;
    this.stats.videoBytes += n;
    // Hundredths of a byte. Include admitted IDRs in the denominator.
    this.credit = Math.min(2 * MAX_RECORD * 100, this.credit + n * 8);
    if (!this.accepted || frame.isKeyframe || frame.objectId < 1n || n > MAX_SOURCE) {
      this.resetWindow();
      return;
    }
    const {kid} = decodeSFrameHeader(frame.payload);
    const last = this.window.at(-1);
    if (last && (last.name !== frame.name || last.kid !== kid || last.groupId !== frame.groupId ||
        last.objectId + 1n !== frame.objectId || last.timestampUs >= frame.timestampUs)) this.resetWindow();
    const window = this.window;
    if (window.length === WIDTH) window.shift();
    window.push({...frame, kid});
    if (window.length !== WIDTH || frame.objectId % 2n || frame.timestampUs - window[0].timestampUs > 320000n) return;
    const second = this.next === frame.objectId;
    this.next = null;
    if (this.sending || this.blocked(second)) { this.stats.pressureSkipped++; return; }
    // Save enough for a second event of similar size before opening a pair.
    // 65 bytes for codec and equation fields, up to 33 for SFrame and 19 for JSON.
    const estimate = 19 + 4 * Math.ceil((98 + Math.max(...window.map(v => v.payload.length))) / 3);
    if (this.credit < estimate * (second ? 100 : 200)) { this.stats.budgetSkipped++; return; }
    this.sending = true;
    return this.send(window, frame, second).catch(() => this.stats.invalid++)
      .finally(() => { this.sending = false; });
  }

  async send(window, frame, second) {
    const start = performance.now();
    const groupId = ++this.counter;
    const body = equation(window, WIDTH);
    const data = new Uint8Array(1 + body.length);
    data[0] = frame.name.includes("-h265") ? 1 : 0;
    data.set(body, 1);
    const wire = await this.encryptor.fn(data, groupId, 0n, false);
    if (this.closed || window !== this.window) return;
    if (this.blocked(second) || performance.now() - start > 80) { this.stats.pressureSkipped++; return; }
    const records = JSON.stringify([{T: 0, data: btoa(String.fromCharCode(...wire))}]);
    if (records.length > MAX_RECORD || this.credit < 100 * records.length) {
      this.stats.budgetSkipped++;
      return;
    }
    this.credit -= records.length * 100;
    const sent = await this.session.publishEventTimeline({trackAlias: this.alias, groupId, records},
      {sendOrder: 15, isVital: false});
    if (!sent) { this.stats.pressureSkipped++; return; }
    this.stats.paritySent++;
    this.stats.parityBytes += records.length;
    if (second) this.stats.overlappingSent++;
    else if (window === this.window) this.next = frame.objectId + 2n;
  }

  peer(track) {
    const ns = track?.namespace;
    if (ns?.length === 3 && ns[0] === "room" && ns[1] === this.room && ns[2] !== this.uid) return ns[2];
  }

  subscription(uid, name) {
    for (const track of this.session.aliasToTrack.values()) {
      if (track.name === name && this.peer(track) === uid) return track;
    }
  }

  // A delayed equation can outlive its source bytes. Remember authenticated
  // locations separately to avoid replaying a previously submitted SFrame.
  // One timer bounds retention even when a publisher silently stops.
  sweep() {
    const now = performance.now();
    for (const [key, slot] of this.groups) {
      if (slot.until <= now) {
        this.groups.delete(key);
        this.stats.expired += slot.equations.size + slot.pending.size;
      }
    }
    for (const map of [this.seen, this.recent]) {
      for (const [key, value] of map) {
        if (value.until > now) break;
        map.delete(key);
      }
    }
    this.timer = this.groups.size || this.seen.size || this.recent.size
      ? setTimeout(() => this.sweep(), MAX_AGE) : null;
  }

  // Binding identity fences old candidates even if a new subscription reuses
  // the exact same track name and alias. Use separate slots for each KID.
  slot(track, timeline, group, kid) {
    const key = groupKey(track, group, kid);
    const now = performance.now();
    let slot = this.groups.get(key);
    if (slot && (slot.track !== track || slot.timeline !== timeline || slot.until <= now)) {
      this.groups.delete(key);
      this.stats.expired++;
      slot = null;
    }
    if (!slot) {
      slot = {key, track, timeline, originals: new Map(), equations: new Map(), pending: new Map()};
      put(this.groups, key, slot, MAX_GROUPS);
    }
    slot.until = now + MAX_AGE;
    this.timer ??= setTimeout(() => this.sweep(), MAX_AGE);
    return slot;
  }

  async repair(ev) {
    const uid = this.peer(ev.track);
    if (this.closed || !uid || ev.track.name !== SLIDE_TRACK) return;
    const timeline = this.subscription(uid, SLIDE_TRACK);
    if (!timeline) return;
    const cameras = ["video-720p-sframe", "video-720p-h265-sframe"].map(name => this.subscription(uid, name));
    if (!cameras.some(Boolean)) return;
    if (this.reading >= 16) { this.stats.pressureSkipped++; return; }
    const data = ev.records?.[0]?.data;
    if (ev.objectId !== 0n || ev.records?.length !== 1 || typeof data !== "string" ||
        data.length > MAX_RECORD) { this.stats.invalid++; return; }
    this.reading++;
    try {
      const wire = Uint8Array.from(atob(data), ch => ch.charCodeAt(0));
      const {plaintext} = await this.context.decryptFrameWithMeta(wire, uid, SLIDE_KIND, ev.groupId, 0n, false);
      if (this.closed || this.subscription(uid, SLIDE_TRACK) !== timeline) return;
      const eq = parseEquation(plaintext.subarray(1), WIDTH, ev.groupId, 1n);
      if (plaintext[0] > 1 || eq.first % 2n !== 1n || eq.parity.length > MAX_SOURCE) throw Error("Bad window");
      const track = cameras[plaintext[0]];
      if (!track || this.subscription(uid, track.name) !== track) return;
      this.stats.parityReceived++;
      const slot = this.slot(track, timeline, eq.groupId, eq.kid);
      eq.until = slot.until;
      put(slot.equations, eq.first, eq, 12);
      this.recover(slot, eq);
    } catch {
      this.stats.invalid++;
    } finally {
      this.reading--;
    }
  }

  recover(slot, eq) {
    const now = performance.now();
    if (now >= eq.until) {
      slot.equations.delete(eq.first);
      this.stats.expired++;
      return;
    }
    const originals = [];
    let missing = -1, offset;
    for (let i = 0; i < WIDTH; i++) {
      const source = slot.originals.get(eq.first + BigInt(i));
      if (!source || source.until <= now) {
        if (missing !== -1) return;
        missing = i;
      } else {
        if (source.timestampUs !== eq.pts[i] || source.payload.length !== eq.lengths[i]) {
          slot.equations.delete(eq.first);
          this.stats.invalid++;
          return;
        }
        originals.push(source.payload);
        if (typeof source.clockOffsetUs === "bigint") offset = source.clockOffsetUs;
      }
    }
    slot.equations.delete(eq.first);
    if (missing < 0 || offset == null) { this.stats.late++; return; }
    const objectId = eq.first + BigInt(missing);
    if (slot.pending.get(objectId)?.until > now || this.seen.get(slot.key + "/" + objectId)?.until > now) return;
    const timestampUs = eq.pts[missing];
    const presentAtUs = timestampUs + offset + BigInt(this.session.targetBufferMs * 1000);
    const lateByUs = BigInt(Math.floor(now * 1000)) - presentAtUs;
    if (lateByUs > BigInt(REFERENCE_LIMIT_US)) { this.stats.late++; return; }
    const schedule = lateByUs > 120000n ? {kind: "DropLate", lateByUs} :
      {kind: "RenderAt", presentAtUs, delayUs: lateByUs > 0n ? 0n : -lateByUs};
    let payload;
    try { payload = restoreEquation(eq, originals, missing); }
    catch { this.stats.invalid++; return; }
    const ticket = Symbol();
    const until = Math.min(eq.until, now + (REFERENCE_LIMIT_US - Number(lateByUs)) / 1000);
    put(slot.pending, objectId, {ticket, until}, 12);
    this.deliver({type: "MediaFrame", track: slot.track, groupId: eq.groupId, subgroupId: objectId,
      objectId, isKeyframe: false, timestampUs, clockOffsetUs: offset, schedule, receivedAtMs: now,
      slidingRecovered: true, slidingTicket: ticket, payload});
  }

  // Called on the same serialized authentication queue as originals and FETCH.
  duplicate(ev) {
    const uid = this.peer(ev.track);
    if (!uid || ev.isKeyframe || !CAMERA.test(ev.track.name)) return false;
    let kid;
    try { kid = decodeSFrameHeader(ev.payload).kid; }
    catch { return false; }
    const key = groupKey(ev.track, ev.groupId, kid);
    const now = performance.now();
    if (ev.slidingRecovered) {
      const slot = this.groups.get(key);
      const pending = slot?.pending.get(ev.objectId);
      return !pending || pending.ticket !== ev.slidingTicket || pending.until <= now ||
        this.subscription(uid, ev.track.name) !== slot.track || this.subscription(uid, SLIDE_TRACK) !== slot.timeline;
    }
    const previous = this.recent.get(key + "/" + ev.objectId);
    if (!previous || previous.until <= now || !same(previous.payload, ev.payload)) return false;
    this.stats.duplicates++;
    return true;
  }

  authenticated(ev, kid) {
    const uid = this.peer(ev.track);
    if (this.closed || !uid || kid == null || ev.isKeyframe || !CAMERA.test(ev.track.name) ||
        ev.objectId < 1n || ev.payload.length > MAX_SOURCE) return;
    const key = groupKey(ev.track, ev.groupId, kid) + "/" + ev.objectId;
    const until = performance.now() + 3000;
    put(this.seen, key, {until}, 2048);
    this.timer ??= setTimeout(() => this.sweep(), MAX_AGE);
    if (ev.slidingRecovered) {
      // WebCrypto has consumed the counter. Remember the wire copy even
      // if the subscription or ticket expired while decryption ran.
      put(this.recent, key, {payload: ev.payload.slice(), until}, 256);
      if (this.duplicate(ev)) return false;
    }
    const track = this.subscription(uid, ev.track.name);
    if (!track) return;
    const timeline = this.subscription(uid, SLIDE_TRACK);
    if (!timeline) return;
    const slot = this.slot(track, timeline, ev.groupId, kid);
    slot.pending.delete(ev.objectId);
    put(slot.originals, ev.objectId, {payload: ev.payload.slice(), timestampUs: ev.timestampUs,
      clockOffsetUs: ev.clockOffsetUs, until: slot.until}, 24);
    if (ev.slidingRecovered) {
      this.stats.recovered++;
      try { this.onRecovered?.({pts: Number(ev.timestampUs), at: performance.timeOrigin + performance.now()}); }
      catch { /* Diagnostics cannot interrupt normal video. */ }
    }
    // Feed adjacent equations only after the reconstructed video has authenticated.
    for (const eq of slot.equations.values()) {
      if (ev.objectId >= eq.first && ev.objectId < eq.first + BigInt(WIDTH)) this.recover(slot, eq);
    }
  }

  releaseTrack(track) {
    for (const [key, slot] of this.groups) {
      if (slot.track === track || slot.timeline === track) this.groups.delete(key);
    }
  }

  close() {
    this.closed = true;
    clearTimeout(this.timer);
    this.resetWindow();
    this.groups.clear();
    this.seen.clear();
    this.recent.clear();
  }
}
