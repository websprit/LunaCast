// Watch Bob's real subscription, including the alias from each incoming
// subgroup header. The catalog name stays fixed while the SFU switches tracks.
(async () => {
  const {LunaCastSession} = await import("./lunacast_client.js");
  const {connect} = LunaCastSession.prototype;
  const canvas = CanvasRenderingContext2D.prototype;
  const {drawImage} = canvas;
  const Decoder = window.VideoDecoder;
  const stats = {requests: [], aliases: [], layers: [], decoderErrors: [], maxGapMs: 0};
  const keyframes = new Set();
  const decoded = new WeakMap();
  let lastPaint;
  let restoreSession;
  const camera = track => track?.namespace.at(-1) === "alice" && track.name.startsWith("video-");
  LunaCastSession.prototype.connect = async function(opts) {
    const connected = await connect.call(this, opts);
    const {client, onEvent} = this;
    const {scheduleLocMeta} = client;
    this.onEvent = ev => {
      if (ev.type === "SubscribeAccepted" && camera(this.streamIdToTrack.get(ev.streamId))) {
        stats.requests.push({stream: String(ev.streamId), alias: String(ev.trackAlias)});
      }
      // Both the Wasm demuxer and the fast path emit MediaFrame events.
      if (ev.type === "MediaFrame" && camera(ev.track) && ev.isKeyframe && ev.objectId === 0n) {
        keyframes.add(Number(ev.timestampUs));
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
      // The player can decode a late IDR for reference without painting it.
      // Associate input and output within this decoder, before the player
      // discards hidden frames. A screen decoder can reuse the same PTS.
      const pending = new Map();
      let layer;
      super({...init, output(frame) {
        const size = frame.displayWidth + "x" + frame.displayHeight;
        if (layer?.size !== size) {
          const key = pending.get(frame.timestamp) === "key" && keyframes.has(frame.timestamp);
          layer = {size, key, draws: 0};
        }
        pending.delete(frame.timestamp);
        decoded.set(frame, layer);
        init.output(frame);
      }, error(e) {
        stats.decoderErrors.push(e.message);
        init.error(e);
      }});
      this.pending = pending;
    }
    decode(chunk) {
      this.pending.set(chunk.timestamp, chunk.type);
      try {
        super.decode(chunk);
      } catch (e) {
        this.pending.delete(chunk.timestamp);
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
      const layer = decoded.get(frame);
      if (!layer) throw new Error("Painted camera frame has no decoder output");
      if (stats.layers.at(-1) !== layer) stats.layers.push(layer);
      layer.draws++;
    }
    return result;
  };
  window.simulcastProbe = {
    stats,
    restore() {
      restoreSession();
      LunaCastSession.prototype.connect = connect;
      canvas.drawImage = drawImage;
      window.VideoDecoder = Decoder;
      delete window.simulcastProbe;
    },
  };
})();
