// MSF `draft-ietf-moq-msf-02` Event Timeline helper & session wrapper (`@lunacast/client`).
// Supports synchronized live captions, chat, active speaker signaling, and AI Agent Barge-In events.

function isNonNegSafeInt(v) {
  return typeof v === "number" && Number.isInteger(v) && v >= 0 && v <= Number.MAX_SAFE_INTEGER;
}

/**
 * Validate and normalize an array of MSF `eventtimeline` records (`T`, `L`, or `M` + `data`).
 */
export function validateEventTimelineRecords(records) {
  if (!Array.isArray(records)) {
    throw new TypeError("eventtimeline payload must be an Array of records");
  }
  for (let i = 0; i < records.length; i++) {
    const r = records[i];
    if (!r || typeof r !== "object" || Array.isArray(r)) {
      throw new TypeError(`eventtimeline record[${i}] must be a plain Object`);
    }
    if (!Object.prototype.hasOwnProperty.call(r, "data")) {
      throw new TypeError(`eventtimeline record[${i}] missing required 'data' field`);
    }
    const hasT = Object.prototype.hasOwnProperty.call(r, "T");
    const hasL = Object.prototype.hasOwnProperty.call(r, "L");
    const hasM = Object.prototype.hasOwnProperty.call(r, "M");
    const idxCount = (hasT ? 1 : 0) + (hasL ? 1 : 0) + (hasM ? 1 : 0);
    if (idxCount !== 1) {
      throw new RangeError(`eventtimeline record[${i}] must contain exactly one of 'T', 'L', or 'M'`);
    }
    if (hasT && !isNonNegSafeInt(r.T)) {
      throw new RangeError(`eventtimeline record[${i}].T must be a non-negative integer`);
    }
    if (hasM && !isNonNegSafeInt(r.M)) {
      throw new RangeError(`eventtimeline record[${i}].M must be a non-negative integer`);
    }
    if (hasL) {
      if (!Array.isArray(r.L) || r.L.length !== 2 || !isNonNegSafeInt(r.L[0]) || !isNonNegSafeInt(r.L[1])) {
        throw new RangeError(`eventtimeline record[${i}].L must be [groupId, objectId]`);
      }
    }
  }
  return records;
}

export function encodeEventTimelineJson(records) {
  validateEventTimelineRecords(records);
  return JSON.stringify(records);
}

export function decodeEventTimelineJson(jsonText) {
  const parsed = typeof jsonText === "string" ? JSON.parse(jsonText) : jsonText;
  return validateEventTimelineRecords(parsed);
}

/**
 * High-level MSF `eventtimeline` + AI Barge-In controller attached to a `LunaCastSession`.
 */
export class EventTimelineClient {
  constructor(session) {
    if (!session || typeof session !== "object") {
      throw new TypeError("EventTimelineClient requires a LunaCastSession instance");
    }
    this.session = session;
    this._recordListeners = new Set();
    this._abortListeners = new Set();
    this._nextGroupByAlias = new Map();
    this._disposed = false;

    this._prevOnEvent = session.onEvent || (() => {});
    this._wrappedOnEvent = (ev) => {
      this._prevOnEvent(ev);
      if (this._disposed) return;
      if (ev && ev.type === "EventTimelineUpdated") {
        for (const fn of this._recordListeners) {
          fn(ev);
        }
      } else if (ev && ev.type === "SubgroupAborted") {
        for (const fn of this._abortListeners) {
          fn(ev);
        }
      }
    };
    session.onEvent = this._wrappedOnEvent;
  }

  dispose() {
    if (this._disposed) return;
    this._disposed = true;
    this._recordListeners.clear();
    this._abortListeners.clear();
    if (this.session.onEvent === this._wrappedOnEvent) {
      this.session.onEvent = this._prevOnEvent;
    }
  }

  onRecords(listener) {
    this._recordListeners.add(listener);
    return () => this._recordListeners.delete(listener);
  }

  onSubgroupAborted(listener) {
    this._abortListeners.add(listener);
    return () => this._abortListeners.delete(listener);
  }

  async publishTrack(nsParts, trackName = "events", trackAlias = 2n) {
    const aliasBig = BigInt(trackAlias);
    this._nextGroupByAlias.set(aliasBig, 1n);
    return this.session.publishTrack(nsParts, trackName, aliasBig);
  }

  async subscribeTrack(nsParts, trackName = "events", opts = {}) {
    return this.session.subscribeEventTimeline(nsParts, trackName, opts);
  }

  _allocGroup(aliasBig, explicitGroupId) {
    if (explicitGroupId !== undefined && explicitGroupId !== null) {
      return BigInt(explicitGroupId);
    }
    const cur = this._nextGroupByAlias.get(aliasBig) ?? 1n;
    this._nextGroupByAlias.set(aliasBig, cur + 1n);
    return cur;
  }

  async publishRecords(trackAlias, records, { groupId = null, objectId = 0n, gzip = false } = {}) {
    validateEventTimelineRecords(records);
    const aliasBig = BigInt(trackAlias);
    const gid = this._allocGroup(aliasBig, groupId);
    return this.session.publishEventTimeline({
      trackAlias: aliasBig,
      groupId: gid,
      objectId: BigInt(objectId),
      records,
      gzip,
    });
  }

  async sendWallclockEvent(trackAlias, data, { timestampMs = Date.now(), gzip = false } = {}) {
    return this.publishRecords(trackAlias, [{ T: Math.trunc(timestampMs), data }], { gzip });
  }

  async sendLocationEvent(trackAlias, refGroupId, refObjectId, data, { gzip = false } = {}) {
    return this.publishRecords(
      trackAlias,
      [{ L: [Number(refGroupId), Number(refObjectId)], data }],
      { gzip },
    );
  }

  async sendMediaPtsEvent(trackAlias, ptsMs, data, { gzip = false } = {}) {
    return this.publishRecords(trackAlias, [{ M: Math.trunc(ptsMs), data }], { gzip });
  }

  async sendBargeIn(trackAlias, reason = "user_speaking") {
    return this.sendWallclockEvent(trackAlias, { type: "barge_in", reason });
  }
}
