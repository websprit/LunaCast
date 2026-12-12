// Each microphone Opus packet has its own MOQT group. A missing packet
// should cost at most three 20 ms packet intervals, even if the sender has
// stopped. Multi-object TTS subgroups also use the object id for ordering.
const WAIT_MS = 60;
const MAX_PACKETS = 5;
const MAX_BYTES = 24 * 1024;

function before(a, b) {
  return a.groupId < b.groupId || (a.groupId === b.groupId && a.objectId < b.objectId);
}

function follows(a, b) {
  return a.groupId === b.groupId
    ? a.objectId === b.objectId + 1n
    : a.groupId === b.groupId + 1n && a.objectId === 0n;
}

export class AudioFrameOrder {
  constructor(submit) {
    this.submit = submit;
    this.pending = [];
    this.reset();
  }

  clearPending() {
    clearTimeout(this.timer);
    this.timer = null;
    this.pending.length = 0;
    this.bytes = 0;
  }

  reset() {
    this.clearPending();
    this.last = null;
  }

  emit(ev, restarted = false) {
    // Retain location only. The original QUIC read may be much larger.
    const {groupId, objectId, timestampUs, sframeKid} = ev;
    this.last = {groupId, objectId, timestampUs, sframeKid};
    this.submit(ev, restarted);
  }

  drain(expired) {
    while (this.pending.length && (expired || follows(this.pending[0], this.last))) {
      const ev = this.pending.shift();
      this.bytes -= ev.payload.byteLength;
      this.emit(ev);
    }
    if (!this.pending.length) this.clearPending();
  }

  push(ev) {
    if (typeof ev.objectId !== "bigint") ev = {...ev, objectId: BigInt(ev.objectId || 0)};
    const last = this.last;
    if (!last) return this.emit(ev);
    if (!before(last, ev)) {
      // A reloaded publisher may start numbering again, but an authenticated
      // KID must never regress even when a very old packet finally arrives.
      if (ev.sframeKid != null && ev.sframeKid === last.sframeKid) return;
      if ((ev.groupId <= 8n && last.groupId > 16n) ||
          ev.timestampUs + 2_000_000n < last.timestampUs) {
        this.reset();
        this.emit(ev, true);
      }
      return;
    }
    if (last.sframeKid !== ev.sframeKid) {
      this.clearPending();
      return this.emit(ev);
    }
    if (follows(ev, last)) {
      this.emit(ev);
      if (this.pending.length) this.drain(false);
      return;
    }

    let i = 0;
    while (i < this.pending.length && before(this.pending[i], ev)) i++;
    if (i < this.pending.length && !before(ev, this.pending[i])) return;
    const n = ev.payload.byteLength;
    if (this.pending.length >= MAX_PACKETS || this.bytes + n > MAX_BYTES) {
      // Flush synchronously, including this packet, without copying it.
      this.pending.splice(i, 0, ev);
      this.bytes += n;
      this.drain(true);
      return;
    }
    this.pending.splice(i, 0, {...ev, payload: ev.payload.slice()});
    this.bytes += n;
    if (this.timer === null) this.timer = setTimeout(() => this.drain(true), WAIT_MS);
  }
}
