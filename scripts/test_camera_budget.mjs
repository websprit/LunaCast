import assert from "node:assert/strict";
import test from "node:test";
import {CameraKeyBudget, CameraWrites, keyShardLayout} from "../web/camera_send.js";

const target = 180_000;
const normal = 8 / 32;

test("key shards cover the entire ciphertext with only the last shard padded", () => {
  for (const bytes of [-1, 0, 1.5, NaN, Infinity, 16_385]) assert.equal(keyShardLayout(bytes), null);
  assert.deepEqual(keyShardLayout(720), {count: 1, size: 720});
  assert.deepEqual(keyShardLayout(3800), {count: 6, size: 634});
  for (let bytes = 1; bytes <= 16_384; bytes++) {
    const {count, size} = keyShardLayout(bytes);
    assert.ok(count <= 23 && size <= 720);
    assert.ok((count - 1) * size < bytes && bytes <= count * size);
  }
});

test("normal, busy and critical slots budget two, one and zero extra shards", () => {
  const budget = new CameraKeyBudget();
  const writes = new CameraWrites();
  assert.equal(budget.bitrate(target, true, normal, writes, 0), target);
  assert.equal(budget.parity(3800, normal, writes, 2), 2);
  assert.equal(budget.bitrate(target, true, 11 / 32, writes, 2000), 162_000);
  assert.equal(budget.parity(3800, 11 / 32, writes, 2002), 1);
  assert.equal(budget.bitrate(target, true, 17 / 32, writes, 4000), 126_000);
  assert.equal(budget.parity(3800, 17 / 32, writes, 4002), 0);
  assert.deepEqual(budget.stats, {
    keyTargets: 3, keyReduced: 2, keyCritical: 1, keyBytes: 11_400,
    keyParityZero: 1, keyParityOne: 1, keyParityTwo: 1,
  });
});

test("project the previous IDR onto pending camera bytes even with spare stream slots", () => {
  const budget = new CameraKeyBudget();
  const writes = new CameraWrites();
  budget.bitrate(target, true, normal, writes, 0);
  budget.parity(4200, normal, writes, 2);
  const work = writes.begin(4050, false, 1970); // 180 ms
  assert.equal(budget.bitrate(target, true, normal, writes, 2000), 135_000);
  assert.equal(budget.parity(4200, normal, writes, 2002), 1);
  assert.equal(budget.bitrate(target, false, normal, writes, 2124), 135_000);
  assert.equal(budget.bitrate(target, false, normal, writes, 2125), target);
  const more = writes.begin(1800, false, 2199); // 260 ms
  assert.equal(budget.bitrate(target, true, normal, writes, 2200), 90_000);
  assert.equal(budget.parity(3800, normal, writes, 2202), 0);
  writes.finish(work, true, 2210);
  writes.finish(more, true, 2220);
  assert.equal(budget.bitrate(target, false, normal, writes, 2449), 90_000);
  assert.equal(budget.bitrate(target, false, normal, writes, 2450), target);
});

test("a recent slow drain or a stalled write reduces protection, stale speed expires", () => {
  const writes = new CameraWrites();
  const completed = writes.begin(5400, false, 0);
  const pending = writes.begin(2500, false, 520);
  writes.finish(completed, true, 600); // 9 B/ms
  const budget = new CameraKeyBudget();
  assert.equal(budget.bitrate(target, true, normal, writes, 601), 126_000);
  assert.equal(budget.parity(3000, normal, writes, 602), 0);
  assert.equal(budget.parity(3000, normal, writes, 1101), 0);
  writes.finish(pending, false, 1200);
  budget.bitrate(target, false, normal, writes, 1201);
  budget.bitrate(target, false, normal, writes, 1401);
  budget.bitrate(target, false, normal, writes, 1410);
  assert.equal(budget.bitrate(target, true, normal, writes, 1610), target);
  assert.equal(budget.parity(3800, normal, writes, 1611), 2);
});

test("pressure observed after encode takes precedence and a pause cannot earn recovery", () => {
  const budget = new CameraKeyBudget();
  assert.equal(budget.bitrate(target, true, normal, null, 0), target);
  assert.equal(budget.parity(3800, 17 / 32, null, 4), 0);
  budget.bitrate(target, false, normal, null, 20);
  assert.equal(budget.parity(3800, normal, null, 800), 0);
  assert.equal(budget.parity(3800, 14 / 32, null, 1000), 0);
  assert.equal(budget.parity(3800, 13 / 32, null, 1010), 0);
  assert.equal(budget.parity(3800, 13 / 32, null, 1210), 1);
  assert.equal(budget.parity(3800, 9 / 32, null, 1220), 1);
  assert.equal(budget.parity(3800, 10 / 32, null, 1420), 1);
  assert.equal(budget.parity(3800, 9 / 32, null, 1430), 1);
  assert.equal(budget.parity(3800, 9 / 32, null, 1630), 2);
});

