// CDP injects this observer only during the unencrypted two-party call.
// Match the actual camera bytes across the relay before checking what the
// browser painted. A decoder can discard a reference picture before output.
(async role => {
  const {LunaCastSession} = await import("./lunacast_client.js");
  const session = LunaCastSession.prototype;
  async function identify(bytes, timestamp, key, track = null) {
    const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", bytes));
    const id = Array.from(digest, b => b.toString(16).padStart(2, "0")).join("");
    return {id: String(timestamp) + "/" + id, key, track};
  }
  if (role === "publisher") {
    const {publishTrack, publishLocFrame} = session;
    const tracks = new Map();
    const records = [];
    session.publishTrack = function(ns, name, alias) {
      if (name.startsWith("video-")) tracks.set(alias, name);
      return publishTrack.apply(this, arguments);
    };
    session.publishLocFrame = function(frame) {
      const track = tracks.get(frame.trackAlias);
      if (track) records.push(identify(frame.payload, frame.timestampUs,
        frame.isKeyframe && frame.objectId === 0n, track));
      return publishLocFrame.apply(this, arguments);
    };
    window.simulcastProbe = {
      frames: () => Promise.all(records),
      restore() {
        session.publishTrack = publishTrack;
        session.publishLocFrame = publishLocFrame;
        delete window.simulcastProbe;
      },
    };
    return;
  }

  const {connect} = session;
  const canvas = CanvasRenderingContext2D.prototype;
  const {drawImage} = canvas;
  const Decoder = window.VideoDecoder;
  const stats = {requests: [], aliases: [], layers: [], decoderErrors: [], maxGapMs: 0};
  const outputs = new WeakMap();
  const cameraInputs = new Set();
  let lastPaint;
  let restoreSession;
  const camera = track => track?.namespace.at(-1) === "alice" && track.name.startsWith("video-");
  session.connect = async function(opts) {
    const connected = await connect.call(this, opts);
    const {client, onEvent} = this;
    const {scheduleLocMeta} = client;
    this.onEvent = ev => {
      if (ev.type === "SubscribeAccepted" && camera(this.streamIdToTrack.get(ev.streamId))) {
        stats.requests.push({stream: String(ev.streamId), alias: String(ev.trackAlias)});
      }
      return onEvent.call(this, ev);
    };
    client.scheduleLocMeta = function(frame) {
      const meta = scheduleLocMeta.call(this, frame);
      if (camera(meta?.track)) {
        const alias = String(frame.trackAlias);
        if (!stats.aliases.includes(alias)) stats.aliases.push(alias);
      }
      return meta;
    };
    restoreSession = () => {
      this.onEvent = onEvent;
      client.scheduleLocMeta = scheduleLocMeta;
    };
    return connected;
  };
  window.VideoDecoder = class extends Decoder {
    constructor(init) {
      const inputs = [];
      super({...init, output(frame) {
        outputs.set(frame, inputs);
        init.output(frame);
      }, error(e) {
        stats.decoderErrors.push(e.message);
        init.error(e);
      }});
      this.inputs = inputs;
    }
    decode(chunk) {
      const data = new Uint8Array(chunk.byteLength);
      chunk.copyTo(data);
      this.inputs.push(identify(data, chunk.timestamp, chunk.type === "key"));
      try {
        super.decode(chunk);
      } catch (e) {
        stats.decoderErrors.push(e.message);
        throw e;
      }
    }
  };
  canvas.drawImage = function(frame, ...args) {
    const result = drawImage.call(this, frame, ...args);
    if (frame instanceof VideoFrame && this.canvas.closest('article[data-uid="alice"]')) {
      const now = performance.now();
      if (lastPaint != null) stats.maxGapMs = Math.max(stats.maxGapMs, now - lastPaint);
      lastPaint = now;
      const inputs = outputs.get(frame);
      if (!inputs) throw new Error("Painted camera frame has no decoder output");
      // Only count decoders identified by Alice's camera canvas. Screen
      // sharing can produce the same dimensions and presentation times.
      cameraInputs.add(inputs);
      const size = frame.displayWidth + "x" + frame.displayHeight;
      if (stats.layers.at(-1)?.size !== size) stats.layers.push({size, draws: 0});
      stats.layers.at(-1).draws++;
    }
    return result;
  };
  window.simulcastProbe = {
    stats,
    frames: () => Promise.all([...cameraInputs].flat()),
    restore() {
      restoreSession();
      session.connect = connect;
      canvas.drawImage = drawImage;
      window.VideoDecoder = Decoder;
      delete window.simulcastProbe;
    },
  };
})
