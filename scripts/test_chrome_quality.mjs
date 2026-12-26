import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
import test from "node:test";
import {runInNewContext} from "node:vm";

const probeScript = readFileSync(new URL("./chrome_simulcast.js", import.meta.url), "utf8")
  .replace('await import("./lunacast_client.js")', "modules");

test("camera inputs include unpainted IDRs and exclude a screen decoder with the same PTS", async () => {
  class Publisher {
    publishTrack() {}
    publishLocFrame() {}
  }
  const publisher = {};
  await runInNewContext(probeScript + "('publisher')", {
    modules: {LunaCastSession: Publisher}, window: publisher, crypto,
  });
  const source = new Publisher();
  source.publishTrack([], "video-1080p", 1n);
  source.publishLocFrame({trackAlias: 1n, payload: new Uint8Array([42]), timestampUs: 100n,
                          isKeyframe: true, objectId: 0n});
  class LunaCastSession {
    client = {scheduleLocMeta: value => value};
    async connect() {}
    onEvent() {}
  }
  class VideoFrame {}
  class VideoDecoder {
    constructor({output}) { this.output = output; }
    decode(chunk) {
      // Simulate a hardware decoder that never emits the first reference.
      if (chunk.timestamp !== 100) this.output(new VideoFrame());
    }
  }
  class Canvas {
    canvas = {closest: () => true};
    drawImage() {}
  }
  const window = {VideoDecoder};
  await runInNewContext(probeScript + "('subscriber')", {
    modules: {LunaCastSession}, window, VideoFrame, CanvasRenderingContext2D: Canvas, performance, crypto,
  });
  await new LunaCastSession().connect();
  const canvas = new Canvas();
  const chunk = (timestamp, type, byte) =>
    ({timestamp, type, byteLength: 1, copyTo: dest => dest.set([byte])});
  const decoder = new window.VideoDecoder({output: image => canvas.drawImage(image)});
  const screen = new window.VideoDecoder({output() {}});
  decoder.decode(chunk(100, "key", 42));
  screen.decode(chunk(100, "key", 11));
  screen.decode(chunk(101, "delta", 12));
  decoder.decode(chunk(101, "delta", 43));
  const frames = await window.simulcastProbe.frames();
  assert.equal(frames.length, 2);
  assert.equal(frames[0].id, (await publisher.simulcastProbe.frames())[0].id);
  assert.equal(frames[0].key, true);
  assert.equal(frames[1].key, false);
  assert.equal(window.simulcastProbe.stats.layers[0].draws, 1);
  publisher.simulcastProbe.restore();
  window.simulcastProbe.restore();
  assert.equal(window.VideoDecoder, VideoDecoder);
});

// Two isolated page globals and a synchronous, in-memory channel. Only
// replace the two page module imports, never the sampling or metrics code.
const install = readFileSync(new URL("./chrome_quality.js", import.meta.url), "utf8")
  .replace('await import("./camera_send.js")', "modules")
  .replace('await import("./lunacast_client.js")', "modules");
const nonce = "a".repeat(32);

