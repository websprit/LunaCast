// The two-tab test has one encrypted camera track in each direction.
// Drop after authentication so transport retransmissions cannot mask the loss.
(async () => {
  const budget = (await import("./camera_send.js")).CameraSendBudget.prototype;
  const order = (await import("./video_reorder.js")).VideoFrameOrder.prototype;
  const canvas = CanvasRenderingContext2D.prototype;
  const {sample, beginFrame} = budget;
  const {push} = order;
  const {drawImage} = canvas;
  const timestamps = new Set();
  const stats = {short_refresh: false, skipped: 0, next_idr_ms: null, first_draw_ms: null, draws: 0};
  let oldKid, lost, recoveryGroup, rotatedLayer;

  // Drive the real low-rate policy without losing control messages.
  budget.sample = function (occupancy, now) {
    // Leave critical pressure after the cut so it cannot act as the backup.
    const floor = this.scale > 0.25 ? 17 / 32 : 11 / 32;
    return sample.call(this, Math.max(floor, occupancy), now);
  };
  budget.beginFrame = function (layer, now) {
    const previous = layer.lastKeyframeKid;
    const periodic = rotatedLayer === layer && layer.shortRefresh && !layer.needsKeyframe;
    const idr = beginFrame.call(this, layer, now);
    if (idr && previous != null && previous !== layer.lastKeyframeKid) rotatedLayer = layer;
    if (idr && periodic && !this.critical && this.scale <= 0.25) stats.short_refresh = true;
    return idr;
  };
  order.push = function (ev) {
    if (ev.sframeKid != null) {
      oldKid ??= this.current?.sframeKid ?? ev.sframeKid;
      if (!lost && ev.isKeyframe && ev.sframeKid !== oldKid) {
        lost = {order: this, kid: ev.sframeKid, group: ev.groupId, at: performance.now()};
        return;
      }
      if (lost?.order === this && lost.kid === ev.sframeKid) {
        if (ev.groupId === lost.group && !ev.isKeyframe && recoveryGroup === undefined) stats.skipped++;
        if (ev.isKeyframe && ev.groupId > lost.group && recoveryGroup === undefined) {
          recoveryGroup = ev.groupId;
          stats.next_idr_ms = performance.now() - lost.at;
        }
        if (ev.groupId === recoveryGroup) timestamps.add(Number(ev.timestampUs));
      }
    }
    return push.call(this, ev);
  };
  canvas.drawImage = function (frame, ...args) {
    const result = drawImage.call(this, frame, ...args);
    if (frame instanceof VideoFrame && timestamps.delete(frame.timestamp)) {
      stats.first_draw_ms ??= performance.now() - lost.at;
      stats.draws++;
    }
    return result;
  };
  window.ratchetLoss = {
    stats,
    restore() {
      canvas.drawImage = drawImage;
      order.push = push;
      budget.sample = sample;
      budget.beginFrame = beginFrame;
      delete window.ratchetLoss;
    },
  };
})();
