// IDR protection for encrypted WebTransport. Keep the original LOC object
// intact. Independent P/Q (v2 also R) streams can finish before its ordered tail.
// Count only complete shards in the visible prefix. A hole in a QUIC
// stream also hides all subsequent bytes from the browser.
import {decodeSFrameHeader} from "./e2ee_crypto.js";
import {keyShardLayout} from "./camera_send.js";
import {keyParity, recoverKey} from "./key_shards.js";

export const KEY_KIND = "lc-idr-v1";
export const KEY_TRACK = "events-" + KEY_KIND + "-sframe";
export const KEY_KIND_V2 = "lc-idr-v2";
export const KEY_TRACK_V2 = "events-" + KEY_KIND_V2 + "-sframe";
const CAMERA = /^video-720p(-h265)?-sframe$/;
const HEADER = 36;
const MAX_RECORD = 1200;
const MAX_GROUPS = 32;
const MAX_AGE = 600;
const keyOf = (track, group, {kid, ctr}) =>
  JSON.stringify([track.namespace, track.name, String(group), String(kid), String(ctr)]);
const same = (a, b) => a.length === b.length && a.every((v, i) => b[i] === v);

function encode(frame, index, profile) {
  const parity = keyParity(frame.payload, index, profile);
  const {kid, ctr} = decodeSFrameHeader(frame.payload);
  const data = new Uint8Array(HEADER + parity.length);
  const view = new DataView(data.buffer);
  view.setBigUint64(0, frame.groupId);
  view.setBigUint64(8, frame.timestampUs);
  view.setBigUint64(16, kid);
  view.setBigUint64(24, ctr);
  view.setUint16(32, frame.payload.length);
  data[34] = 2 * profile + Number(frame.name.includes("-h265"));
  data[35] = index;
  data.set(parity, HEADER);
  return data;
}

function decode(data, adaptiveIdr) {
  if (data.length <= HEADER) throw Error("Short IDR equation");
  const view = new DataView(data.buffer, data.byteOffset, data.length);
  const length = view.getUint16(32);
  const profile = data[34] >> 1;
  const layout = keyShardLayout(length, profile);
  const pts = view.getBigUint64(8);
  if (!layout || layout.count < 2 || data.length !== HEADER + layout.size ||
      Boolean(profile) !== adaptiveIdr || data[35] > (adaptiveIdr ? 2 : 1) ||
      pts > BigInt(Number.MAX_SAFE_INTEGER)) {
    throw Error("Invalid IDR equation");
  }
  return {group: view.getBigUint64(0), pts, length, kid: view.getBigUint64(16),
    ctr: view.getBigUint64(24), profile, name: data[34] & 1 ? "video-720p-h265-sframe" : "video-720p-sframe",
    index: data[35], parity: data.subarray(HEADER)};
}

export class CameraKeyFec {
  constructor({session, room, uid, context, encryptor, deliver, onRecovered, alias, adaptiveIdr = false}) {
    if (!context || !encryptor || session.transportKind !== "webtransport") {
      throw Error("Keyframe protection requires encrypted WebTransport");
    }
    Object.assign(this, {session, room, uid, context, encryptor, deliver, onRecovered, alias});
    this.adaptiveIdr = adaptiveIdr;
    this.kind = adaptiveIdr ? KEY_KIND_V2 : KEY_KIND;
    this.name = adaptiveIdr ? KEY_TRACK_V2 : KEY_TRACK;
    this.limit = adaptiveIdr ? 3 : 2;
    this.credit = 0;
    this.counter = 0n;
    this.slots = new Map();
    this.recent = new Map();
    this.reading = 0;
    this.stats = {videoBytes: 0, parityBytes: 0, paritySent: 0, parityReceived: 0,
      budgetSkipped: 0, pressureSkipped: 0, protected: 0, partial: 0, recovered: 0,
      duplicates: 0, invalid: 0, expired: 0};
    if (adaptiveIdr) Object.assign(this.stats, {thirdSent: 0, recoveredThree: 0});
  }

  // Preview the spendable bytes. Only admitted payloads earn credit.
  available(bytes) {
    return Math.min(this.limit * MAX_RECORD, Math.floor((this.credit + bytes * 8) / 100));
  }

