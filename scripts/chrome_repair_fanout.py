"""One encrypted publisher, three receive-only Chrome tabs and a real SFU.

Run via bench_chrome_k8s.py --repair-fanout. This is a causal fault-injection
check. Neither the synthetic delays nor the resulting timings measure loss.
"""

import json
import re
import secrets
import time

import e2e_chrome_meeting as meeting


VIEWERS = ("viewer1", "viewer2", "viewer3")
HOLD_MS = 843
RESPONSE_MS = 60

# Only delay the actual unidirectional writes. Gap detection, FETCH, SFrame,
# WebCodecs and painting run through the meeting's normal production path.
_JOIN = r"""
(async (opts, endpoint, holdMs, responseMs) => {
  const {LunaCastSession} = await import('./lunacast_client.js');
  const {WasmLunaClient} = await import('./lunacast_wasm.js');
  const {CameraRepair} = await import('./camera_repair.js');
  const clock = () => performance.timeOrigin + performance.now();
  const sleep = ms => new Promise(done => setTimeout(done, ms));
  const p = window.fanout = {opens: [], published: [], events: [], decoded: [], drawn: []};
  window.WebTransport = class extends WebTransport {
    constructor(url, options) {
      super(url, options);
      p.opens.push(url === endpoint);
    }
  };
  const publish = LunaCastSession.prototype.publishTrack;
  LunaCastSession.prototype.publishTrack = function(ns, name, ...args) {
    p.published.push(name);
    return publish.call(this, ns, name, ...args);
  };
  function record(stage, ev) {
    if (ev.objectId !== 5n || ev.track.name !== 'video-720p-sframe' ||
        ev.track.namespace.join('/') !== 'room/netem/sender1') return;
    p.events.push({stage, at: clock(), group: Number(ev.groupId), sid: String(ev.streamId),
                   pts: Number(ev.timestampUs ?? 0), bytes: ev.payload?.length ?? 0});
  }
  if (opts.uid === 'sender1') {
    let held;
    const send = LunaCastSession.prototype.publishLocFrame;
    LunaCastSession.prototype.publishLocFrame = function(frame) {
      if (!frame.isAudio && !frame.isKeyframe && p.armed && frame.objectId === 5n) {
        p.armed = false;
        held = frame.payload;
        p.target = {group: Number(frame.groupId), pts: Number(frame.timestampUs), bytes: held.length};
      }
      if (p.target && !frame.isAudio && Number(frame.groupId) === p.target.group &&
          frame.objectId === 6n) p.target.next = Number(frame.timestampUs);
      return send.call(this, frame);
    };
    const lookup = CameraRepair.prototype.lookup;
    CameraRepair.prototype.lookup = function(ev) {
      const found = lookup.call(this, ev);
      record('lookup', {...ev, ...found});
      return found;
    };
    const execute = LunaCastSession.prototype._execUniAction;
    LunaCastSession.prototype._execUniAction = async function(act) {
      if (held && act.payload === held) {
        held = null;
        p.target.start = clock();
        await sleep(holdMs);
        p.target.release = clock();
      } else if (p.target && act.data?.[0] === 0x05) {
        // Keep the FETCH response in flight long enough for the other
        // two independent gap timers to join the same upstream request.
        const start = clock();
        await sleep(responseMs);
        p.target.responseDelay = clock() - start;
      }
      return execute.call(this, act);
    };
  } else {
    // Exercise the meeting's receive-only path while retaining its real
    // subscription, decoder, rendering, transport and key management.
    window.VideoEncoder = window.AudioEncoder = undefined;
    const request = WasmLunaClient.prototype.requestRepair;
    WasmLunaClient.prototype.requestRepair = function(namespace, name, groupId, objectId) {
      const streamId = request.call(this, namespace, name, groupId, objectId);
      if (streamId != null) record('request', {track: {namespace, name}, groupId, objectId, streamId});
      return streamId;
    };
    for (const method of ['receive', 'authenticated', 'duplicate']) {
      const original = CameraRepair.prototype[method];
      CameraRepair.prototype[method] = function(ev, ...args) {
        // authenticated() also receives the KID from successful decryption.
        const result = original.call(this, ev, ...args);
        if (method === 'receive' || (method === 'authenticated' && ev.fetched) ||
            (method === 'duplicate' && result && !ev.fetched)) record(method, ev);
        return result;
      };
    }
    const decoded = new WeakSet();
    window.VideoDecoder = class extends VideoDecoder {
      constructor(init) {
        super({...init, output: frame => {
          decoded.add(frame);
          p.decoded.push([frame.timestamp, clock()]);
          init.output(frame);
        }});
      }
    };
    const draw = CanvasRenderingContext2D.prototype.drawImage;
    CanvasRenderingContext2D.prototype.drawImage = function(frame, ...args) {
      const result = draw.call(this, frame, ...args);
      if (decoded.delete(frame)) p.drawn.push([frame.timestamp, clock()]);
      return result;
    };
  }
  await window.__lunacastMeeting.join(opts);
  return window.__lunacastMeeting.snapshot().joined;
})
"""


