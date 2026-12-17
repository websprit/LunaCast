// A receiver acknowledges the first authenticated copy of a camera IDR.
// The publisher measures an upper bound including the return trip. No
// wall-clock synchronization, receiver timestamps or remote size claims.
import {decodeSFrameHeader} from "./e2ee_crypto.js";

export const ACK_KIND = "lc-idr-ack-v1";
export const ACK_TRACK = "events-" + ACK_KIND + "-sframe";
const CAMERA = /^video-(180|360|720|1080)p(-h265)?-sframe$/;
const MAX_RECORD = 512;
const MAX_AGE_MS = 2000;
const BUSY = 11 / 32;
const encoder = new TextEncoder();
const decoder = new TextDecoder("utf-8", {fatal: true});

// The ACK track is visible to other publishers too. Match the entire
// encrypted token against a local admission, including its intended UID.
function token(uid, name, frame) {
  const {kid, ctr} = decodeSFrameHeader(frame.payload);
  return JSON.stringify([uid, name, String(frame.groupId), String(kid), String(ctr)]);
}

// Bound both starts per 250 ms and unfinished operations. These
// best-effort events never wait behind other feedback.
function admit(window, now, limit) {
  if (now >= window.until) {
    window.until = now + 250;
    window.started = 0;
  }
  if (window.active >= limit || window.started >= limit) return false;
  window.started++;
  window.active++;
  return true;
}

export class CameraKeyDelivery {
  constructor({session, room, uid, context, encryptor, alias, onSample}) {
    if (!context || !encryptor || session.transportKind !== "webtransport") {
      throw Error("Keyframe ACKs require encrypted WebTransport");
    }
    Object.assign(this, {session, room, uid, context, encryptor, alias, onSample});
    this.name = ACK_TRACK;
    this.accepted = false;
    this.pending = new Map();
    this.until = 0;
    this.recent = new Set();
    this.counter = 0n;
    this.outbound = {active: 0, started: 0, until: 0};
    this.inbound = {active: 0, started: 0, until: 0};
    this.stats = {ackSent: 0, ackBytes: 0, ackReceived: 0, ackDelayMs: 0,
      ackInvalid: 0, ackSkipped: 0, maxAckViewers: 0};
  }

  source(frame, now = performance.now()) {
    if (this.closed || !frame.isKeyframe || frame.objectId !== 0n ||
        !CAMERA.test(frame.name) || !Number.isFinite(now)) return;
    let key;
    try { key = token(this.uid, frame.name, frame); }
    catch { this.stats.ackSkipped++; return; }
    if (this.pending.has(key)) return;
    if (this.pending.size >= 32) this.pending.delete(this.pending.keys().next().value);
    this.pending.set(key, {start: now, bytes: frame.payload.length, viewers: new Set(), slowest: -Infinity});
    this.until = Math.max(this.until, now + MAX_AGE_MS);
  }

  remote(track) {
    const ns = track?.namespace;
    if (ns?.length === 3 && ns[0] === "room" && ns[1] === this.room &&
        typeof ns[2] === "string" && ns[2] !== this.uid) return ns[2];
  }

  async authenticated(ev) {
    if (this.closed || !this.accepted || !ev.isKeyframe || ev.objectId !== 0n) return;
    const publisher = this.remote(ev.track);
    if (!publisher || !CAMERA.test(ev.track.name)) return;
    const now = performance.now();
    if (this.session.mediaSendOccupancy >= BUSY || !admit(this.outbound, now, 4)) {
      this.stats.ackSkipped++;
      return;
    }
    try {
      const key = token(publisher, ev.track.name, ev);
      if (this.recent.has(key)) return;
      if (this.recent.size >= 128) this.recent.delete(this.recent.values().next().value);
      this.recent.add(key);
      const groupId = ++this.counter;
      const wire = await this.encryptor.fn(encoder.encode(key), groupId, 0n, false);
      if (this.closed || !this.accepted) return;
      if (performance.now() - now > 80 || this.session.mediaSendOccupancy >= BUSY) {
        this.stats.ackSkipped++;
        return;
      }
      const data = btoa(String.fromCharCode(...wire));
      const records = JSON.stringify([{T: 0, data}]);
      if (records.length > MAX_RECORD || !await this.session.publishEventTimeline(
        {trackAlias: this.alias, groupId, records}, {sendOrder: 1, isVital: false},
      )) { this.stats.ackSkipped++; return; }
      this.stats.ackSent++;
      this.stats.ackBytes += records.length;
    } catch {
      this.stats.ackSkipped++;
    } finally {
      this.outbound.active--;
    }
  }

  async receive(ev) {
    const viewer = this.remote(ev.track);
    if (this.closed || !viewer || ev.track.name !== ACK_TRACK || !this.pending.size) return;
    const now = performance.now();
    if (now > this.until) { this.pending.clear(); return; }
    const data = ev.records?.[0]?.data;
    if (ev.objectId !== 0n || ev.records?.length !== 1 || typeof data !== "string" ||
        data.length > MAX_RECORD) { this.stats.ackInvalid++; return; }
    if (!admit(this.inbound, now, 16)) { this.stats.ackSkipped++; return; }
    let entry;
    try {
      const wire = Uint8Array.from(atob(data), ch => ch.charCodeAt(0));
      const {plaintext} = await this.context.decryptFrameWithMeta(wire, viewer, ACK_KIND, ev.groupId, 0n, false);
      entry = this.pending.get(decoder.decode(plaintext));
    } catch {
      this.stats.ackInvalid++;
      return;
    } finally {
      this.inbound.active--;
    }
    if (!entry || entry.viewers.has(viewer) || entry.viewers.size >= 32) return;
    const elapsed = performance.now() - entry.start;
    if (elapsed < 0 || elapsed > MAX_AGE_MS) return;
    const delay = Math.max(1, Math.ceil(elapsed));
    entry.viewers.add(viewer);
    this.stats.maxAckViewers = Math.max(this.stats.maxAckViewers, entry.viewers.size);
    this.stats.ackReceived++;
    this.stats.ackDelayMs += delay;
    // Do not repeatedly reduce the encoder target for a burst of ACKs
    // from the same GOP. Only report a new tail at least 50 ms slower.
    if (delay < entry.slowest + 50) return;
    entry.slowest = delay;
    try { this.onSample?.(delay, entry.bytes); }
    catch { this.stats.ackSkipped++; }
  }

  close() {
    this.closed = true;
    this.recent.clear();
    this.pending.clear();
  }
}