async function pair() {
  const channels = new Set();
  class Channel {
    constructor(key) { this.key = key; channels.add(this); }
    postMessage(data) {
      for (const peer of channels) {
        if (peer !== this && peer.key === this.key) peer.onmessage({data});
      }
    }
    close() { channels.delete(this); }
  }
  class Canvas {
    getContext() {
      let level;
      return {
        drawImage(frame) { level = frame.level; },
        getImageData(x, y, w, h) { return {data: new Uint8Array(w * h * 4).fill(level)}; },
      };
    }
  }
  let now = 0, closed = 0;
  async function tab(uid) {
    class CameraSendBudget { beginFrame() { return false; } }
    class LunaCastSession { publishLocFrame() { return Promise.resolve({sent: true}); } }
    const page = {
      location: {hostname: "127.0.0.1"},
      performance: {now: () => now, timeOrigin: 0},
      modules: {CameraSendBudget, LunaCastSession}, Uint8Array,
      BroadcastChannel: Channel, OffscreenCanvas: Canvas,
      VideoEncoder: class {
        constructor(init) { this.emit = init.output; }
        encode() {}
      },
      VideoDecoder: class { constructor(init) { this.emit = init.output; } },
    };
    page.window = page;
    await runInNewContext(install, page)(uid, nonce);
    const session = new LunaCastSession(), budget = new CameraSendBudget();
    const layer = {
      streamState: {groupId: 1n, objectId: 0n}, alias: 0n, frameEncryptor: {},
    };
    const resize = () => {
      layer.enc = new page.VideoEncoder({
        output(chunk) {
          const st = layer.streamState;
          if (chunk.type === "key") {
            st.groupId += 1n;
            st.objectId = 0n;
          } else st.objectId += 1n;
        },
      });
    };
    resize();
    const decoder = new page.VideoDecoder({output() {}});
    return {
      resize,
      encode(raw, level) {
        layer.enc.encode({timestamp: raw, level}, {keyFrame: budget.beginFrame(layer)});
        const enc = layer.enc;
        return (pts, type = "delta") => {
          enc.emit({timestamp: raw, type});
          const frame = {
            ...layer.streamState, trackAlias: layer.alias, timestampUs: BigInt(pts),
          };
          // Encryption can finish well after encoding.
          return () => session.publishLocFrame(frame);
        };
      },
      audio: () => session.publishLocFrame({isAudio: true, timestampUs: 1n}),
      decode(pts, level) {
        decoder.emit({timestamp: pts, clone: () => ({level, close() { ++closed; }})});
      },
      finish: (lo = 0, hi = now) => page.netemQuality.finish(lo, hi),
    };
  }
  return {tx: await tab("sender1"), rx: await tab("sender2"),
    at: ms => { now = ms; }, closed: () => closed};
}

test("pair exact normalized camera timestamps across encoder replacements and delayed encryption", async () => {
  const {tx, rx, at, closed} = await pair();
  const old = tx.encode(50, 10);
  at(501);
  tx.resize();
  const fresh = tx.encode(50, 240); // same raw timestamp on another encoder
  const send1 = old(100, "key"), send2 = fresh(501000, "key");
  await tx.audio();
  await send1();
  await send2();
  rx.decode(50, 0);
  rx.decode(501000, 240);
  rx.decode(100, 10);
  rx.decode(100, 255);
  assert.equal(closed(), 2);
  assert.deepEqual({...rx.finish()}, {
    samples: 2, references: 2, psnr_db: 100, ssim: 1, width: 320, height: 180,
  });
  assert.equal(tx.finish().samples, 0);
});

test("pool MSE over matching decoded samples only and compare luminance", async () => {
  const {tx, rx, at} = await pair();
  await tx.encode(10, 0)(100)();
  rx.decode(100, 255);
  at(100); // ignored by the sampling interval
  await tx.encode(11, 0)(110)();
  rx.decode(110, 255);
  at(500);
  await tx.encode(12, 210)(120)();
  rx.decode(120, 210);
  at(1000);
  await tx.encode(13, 99)(130)(); // not received
  const score = rx.finish();
  assert.equal(score.samples, 2);
  assert.equal(score.references, 3);
  assert.ok(Math.abs(score.psnr_db - 10 * Math.log10(2)) < 1e-9);
  assert.ok(Math.abs(score.ssim - (1 + 1 / 10001) / 2) < 1e-9);
});

test("exclude duplicates and observations outside publication and decode windows", async () => {
  const {tx, rx, at} = await pair();
  await tx.encode(1, 10)(10)();
  rx.decode(10, 10);
  at(500);
  await tx.encode(2, 120)(20)();
  rx.decode(20, 120);
  await tx.encode(3, 123)(20)(); // clamped duplicate, even though not sampled
  at(1000);
  await tx.encode(4, 88)(30)();
  at(2001);
  rx.decode(30, 88);
  const score = rx.finish(100, 1000);
  assert.equal(score.references, 1);
  assert.equal(score.samples, 0);
  assert.equal(score.psnr_db, null);
  assert.equal(score.ssim, null);
});

test("bounded reference cache skips evicted timestamps instead of pairing by order", async () => {
  const {tx, rx, at} = await pair();
  for (let i = 0; i < 17; ++i) {
    at(i * 500);
    await tx.encode(i, i)(100 + i)();
  }
  rx.decode(100, 20);
  rx.decode(116, 16);
  const score = rx.finish();
  assert.equal(score.references, 17);
  assert.equal(score.samples, 1);
  assert.equal(score.ssim, 1);
});
