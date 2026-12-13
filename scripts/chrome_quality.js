// Install before join on both same-origin synthetic netem tabs. Reference
// pixels travel only over a private, per-run in-memory BroadcastChannel.
// CDP retrieves aggregate numbers only, never a frame or reference sample.
(async (local, nonce) => {
  if (location.hostname !== "127.0.0.1" || !["sender1", "sender2"].includes(local) ||
      !/^[0-9a-f]{32}$/.test(nonce) || window.netemQuality) {
    throw new Error("Expected a fresh loopback netem page and a shared run ID");
  }
  const {CameraSendBudget} = await import("./camera_send.js");
  const {LunaCastSession} = await import("./lunacast_client.js");
  const remote = local === "sender1" ? "sender2" : "sender1";
  const channel = new BroadcastChannel("netem-quality-" + nonce);
  const width = 320, height = 180;
  const ctx = new OffscreenCanvas(width, height).getContext("2d", {willReadFrequently: true});
  ctx.imageSmoothingQuality = "high";
  const clock = () => performance.timeOrigin + performance.now();
  function luma(frame) {
    ctx.drawImage(frame, 0, 0, width, height);
    const rgba = ctx.getImageData(0, 0, width, height).data;
    const y = new Uint8Array(width * height);
    for (let i = 0, j = 0; i < y.length; ++i, j += 4) {
      y[i] = (77 * rgba[j] + 150 * rgba[j + 1] + 29 * rgba[j + 2] + 128) >> 8;
    }
    return y;
  }
  // Mean local SSIM with disjoint 8x8 blocks (including the partial last
  // row), population moments, 8-bit range, K1=.01, K2=.03. Pool MSE over
  // matched frames before converting to PSNR, capped at 100 dB for equality.
  function compare(a, b) {
    let squared = 0, similarity = 0, blocks = 0;
    for (let top = 0; top < height; top += 8) {
      for (let left = 0; left < width; left += 8) {
        let x = 0, y = 0, xx = 0, yy = 0, xy = 0, n = 0;
        for (let row = top; row < Math.min(top + 8, height); ++row) {
          for (let i = row * width + left, end = i + 8; i < end; ++i) {
            const u = a[i], v = b[i];
            x += u; y += v; xx += u * u; yy += v * v; xy += u * v; ++n;
          }
        }
        squared += xx + yy - 2 * xy;
        x /= n; y /= n;
        const c1 = 2.55 ** 2, c2 = 7.65 ** 2;
        similarity += ((2 * x * y + c1) * (2 * (xy / n - x * y) + c2)) /
          ((x * x + y * y + c1) * (xx / n - x * x + yy / n - y * y + c2));
        ++blocks;
      }
    }
    return {mse: squared / a.length, ssim: similarity / blocks};
  }

  // At ~2 samples/s each stage holds no more than 8 seconds of references.
  // Dropped encoder inputs and missing decoder outputs expire independently.
  function keep(map, key, value, cap = 16) {
    if (map.size >= cap) map.delete(map.keys().next().value);
    map.set(key, value);
  }
  const refs = new Map(), results = new Map(), publications = new Map();
  const encoders = new WeakMap();
  let next = 0, finished = false;
  channel.onmessage = ({data}) => {
    if (finished || data?.from !== remote || !Number.isSafeInteger(data.pts)) return;
    const {pts, pixels, at} = data;
    if (data.duplicate) {
      refs.delete(pts);
      results.delete(pts);
    } else if (pixels instanceof Uint8Array && pixels.length === width * height &&
               Number.isFinite(at)) {
      keep(refs, pts, pixels);
      keep(results, pts, {at}, 4096);
    }
  };
  // beginFrame is called just before encoding an admitted camera frame.
  // Encoder instances have their own timestamp space across size changes.
  const budget = CameraSendBudget.prototype;
  const begin = budget.beginFrame;
  budget.beginFrame = function (layer, now) {
    if (!finished && layer.frameEncryptor && !encoders.has(layer.enc)) {
      encoders.set(layer.enc, {layer, pending: new Map()});
    }
    return begin.apply(this, arguments);
  };
  const objectKey = (alias, group, object) => [alias, group, object].join("/");
  window.VideoEncoder = class extends VideoEncoder {
    constructor(init) {
      super({...init, output: (chunk, metadata) => {
        const ctx = encoders.get(this);
        const pixels = ctx?.pending.get(chunk.timestamp);
        ctx?.pending.delete(chunk.timestamp);
        const st = ctx?.layer.streamState;
        const group = st?.groupId, object = st?.objectId;
        // meeting.js synchronously assigns (group, object) in this callback,
        // then queues SFrame encryption and publication on the TX chain.
        init.output(chunk, metadata);
        if (!finished && pixels && (group !== st.groupId || object !== st.objectId)) {
          keep(publications, objectKey(ctx.layer.alias, st.groupId, st.objectId), pixels);
        }
      }});
    }
    encode(frame, options) {
      const ctx = encoders.get(this);
      if (!finished && ctx) {
        const at = performance.now();
        if (ctx.pending.has(frame.timestamp)) {
          ctx.pending.delete(frame.timestamp);
        } else if (at >= next && Number.isSafeInteger(frame.timestamp)) {
          keep(ctx.pending, frame.timestamp, luma(frame));
          next = at + 500;
        }
      }
      return super.encode(frame, options);
    }
  };
  const session = LunaCastSession.prototype;
  const publish = session.publishLocFrame;
  let previous = -1;
  session.publishLocFrame = function (frame) {
    if (!finished && !frame.isAudio) {
      const key = objectKey(frame.trackAlias, frame.groupId, frame.objectId);
      const pixels = publications.get(key);
      publications.delete(key);
      const pts = Number(frame.timestampUs);
      // Use the actual normalized LOC timestamp after SFrame encryption.
      // A clamped duplicate cannot be disambiguated at decoder output.
      if (Number.isSafeInteger(pts)) {
        if (pts === previous) channel.postMessage({from: local, pts, duplicate: true});
        else if (pixels) channel.postMessage({from: local, pts, at: clock(), pixels});
        previous = pts;
      }
    }
    return publish.apply(this, arguments);
  };
  window.VideoDecoder = class extends VideoDecoder {
    constructor(init) {
      super({...init, output: frame => {
        const pts = frame.timestamp;
        const reference = refs.get(pts);
        if (!reference) return init.output(frame);
        refs.delete(pts);
        const copy = frame.clone(), decoded = clock();
        try {
          init.output(frame);
          Object.assign(results.get(pts), compare(reference, luma(copy)), {decoded});
        } finally {
          copy.close();
        }
      }});
    }
  };
  window.netemQuality = {
    finish(start, end) {
      finished = true;
      channel.close();
      refs.clear();
      publications.clear();
      const all = [...results.values()].filter(r => r.at >= start && r.at <= end);
      const matched = all.filter(r => r.decoded <= end + 1000);
      const mean = field => matched.reduce((sum, r) => sum + r[field], 0) / matched.length;
      return {
        samples: matched.length, references: all.length, width, height,
        psnr_db: matched.length ? Math.min(100, 10 * Math.log10(255 ** 2 / mean("mse"))) : null,
        ssim: matched.length ? mean("ssim") : null,
      };
    },
  };
  return true;
})
