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
      return onEvent.call(this, ev);
    };
    client.scheduleLocMeta = function(frame) {
      const meta = scheduleLocMeta.call(this, frame);
      if (camera(meta?.track)) {
        const alias = String(frame.trackAlias);
        if (!stats.aliases.includes(alias)) stats.aliases.push(alias);
        if (meta.isKeyframe && frame.objectId === 0n) keyframes.add(Number(meta.timestampUs));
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
      super({...init, error(e) {
        stats.decoderErrors.push(e.message);
        init.error(e);
      }});
    }
    decode(chunk) {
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
      const size = frame.displayWidth + "x" + frame.displayHeight;
      const key = keyframes.delete(frame.timestamp);
      if (stats.layers.at(-1)?.size !== size) stats.layers.push({size, key, draws: 0});
      stats.layers.at(-1).draws++;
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