  source(frame, count, profile = 0) {
    if (this.closed || !CAMERA.test(frame.name)) return;
    const n = frame.payload.length;
    this.stats.videoBytes += n;
    this.credit = Math.min(this.limit * MAX_RECORD * 100, this.credit + n * 8);
    if (!count || !frame.isKeyframe || frame.objectId !== 0n || !this.accepted) return;
    if (this.sending) { this.stats.pressureSkipped++; return; }
    const layout = keyShardLayout(n, profile);
    if (!layout || Boolean(profile) !== this.adaptiveIdr || layout.count < 2 ||
        this.credit < 100 * layout.size) {
      this.stats.budgetSkipped++;
      return;
    }
    this.sending = true;
    return this.send(frame, Math.min(this.limit, count), profile).catch(() => this.stats.invalid++)
      .finally(() => { this.sending = false; });
  }

  async send(frame, count, profile) {
    const start = performance.now();
    for (let i = 0; i < count; i++) {
      if (this.closed) return;
      const groupId = ++this.counter;
      const wire = await this.encryptor.fn(encode(frame, i, profile), groupId, 0n, false);
      if (this.closed) return;
      const stopAt = this.adaptiveIdr ? [21, 17, 14][i] : (i ? 13 : 17);
      if (this.session.mediaSendOccupancy >= stopAt / 32 || performance.now() - start > 80) {
        this.stats.pressureSkipped++;
        return;
      }
      const data = btoa(String.fromCharCode(...wire));
      const records = JSON.stringify([{T: 0, data}]);
      if (records.length > MAX_RECORD || this.credit < records.length * 100) {
        this.stats.budgetSkipped++;
        return;
      }
      this.credit -= records.length * 100;
      const sent = await this.session.publishEventTimeline({trackAlias: this.alias, groupId, records},
        {sendOrder: 40, isVital: false});
      if (!sent) { this.stats.pressureSkipped++; return; }
      this.stats.parityBytes += records.length;
      this.stats.paritySent++;
      if (i === 2) this.stats.thirdSent++;
      if (!i) this.stats.protected++;
    }
  }

  camera(track) {
    const ns = track?.namespace;
    return ns?.length === 3 && ns[0] === "room" && ns[1] === this.room && ns[2] !== this.uid &&
      CAMERA.test(track.name);
  }

  drop(key) {
    const slot = this.slots.get(key);
    if (!slot) return;
    clearTimeout(slot.timer);
    this.slots.delete(key);
  }

  slot(key, length) {
    if (this.recent.get(key)?.until > performance.now()) return;
    const prev = this.slots.get(key);
    if (prev) return prev.length === length && prev.until > performance.now() ? prev : null;
    if (this.slots.size >= MAX_GROUPS) this.drop(this.slots.keys().next().value);
    const slot = {length, eq: new Map(), until: performance.now() + MAX_AGE,
      timer: setTimeout(() => {
        this.drop(key);
        this.stats.expired++;
      }, MAX_AGE)};
    this.slots.set(key, slot);
    return slot;
  }

  prefix(alias, group, subgroup, props, length, bytes) {
    const layout = keyShardLayout(length);
    if (this.closed || !layout || layout.count < 2 || bytes.length >= length ||
        bytes.length < (layout.count - this.limit) * layout.size || bytes.length < 17 || props.length > 256) return;
    const track = this.session.aliasToTrack.get(alias);
    if (!this.camera(track)) return;
    let key;
    try { key = keyOf(track, group, decodeSFrameHeader(bytes)); }
    catch { return; } // The complete object still takes the normal authentication path.
    const slot = this.slot(key, length);
    if (!slot || slot.submitted || bytes.length <= (slot.bytes?.length ?? 0)) return;
    if (!slot.bytes) this.stats.partial++;
    Object.assign(slot, {bytes: bytes.slice(), alias, track, group, subgroup, props: props.slice()});
    this.tryRecover(key, slot);
  }

