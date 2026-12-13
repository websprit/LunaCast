import { test } from "node:test";
import assert from "node:assert/strict";
import { CameraWrites, CameraKeyBudget } from "../web/camera_send.js";

function history(size = 1180, delay = i => i % 4 === 0 ? 200 : 68, key = false, success = true) {
  const writes = new CameraWrites();
  for (let i = 0; i < 16; i++) {
    const time = 500 + i * 40;
    const write = writes.begin(i % 3 === 0 ? size : 720, key, time - delay(i));
    writes.finish(write, success, time);
  }
  return writes;
}

const hint = (writes, target = 187500, now = 1200, adaptiveIdr = true) =>
  new CameraKeyBudget({adaptiveIdr}).bitrate(target, false, 7 / 32, writes, now);

test("reserve room for late wide references only under repeated variable FIN delays", () => {
  assert.equal(hint(history()), Math.round(187500 * 0.93));
  assert.equal(hint(history(850)), 187500);
  assert.equal(hint(history(1200, () => 180)), 187500);
  assert.equal(hint(history(1200, i => i ? 60 : 200)), 187500);
  assert.equal(hint(history(1500, undefined, true)), 187500);
  assert.equal(hint(history(1500, undefined, false, false)), 187500);
});

test("the rate hint expires, keeps the rate floor and leaves other profiles alone", () => {
  assert.equal(hint(history(), 187500, 1900), 187500);
  assert.equal(hint(history(), 64000), 64000);
  assert.equal(hint(history(), 500000), 500000);
  assert.equal(hint(history(), 187500, 1200, false), 187500);
  const writes = history();
  for (let now = 1200; now < 4100; now += 100) {
    const w = writes.begin(800, false, now - 60);
    writes.finish(w, true, now);
  }
  assert.equal(hint(writes, 187500, 4100), 187500);
});

test("a paused camera must measure a new window before reserving any rate", () => {
  const writes = history();
  const first = writes.begin(1160, false, 2100);
  writes.finish(first, true, 2180);
  assert.equal(hint(writes, 187500, 2190), 187500);
});

test("apply the low-rate boundary to IDRs and deltas before existing keyframe limits", () => {
  const writes = history(1080, i => i < 2 ? 160 : 99);
  const budget = new CameraKeyBudget({adaptiveIdr: true});
  assert.equal(hint(writes, 220801), 220801);
  assert.equal(hint(writes, 220800), Math.round(220800 * 0.93));
  assert.equal(budget.bitrate(220800, true, 7 / 32, writes, 1200), hint(writes, 220800));
  assert.equal(hint(history(1079)), 187500);
  assert.equal(hint(history(1080, i => i < 2 ? 160 : 100)), 187500);
});