def _check_viewer(uid, probe, target):
    events = [ev for ev in probe["events"] if ev["group"] == target["group"]]
    if [ev["stage"] for ev in events] != ["request", "receive", "authenticated", "duplicate"]:
        raise RuntimeError(f"{uid} expected one FETCH, authenticated repair and late duplicate, got {events}")
    request, received, auth, duplicate = events
    if (len({ev["sid"] for ev in events[:3]}) != 1 or
            any((ev["pts"], ev["bytes"]) != (target["pts"], target["bytes"]) for ev in events[1:])):
        raise RuntimeError(f"{uid} mismatched repair stream or object: {events}")
    decoded = [at for pts, at in probe["decoded"] if pts == target["pts"]]
    drawn = [at for pts, at in probe["drawn"] if pts == target["next"]]
    if (len(decoded) != 1 or len(drawn) != 1 or
            not target["start"] <= request["at"] <= received["at"] <= auth["at"] <= decoded[0]
            <= drawn[0] < target["release"] <= duplicate["at"]):
        raise RuntimeError(f"{uid} missing timely P5 decode or P6 draw: {events}, {decoded=}, {drawn=}")
    start = target["start"]
    return {**{ev["stage"]: round(ev["at"] - start, 1) for ev in events},
            "decoded": round(decoded[0] - start, 1), "nextDraw": round(drawn[0] - start, 1)}