  async repair(ev) {
    const ns = ev.track?.namespace;
    if (this.closed || ev.track?.name !== this.name || ns?.length !== 3 ||
        ns[0] !== "room" || ns[1] !== this.room || ns[2] === this.uid) return;
    if (this.reading >= 16) { this.stats.pressureSkipped++; return; }
    const data = ev.records?.[0]?.data;
    if (ev.objectId !== 0n || ev.records?.length !== 1 || typeof data !== "string" ||
        data.length > MAX_RECORD) { this.stats.invalid++; return; }
    this.reading++;
    try {
      const wire = Uint8Array.from(atob(data), ch => ch.charCodeAt(0));
      const {plaintext} = await this.context.decryptFrameWithMeta(wire, ns[2], this.kind, ev.groupId, 0n, false);
      if (this.closed) return;
      const eq = decode(plaintext, this.adaptiveIdr);
      this.stats.parityReceived++;
      const track = {namespace: ns, name: eq.name};
      const key = keyOf(track, eq.group, eq);
      const slot = this.slot(key, eq.length);
      if (!slot || slot.submitted) return;
      if (slot.pts != null && (slot.pts !== eq.pts || slot.profile !== eq.profile)) {
        this.stats.invalid++;
        return;
      }
      slot.pts = eq.pts;
      slot.profile = eq.profile;
      slot.eq.set(eq.index, eq.parity);
      this.tryRecover(key, slot);
    } catch {
      this.stats.invalid++;
    } finally {
      this.reading--;
    }
  }

  tryRecover(key, slot) {
    if (!slot.bytes || !slot.eq.size || this.session.aliasToTrack.get(slot.alias) !== slot.track) return;
    const {count, size} = keyShardLayout(slot.length, slot.profile);
    if (slot.bytes.length < (count - slot.eq.size) * size) return;
    const parts = Array.from({length: count}, (_, i) =>
      (i + 1) * size <= slot.bytes.length ? slot.bytes.subarray(i * size, (i + 1) * size) : null);
    const payload = recoverKey(slot.length, parts, slot.eq, slot.profile);
    if (!payload || !same(slot.bytes, payload.subarray(0, slot.bytes.length))) {
      this.stats.invalid++;
      this.drop(key);
      return;
    }
    // Use this video's playhead. The most recently active participant
    // could be someone else. Reconstructed media still goes through SFrame.
    const meta = this.session.client?.scheduleLocMeta({
      trackAlias: slot.alias, groupId: slot.group, subgroupId: slot.subgroup,
      objectId: 0n, props: slot.props, nowLocalUs: BigInt(Math.floor(performance.now() * 1000)),
    });
    if (!meta?.isKeyframe || meta.timestampUs !== slot.pts ||
        keyOf(meta.track, slot.group, decodeSFrameHeader(payload)) !== key) return;
    // The same media key can acquire a new slot while this candidate is
    // queued behind another WebCrypto operation. Only this slot may win.
    slot.submitted = Symbol();
    slot.missing = count - Math.floor(slot.bytes.length / size);
    this.deliver({type: "MediaFrame", track: meta.track, groupId: slot.group,
      subgroupId: slot.subgroup, objectId: 0n, isKeyframe: true, timestampUs: slot.pts,
      payload, schedule: meta.schedule, keyRecovered: true, keyTicket: slot.submitted,
      receivedAtMs: performance.now()});
  }

  // Both methods run on the camera's serialized authentication chain.
  duplicate(ev) {
    if (!ev.isKeyframe || !this.camera(ev.track)) return false;
    let key;
    try { key = keyOf(ev.track, ev.groupId, decodeSFrameHeader(ev.payload)); }
    catch { return false; }
    if (ev.keyRecovered) {
      const slot = this.slots.get(key);
      return !slot?.submitted || slot.submitted !== ev.keyTicket ||
        slot.until <= performance.now() || this.session.aliasToTrack.get(slot.alias) !== slot.track;
    }
    const old = this.recent.get(key);
    if (!old || old.until <= performance.now() || !old.recovered || !same(old.payload, ev.payload)) return false;
    this.stats.duplicates++;
    return true;
  }

  authenticated(ev) {
    if (this.closed || !ev.isKeyframe || !this.camera(ev.track)) return;
    const key = keyOf(ev.track, ev.groupId, decodeSFrameHeader(ev.payload));
    if (ev.keyRecovered && this.slots.get(key)?.missing === 3) this.stats.recoveredThree++;
    this.drop(key);
    if (this.recent.size >= 128) this.recent.delete(this.recent.keys().next().value);
    this.recent.set(key, {until: performance.now() + 3000,
      recovered: ev.keyRecovered, payload: ev.keyRecovered ? ev.payload.slice() : null});
    if (ev.keyRecovered) {
      this.stats.recovered++;
      try {
        this.onRecovered?.({pts: Number(ev.timestampUs), at: performance.timeOrigin + performance.now()});
      } catch { /* A diagnostic callback must not disturb SFrame. */ }
    }
  }

  close() {
    this.closed = true;
    this.recent.clear();
    for (const key of this.slots.keys()) this.drop(key);
  }
}
