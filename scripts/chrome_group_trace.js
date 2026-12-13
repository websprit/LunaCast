// Installed on the two single-camera netem pages before join. The caller
// supplies the local sender label. Never export tracks, stream IDs or keys.
(async (local, traceQuic = false) => {
  const {LunaCastSession} = await import("./lunacast_client.js");
  const {WasmLunaClient} = await import("./lunacast_wasm.js");
  const {CameraSendBudget} = await import("./camera_send.js");
  const remote = local === "sender1" ? "sender2" : "sender1";
  const events = window.netemGroupEvents = [];
  const mark = (publisher, label, value = null) => {
    events.push([performance.timeOrigin + performance.now(), publisher, label, value]);
  };
  const session = LunaCastSession.prototype;
  if (traceQuic) {
    const writes = window.netemGroupWrites = [];
    const execute = session._execAction;
    session._execAction = function (act) {
      if (act.type === "WriteStream" && act.data.length &&
          this.streamIdToTrack.get(act.streamId)?.name.startsWith("video-")) {
        writes.push([Number(act.streamId), act.data.length]);
      }
      return execute.apply(this, arguments);
    };
  }
  const {connect, updatePause, publishLocFrame} = session;
  let requestSeq = 0;
  session.updatePause = function (sid, paused, keyframe) {
    if (!keyframe || paused || !this.streamIdToTrack.get(sid)?.name.startsWith("video-")) {
      return updatePause.apply(this, arguments);
    }
    const seq = ++requestSeq;
    mark(remote, "request", seq);
    const result = updatePause.apply(this, arguments);
    // Resolution only indicates local control processing, not a transport ACK.
    result.then(ok => mark(remote, ok ? "request_ok" : "request_rejected", seq),
      () => mark(remote, "request_error", seq));
    return result;
  };

  // Identify the camera lane at synchronous allocation, before the SDK
  // awaits its first write. Audio can receive identical update messages.
  const {publishTrack} = WasmLunaClient.prototype;
  let cameraSid;
  WasmLunaClient.prototype.publishTrack = function (ns, name) {
    const sid = publishTrack.apply(this, arguments);
    if (name.startsWith("video-")) cameraSid = sid;
    return sid;
  };
  session.connect = function () {
    const handle = this.onEvent;
    this.onEvent = ev => {
      if (ev.type === "PublisherUpdateRequested" && ev.streamId === cameraSid) {
        if (ev.requestKeyframe) mark(local, "publisher_request");
        else if (ev.paused === false) mark(local, "publisher_resume");
        else if (ev.paused === true) mark(local, "publisher_pause");
      } else if (ev.type === "MediaFrame" && ev.isKeyframe && ev.track.name.startsWith("video-")) {
        mark(remote, "receive_idr", Number(ev.groupId));
      }
      return handle.call(this, ev);
    };
    return connect.apply(this, arguments);
  };

  // IDR submissions have their own sequence. Only encoder output determines
  // the actual group, and WebCodecs can produce additional keyframes.
  const {beginFrame} = CameraSendBudget.prototype;
  let encodeSeq = 0;
  CameraSendBudget.prototype.beginFrame = function (layer, now) {
    const forced = layer.needsKeyframe;
    const idr = beginFrame.call(this, layer, now);
    if (idr) mark(local, forced ? "encode_forced" : "encode_periodic", ++encodeSeq);
    return idr;
  };
  session.publishLocFrame = function (frame) {
    if (!frame.isAudio && frame.isKeyframe) mark(local, "publish_idr", Number(frame.groupId));
    return publishLocFrame.apply(this, arguments);
  };
})