test("actual encoded bytes can reduce the parity count without raising the capture target", () => {
  const budget = new CameraKeyBudget();
  assert.equal(budget.parity(3800, normal, null, 1), 0);
  budget.bitrate(target, true, normal, null, 100);
  assert.equal(budget.parity(720, normal, null, 101), 0);
  assert.equal(budget.parity(721, normal, null, 102), 1);
  assert.equal(budget.parity(3800, normal, null, 103), 2);
  assert.equal(budget.parity(8000, normal, null, 104), 1);
  assert.equal(budget.parity(9000, normal, null, 105), 0);
  assert.equal(budget.parity(16_385, normal, null, 106), 0);
  assert.equal(budget.bitrate(target, true, normal, null, 2100), 153_000);
  assert.equal(budget.bitrate(1_500_000, true, normal, null, 4100), 1_500_000);
  assert.equal(budget.parity(16_384, normal, null, 4101), 2);
  assert.equal(budget.bitrate(64_000, true, 25 / 32, null, 4500), 64_000);
  assert.equal(budget.bitrate(60_000, false, normal, null, 4510), 60_000);
});

test("v2 chooses the longest recoverable tail within actual credit and queue limits", () => {
  for (const v of [4, -1, 1.5, null, "1"]) assert.equal(keyShardLayout(3800, v), null);
  assert.deepEqual(keyShardLayout(3800, 2), {count: 8, size: 475});
  assert.deepEqual(keyShardLayout(3800, 3), {count: 10, size: 380});
  const b = new CameraKeyBudget({adaptiveIdr: true});
  b.bitrate(target, true, normal, null, 0);
  // Credit here is the spendable number of serialized bytes including this IDR.
  function choose(bytes, occupancy = normal) {
    return [b.parity(3800, occupancy, null, 2, bytes), b.profile];
  }
  assert.deepEqual(choose(3500), [3, 1]);
  assert.deepEqual(choose(2300), [3, 2]);
  assert.deepEqual(choose(640), [1, 3]);
  assert.equal(choose(500)[0], 0);
  assert.equal(choose(3500, 12 / 32)[0], 2);
  assert.equal(choose(3500, 17 / 32)[0], 1);
  assert.equal(choose(3500, 20 / 32)[0], 0);
  assert.equal(b.parity(3800, normal, {pendingBytes: 6500, lastRelease: 0}, 3, 3500), 0);
  assert.equal(b.stats.keyParityThree, 2);
});

test("authenticated delay reduces the next IDR, expires and cannot raise a local cap", () => {
  const b = new CameraKeyBudget({adaptiveIdr: true});
  b.delivery(650, 3800, 5);
  const rate = b.bitrate(target, true, normal, null, 1000);
  assert.ok(rate < target && rate >= 0.75 * target);
  assert.equal(b.bitrate(target, false, normal, null, 1050), target);
  assert.equal(b.bitrate(target, true, normal, null, 3100), target);
  b.delivery(900, 4200, 3200);
  const busy = b.bitrate(target, true, 17 / 32, null, 3300);
  assert.ok(busy < target * 0.7 && busy >= target * 0.5);
  assert.equal(b.bitrate(64000, true, normal, null, 3350), 64000);
  assert.equal(b.stats.deliveryReduced, 2);
  const fresh = new CameraKeyBudget({adaptiveIdr: true});
  for (const bad of [NaN, -1, Infinity, 2100, 250]) fresh.delivery(bad, 3800, 100);
  assert.equal(fresh.bitrate(target, true, normal, null, 200), target);
});

test("a burst of refreshes preserves one slow delivery sample without extending its lifetime", () => {
  const b = new CameraKeyBudget({adaptiveIdr: true});
  b.delivery(800, 4000, 10);
  b.delivery(150, 4000, 100);
  assert.equal(b.bitrate(target, true, normal, null, 200), 153_000);
  assert.equal(b.bitrate(target, true, normal, null, 300), target);
  b.delivery(800, 4000, 400);
  b.delivery(170, 4000, 2800);
  assert.equal(b.bitrate(target, true, normal, null, 3000), target);
});

test("v2 records oversized IDRs separately and reserves parity for eligible camera keys", () => {
  const b = new CameraKeyBudget({adaptiveIdr: true});
  b.bitrate(1_500_000, true, normal, null, 0);
  for (const n of [720, 16385]) assert.equal(b.parity(n, normal, null, 1), 0);
  assert.equal(b.stats.keyOversized, 1);
  assert.equal(b.parity(16384, normal, null, 2), 3);
});
