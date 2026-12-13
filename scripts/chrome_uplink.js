// Installed only on the two netem pages for --uplink-close-ms. Start the
// real FIN immediately and delay only successful completion notifications.
// A rejection must stay visible to the SDK, including during teardown.
(async (holdMs, sampleMs) => {
  const {LunaCastSession} = await import("./lunacast_client.js");
  const {CameraSendBudget} = await import("./camera_send.js");
  const stats = window.netemProbe.uplink = {hold_ms: holdMs, held: 0, peak: 0, probes: 0};
  let pending = 0;
  let current;
  const elapsed = () => performance.timeOrigin + performance.now() - window.uplinkStart;
  const execute = LunaCastSession.prototype._execUniAction;
  LunaCastSession.prototype._execUniAction = function(action) {
    // The SDK starts the uni stream before its first await. SETUP and
    // subscription control streams do not pass through this method.
    current = this;
    if (pending && elapsed() < sampleMs) stats.peak = Math.max(stats.peak, this.uniInFlight);
    try { return execute.call(this, action); }
    finally { current = undefined; }
  };
  const capture = CameraSendBudget.prototype.captureScale;
  CameraSendBudget.prototype.captureScale = function(...args) {
    const scale = capture.apply(this, args);
    if (pending && scale && this.stalled && elapsed() < sampleMs) stats.probes++;
    return scale;
  };
  const create = WebTransport.prototype.createUnidirectionalStream;
  WebTransport.prototype.createUnidirectionalStream = function(...args) {
    const opening = create.apply(this, args);
    if (current?.wt !== this) return opening;
    return opening.then(stream => {
      const get = stream.getWriter;
      stream.getWriter = function(...args) {
        const writer = get.apply(this, args);
        const close = writer.close;
        writer.close = function(...args) {
          const result = close.apply(this, args);
          const at = elapsed();
          const phase = (at - 1750) % 5000;
          if (!(at >= 1750 && at < sampleMs && phase < holdMs)) return result;
          const release = at + holdMs - phase;
          return result.then(() => {
            const remaining = release - elapsed();
            if (remaining <= 0) return;
            stats.held++;
            pending++;
            return new Promise(resolve => setTimeout(() => {
              pending--;
              resolve();
            }, remaining));
          });
        };
        return writer;
      };
      return stream;
    });
  };
})
