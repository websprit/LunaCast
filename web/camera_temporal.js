// Negotiated only by the paired encrypted netem test. The LOC TID is a
// scheduling hint. A bypass requires the authenticated base dependency
// inside SFrame as well as a matching decoder chain.
export class CameraTemporal {
  constructor(layers) {
    if (![2, 3].includes(layers)) throw new RangeError("Expected two or three temporal layers");
    this.layers = layers;
    this.waitMs = 175;
    this.previous = [];
    this.stats = {encoded: 0, base: 0, enhancement: 0, skipped: 0, invalid: 0};
  }

  async supported(config) {
    const result = await VideoEncoder.isConfigSupported({
      ...config, scalabilityMode: "L1T" + this.layers, latencyMode: "realtime", avc: {format: "annexb"},
    });
    return result.supported && result.config.scalabilityMode === "L1T" + this.layers;
  }

  wrap(data, oid, tid) {
    if (!Number.isInteger(tid) || tid < 0 || tid >= this.layers || (oid === 0n && tid !== 0)) {
      this.stats.invalid++;
      this.previous = [];
      return {data, temporalId: 0};
    }
    this.stats.encoded++;
    if (tid === 0) this.stats.base++;
    else this.stats.enhancement++;
    // For each decoding target keep the latest picture at or below
    // that temporal ID. Never infer temporal IDs from frame numbering.
    const distance = oid && this.previous[tid] != null ? Number(oid - this.previous[tid]) : 0;
    for (let i = tid; i < this.layers; ++i) this.previous[i] = oid;
    const bytes = new Uint8Array(data.length + 4);
    bytes.set([0x4c, 0x54, tid, distance > 0 && distance < 256 ? distance : 0]);
    bytes.set(data, 4);
    return {data: bytes, temporalId: tid};
  }

  unwrap(ev) {
    const b = ev.payload;
    if (b.length < 5 || b[0] !== 0x4c || b[1] !== 0x54 || b[2] >= this.layers ||
        (ev.isKeyframe && (b[2] || b[3])) || BigInt(b[3]) > ev.objectId) {
      this.stats.invalid++;
      return ev;
    }
    return {...ev, payload: b.subarray(4), temporalId: b[2],
      previous: b[3] ? ev.objectId - BigInt(b[3]) : null};
  }
}