def verify_repair_fanout(cdp, web_port, access_code, wt_url, *, mode="full"):
    sessions = {}
    preset = "adaptive-repair" if mode == "full" else meeting.ADAPTIVE_PRESETS[mode]
    key = secrets.token_hex(12)
    try:
        for uid in ("sender1", *VIEWERS):
            url = f"https://127.0.0.1:{web_port}/meeting.html?room=netem&uid={uid}"
            sid = sessions[uid] = meeting.create_page_session(cdp, url)
            meeting.wait_meeting_ready(cdp, sid)
            opts = dict(room="netem", uid=uid, mode="wt", videoMode=preset,
                        accessCode=access_code, e2eeKey=key)
            args = ", ".join(map(json.dumps, [opts, wt_url, HOLD_MS, RESPONSE_MS]))
            if not meeting.eval_await(cdp, sid, f"{_JOIN}({args})"):
                raise RuntimeError(f"{uid} failed to join the fan-out room")
        for uid in VIEWERS:
            meeting.poll_snapshot(cdp, sessions[uid], lambda snap: snap["stats"]["decodedVideoFrames"] >= 10,
                                  f"{uid} decoding sender1")
        sender = sessions["sender1"]
        if mode == "idr":
            # All three distinct viewers must acknowledge the same admitted
            # IDR. Aggregate ACK counts across several groups cannot prove it.
            meeting.poll_snapshot(cdp, sender, lambda snap: snap["cameraKey"]["maxAckViewers"] == len(VIEWERS),
                                  "three authenticated receipts for one IDR")
        meeting.eval_await(cdp, sender, "window.fanout.armed = true")
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            target = meeting.eval_await(cdp, sender, "window.fanout.target")
            if target and target.get("release") and all(
                meeting.eval_await(cdp, sessions[uid], "window.fanout.events.some(e => "
                                   f"e.group === {target['group']} && e.stage === 'duplicate')")
                for uid in VIEWERS
            ):
                break
            time.sleep(0.05)
        if not target or not target.get("release") or not target.get("next"):
            raise RuntimeError(f"Missing delayed P5 or following P6: {target}")
        elapsed = target["release"] - target["start"]
        if elapsed < HOLD_MS - 1 or target.get("responseDelay", 0) < RESPONSE_MS - 1:
            raise RuntimeError(f"Missing injected delay: {target}")
        results = {}
        for uid, sid in sessions.items():
            snap = meeting.eval_await(cdp, sid, "window.__lunacastMeeting.snapshot()")
            probe = meeting.eval_await(cdp, sid, "window.fanout")
            repair = snap.get("cameraRepair")
            if (not snap["joined"] or snap["uid"] != uid or snap["transport"] != "WebTransport"
                    or not snap["e2eeEnabled"] or snap["stats"]["e2eeAuthFailures"]
                    or not repair or repair["invalid"] or probe["opens"] != [True]):
                raise RuntimeError(f"{uid} failed encrypted WT checks, repair stats: {repair}")
            if mode == "idr":
                stats = snap["cameraKey"]
                if stats["invalid"] or stats["ackInvalid"] or (uid != "sender1" and not stats["ackSent"]):
                    raise RuntimeError(f"{uid} failed IDR feedback checks")
            if uid == "sender1":
                lookups = [ev for ev in probe["events"] if ev["group"] == target["group"]]
                if (len(lookups) != 1 or lookups[0]["pts"] != target["pts"] or
                        lookups[0]["bytes"] != target["bytes"] or not repair["served"]):
                    raise RuntimeError(f"Expected one publisher cache hit for {target}, got {lookups}")
            else:
                expected = ["events-lc-idr-ack-v1-sframe"] if mode == "idr" else []
                if probe["published"] != expected or snap["stats"]["e2eeEncryptedFrames"]:
                    raise RuntimeError(f"{uid} unexpectedly published media")
                results[uid] = _check_viewer(uid, probe, target)
        result = dict(group=target["group"], object=5, bytes=target["bytes"], publisherHits=len(lookups),
                      heldMs=round(elapsed, 1), responseDelayMs=round(target["responseDelay"], 1),
                      viewersMs=results, preset=preset)
        if mode == "idr":
            result["ackViewers"] = len(VIEWERS)
        print("CHROME_REPAIR_FANOUT", json.dumps(result))
        return result
    finally:
        for sid in reversed(sessions.values()):
            meeting.eval_await(cdp, sid, "window.__lunacastMeeting.leave()")


def verify_repair_log(result, log):
    """Correlate the exact P5 in this isolated Pod, without relying on shared clocks."""
    target = f"1 {result['group']} {result['object']}"
    stages, sizes = [], []
    for line in log.splitlines():
        hit = re.fullmatch(rf"LUNA_REPAIR \d+ {target} (\w+) \d+ (\d+)", line)
        if hit:
            stages.append(hit[1])
            if hit[1] == "reply":
                sizes.append(int(hit[2]))
        elif re.fullmatch(rf"LUNA_MEDIA \d+ {target} in_first \d+", line):
            stages.append("original")
    if (stages != ["upstream", "join", "join", "reply", "reply", "reply", "original"]
            or any(size <= result["bytes"] for size in sizes)):
        raise RuntimeError(f"Expected one upstream FETCH and three replies before original: {stages}, {sizes=}")
    print("CHROME_REPAIR_FANOUT_OK", json.dumps(dict(stages=stages, replyWireBytes=sizes)))
