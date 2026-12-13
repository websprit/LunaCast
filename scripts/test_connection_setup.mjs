// Build web/lunacast_wasm.wasm first. Use the actual MOQT codec and state
// machine, with only the network under test control.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { setImmediate as nextTurn } from "node:timers/promises";
import test from "node:test";
import { LunaCastSession, QMUX_RESET_STREAM, QMUX_STOP_SENDING, QMUX_STREAM_DATA } from "../web/lunacast_client.js";
import { WasmLunaClient } from "../web/lunacast_wasm.js";

const wasm = readFileSync(new URL("../web/lunacast_wasm.wasm", import.meta.url));

function fixture(t, mode, {
  stallWrite = false, openingFailures = 0, openingStalls = 0, pin, adminUrl = "", failure = "WebTransportError",
} = {}) {
  const written = Promise.withResolvers();
  const startWrite = Promise.withResolvers();
  const firstOpen = Promise.withResolvers();
  const peer = {subscriptions: 0, closed: false, attempts: [], setups: 0};
  const events = [];
  const session = new LunaCastSession({wasmUrl: wasm, onEvent: ev => events.push(ev.type)});
  const transport = mode === "wt" ? "WebTransport" : "WebSocket";
  const original = globalThis[transport];
  function stallOpening(wt, url, options) {
    const attempt = {url, options, closed: false};
    peer.attempts.push(attempt);
    wt.ready = new Promise(() => {});
    wt.close = () => { attempt.closed = true; };
    firstOpen.resolve();
  }
  if (mode === "auto") {
    const prev = globalThis.WebTransport;
    globalThis.WebTransport = class {
      constructor(url, options) {
        if (openingStalls) stallOpening(this, url, options);
        else this.ready = Promise.reject(new Error("WT unavailable"));
      }
      close() {}
    };
    t.after(() => {
      if (prev) globalThis.WebTransport = prev;
      else delete globalThis.WebTransport;
    });
  }
  t.after(() => {
    session.close();
    startWrite.resolve();
    if (original) globalThis[transport] = original;
    else delete globalThis[transport];
  });
  if (mode === "wt") {
    globalThis.WebTransport = class {
      constructor(url, options) {
        if (peer.attempts.length < openingStalls) {
          stallOpening(this, url, options);
          return;
        }
        peer.attempts.push({url, options});
        if (peer.attempts.length <= openingFailures) {
          const error = new DOMException("Opening handshake failed", failure);
          this.ready = Promise.reject(error);
          this.closed = Promise.reject(error);
          this.close = () => {};
          return;
        }
        this.ready = Promise.resolve();
        const done = Promise.withResolvers();
        this.closed = done.promise;
        this.incomingUnidirectionalStreams = new ReadableStream({start(out) {
          out.enqueue(new ReadableStream({start(input) {
            peer.send = data => input.enqueue(data);
            peer.close = () => {
              peer.closed = true;
              done.resolve();
            };
          }}));
        }});
      }
      async createUnidirectionalStream(options) {
        peer.setupOrder = options?.sendOrder;
        return new WritableStream({write(data) {
          peer.setups++;
          written.resolve(data.slice());
          if (stallWrite) return startWrite.promise;
        }});
      }
      async createBidirectionalStream(options) {
        peer.requestOrder = options?.sendOrder;
        return {
          readable: new ReadableStream({start(input) {
            peer.resetLastStream = () => input.error(new Error("stream reset"));
          }}),
          writable: new WritableStream({write() { peer.subscriptions++; }}),
        };
      }
      close() { peer.close(); }
    };
  } else {
    globalThis.WebSocket = class {
      static OPEN = 1;
      constructor() {
        this.readyState = 1;
        peer.close = () => this.close();
        peer.send = data => this.onmessage({
          data: Uint8Array.of(QMUX_STREAM_DATA, 3, 0, ...data).buffer,
        });
        queueMicrotask(() => this.onopen?.());
      }
      send(data) {
        assert.equal(data[0], QMUX_STREAM_DATA);
        if (data[1] === 2) written.resolve(data.slice(3));
        else peer.subscriptions++;
      }
      close() {
        if (peer.closed) return;
        peer.closed = true;
        this.readyState = 3;
        this.onclose?.();
      }
    };
  }
  const connect = session.connect({mode, adminUrl, serverCertHashBytes: pin, wtUrl: "https://local.test/moq", wsUrl: "wss://local.test/ws"});
  return {
    session, peer, events, connect, written: written.promise, firstOpen: firstOpen.promise,
    release: startWrite.resolve, failWrite: startWrite.reject,
  };
}

for (const mode of ["wt", "ws"]) {
  test(mode + " waits for all peer SETUP bytes before a single catalog subscribe", async t => {
    const {session, peer, events, connect, written} = fixture(t, mode);
    const subscribed = connect.then(() => session.subscribeRoomCatalog("demo"));
    // SETUP without tokens can be echoed back as a valid peer SETUP.
    const setup = await written;
    peer.send(setup.slice(0, 2));
    await nextTurn();
    assert.deepEqual(events, []);
    assert.equal(peer.subscriptions, 0);
    peer.send(setup.slice(2));
    await subscribed;
    assert.deepEqual(events, ["Connected"]);
    assert.equal(peer.subscriptions, 1);
  });

  test(mode + " rejects pending SETUP when peer closes", async t => {
    const {session, peer, connect, written} = fixture(t, mode);
    await written;
    await nextTurn();
    peer.close();
    await assert.rejects(connect, /closed/i);
    assert.equal(session.client, null);
  });

  test(mode + " times out peer SETUP and closes transport", async t => {
    t.mock.timers.enable({apis: ["setTimeout"]});
    const {peer, connect, written} = fixture(t, mode);
    await written;
    await nextTurn();
    t.mock.timers.tick(8000);
    await assert.rejects(connect, /SETUP timed out/);
    assert.equal(peer.closed, true);
  });
}

test("an early peer SETUP still waits for the local control write", async t => {
  const {peer, connect, written, events, release} = fixture(t, "wt", {stallWrite: true});
  const setup = await written;
  peer.send(setup);
  let connected = false;
  connect.then(() => connected = true);
  await nextTurn();
  assert.deepEqual(events, ["Connected"]);
  assert.equal(connected, false);
  release();
  await connect;
  assert.equal(connected, true);
});

test("explicit close releases connect even if the control writer stalls", async t => {
  const {session, peer, connect, written} = fixture(t, "wt", {stallWrite: true});
  const setup = await written;
  peer.send(setup);
  await nextTurn();
  session.close();
  await assert.rejects(connect, /closed/i);
  assert.equal(peer.closed, true);
});

async function subscriber(t, mode = "wt") {
  const {session, peer, connect, written} = fixture(t, mode);
  const setup = await written;
  peer.send(setup);
  await connect;
  const sid = await session.subscribeTrack(["room", "demo", "alice"], "video-720");
  assert.equal(peer.subscriptions, 1);
  return {session, peer, sid};
}

test("WebTransport control streams take priority over audio and video", async t => {
  const {peer} = await subscriber(t);
  assert.equal(peer.setupOrder, 200);
  assert.equal(peer.requestOrder, 200);
});

test("WT refresh reports a failed write without poisoning the next subscription", async t => {
  const {session, peer, sid} = await subscriber(t);
  const second = await session.subscribeTrack(["room", "demo", "bob"], "video-720");
  t.mock.method(session.wtBidiWriters.get(sid), "write", async () => { throw new Error("write failed"); });
  const failed = session.updatePause(sid, false, true);
  const sent = session.updatePause(Number(second), false, true);
  assert.deepEqual(await Promise.all([failed, sent]), [false, true]);
  assert.equal(peer.subscriptions, 3);
});

test("a WT refresh queued across a reset cannot open a replacement request stream", async t => {
  const {session, peer, sid} = await subscriber(t);
  const gate = Promise.withResolvers();
  session.actionChain = gate.promise;
  const pending = session.updatePause(sid, false, true);
  peer.resetLastStream();
  await nextTurn();
  assert.equal(session.wtBidiWriters.has(sid), false);
  gate.resolve();
  assert.equal(await pending, false);
  assert.equal(peer.subscriptions, 1);
  assert.equal(session.wtBidiWriters.size, 0);
});

test("a WT refresh cannot report success after a reset during its write", async t => {
  const {session, peer, sid} = await subscriber(t);
  const gate = Promise.withResolvers();
  const started = Promise.withResolvers();
  t.mock.method(session.wtBidiWriters.get(sid), "write", () => {
    started.resolve();
    return gate.promise;
  });
  const pending = session.updatePause(sid, false, true);
  await started.promise;
  peer.resetLastStream();
  await nextTurn();
  gate.resolve();
  assert.equal(await pending, false);
});

test("closing a session cancels queued WT feedback", async t => {
  const {session, peer, sid} = await subscriber(t);
  const pending = session.updatePause(sid, false, true);
  session.close();
  assert.equal(await pending, false);
  assert.equal(peer.subscriptions, 1);
});

test("QMUX refresh only succeeds on an open WebSocket", async t => {
  const {session, peer, sid} = await subscriber(t, "ws");
  assert.equal(await session.updatePause(sid, false, true), true);
  session.qmux.ws.readyState = 2;
  assert.equal(await session.updatePause(sid, false, true), false);
  assert.equal(peer.subscriptions, 2);
  assert.equal(session.qmux.pendingUpdates.size, 0);
});

test("a throwing QMUX send releases its pending update", async t => {
  const {session, peer, sid} = await subscriber(t, "ws");
  const send = t.mock.method(session.qmux.ws, "send", () => { throw new Error("send failed"); });
  assert.equal(await session.updatePause(sid, false, true), false);
  assert.equal(session.qmux.pendingUpdates.size, 0);
  send.mock.restore();
  assert.equal(await session.updatePause(sid, false, true), true);
  assert.equal(peer.subscriptions, 2);
});

for (const [kind, tag] of [["RESET_STREAM", QMUX_RESET_STREAM], ["STOP_SENDING", QMUX_STOP_SENDING]]) {
  test(`QMUX ${kind} cancels only the affected stream's queued updates`, async t => {
    const {session, peer, sid} = await subscriber(t, "ws");
    const second = await session.subscribeTrack(["room", "demo", "bob"], "video-720");
    const reset = t.mock.method(session.qmux, "sendReset", () => {});
    const gate = Promise.withResolvers();
    session.actionChain = gate.promise;
    const first = session.updatePause(sid, false, true);
    const other = session.updatePause(second, false, true);
    const last = session.updatePause(Number(sid), true);
    session.qmux.ws.onmessage({data: Uint8Array.of(tag, Number(sid), 0).buffer});
    gate.resolve();
    const results = await Promise.all([first, other, last]);
    await session.actionChain;
    assert.deepEqual(results, [false, true, false]);
    assert.equal(peer.subscriptions, 3);
    assert.equal(reset.mock.callCount(), 1);
    assert.equal(reset.mock.calls[0].arguments[0], sid);
    assert.equal(await session.updatePause(sid, false, true), false);
    assert.equal(session.qmux.pendingUpdates.size, 0);
  });
}

async function publisher(t) {
  const {session, peer, connect, written} = fixture(t, "wt");
  const setup = await written;
  peer.send(setup);
  await connect;
  const orders = [];
  const fin = Promise.withResolvers();
  t.after(() => fin.resolve());
  session.wt.createUnidirectionalStream = async ({sendOrder} = {}) => {
    orders.push(sendOrder);
    return new WritableStream({close: () => fin.promise});
  };
  let id = 0n;
  const send = (kind = "delta") => session.publishLocFrame({
    trackAlias: kind === "audio" ? 1n : 0n, groupId: 1n, objectId: id++,
    timestampUs: id * 1000n, isAudio: kind === "audio", isKeyframe: kind === "key",
    payload: Uint8Array.of(1),
  });
  return {session, peer, send, orders, fin};
}

test("selective FETCH yields to keyframes and their parity on the WT uplink", async t => {
  const {session, send, orders, fin} = await publisher(t);
  // Feed a single uni action with the canonical FETCH_HEADER to the real TLV reader.
  const response = new WasmLunaClient({
    e: {lunacast_client_poll_actions: () => 1},
    readOut: () => Uint8Array.of(1, 0, 0, 0, 3, 1, 1, 0, 0, 0, 0x05),
  }, 1);
  const fetch = () => {
    t.mock.method(session.client, "pollActions", () => response.pollActions(), {times: 1});
    return session.flushActions();
  };
  await fetch();
  session.cameraRepair = {selective: true, close() {}};
  await send("audio");
  await send("key");
  await session.publishEventTimeline({groupId: 1n, records: [{T: 0, data: "test"}]},
    {sendOrder: 40, isVital: false});
  await fetch();
  await send();
  fin.resolve();
  await session._waitForUniDrain(1000);
  assert.deepEqual(orders, [75, 100, 50, 40, 30, 10]);
});

test("WT event timelines share the soft limit and leave room for live audio", async t => {
  const {session, send, orders, fin} = await publisher(t);
  const gate = Promise.withResolvers();
  session.actionChain = gate.promise;
  const calls = Array.from({length: 65}, (_, i) => session.publishEventTimeline({
    groupId: BigInt(i), records: [{T: i, data: "test"}],
  }));
  assert.equal(session.uniQueue.length, 64);
  assert.equal((await send("audio")).sent, true);
  gate.resolve();
  fin.resolve();
  assert.deepEqual(await Promise.all(calls), [...Array(64).fill(true), false]);
  await session._waitForUniDrain(1000);
  assert.deepEqual(orders, [...Array(64).fill(undefined), 100]);
});

test("WT counts media blocked on control toward both queue limits and drain", async t => {
  const {session, peer, send, orders, fin} = await publisher(t);
  const gate = Promise.withResolvers();
  session.actionChain = gate.promise;
  for (let i = 0; i < 64; i++) assert.equal((await send()).sent, true);
  assert.deepEqual(await send(), {sent: false, backpressure: "soft"});
  assert.equal(session.mediaSendOccupancy, 1);
  assert.equal((await send("key")).sent, true);
  // Fill remaining slots, then replace every queued delta with audio.
  for (let i = 0; i < 191; i++) assert.equal((await send("audio")).sent, true);
  assert.deepEqual(await send("audio"), {sent: false, backpressure: "hard"});
  assert.deepEqual(await send("key"), {sent: false, backpressure: "hard"});
  let idle = false;
  const drained = session._waitForUniDrain().then(() => { idle = true; });
  const subscribed = session.subscribeRoomCatalog("demo");
  await nextTurn();
  assert.equal(idle, false);
  assert.equal(orders.length, 0);
  gate.resolve();
  await subscribed;
  await nextTurn();
  assert.equal(peer.subscriptions, 1);
  assert.equal(orders.length, 32);
  assert.equal(idle, false);
  fin.resolve();
  await drained;
  assert.deepEqual(orders, [50, ...Array(191).fill(100)]);
  assert.equal(session.mediaSendOccupancy, 0);
});

test("WT stream completion cannot bypass pending control and rejection frees only its group", async t => {
  const {session, send, orders, fin} = await publisher(t);
  await send();
  await nextTurn();
  const gate = Promise.withResolvers();
  session.actionChain = gate.promise;
  await send("key");
  session.actionChain = gate.promise.catch(() => {});
  await send("audio");
  fin.resolve();
  await nextTurn();
  assert.deepEqual(orders, [10]);
  assert.equal(session.mediaSendOccupancy, 1);
  gate.reject(new Error("failed control write"));
  await session._waitForUniDrain();
  assert.deepEqual(orders, [10, 100]);
  assert.equal(session.mediaSendOccupancy, 0);
});

test("WT capacity checks and failed encodes do not evict pending frames", async t => {
  const {session, send, orders, fin} = await publisher(t);
  const gate = Promise.withResolvers();
  session.actionChain = gate.promise;
  await send();
  await send();
  for (let i = 0; i < 190; i++) await send("audio");
  assert.equal(session.canSendMedia(true, false), true);
  t.mock.method(session.client, "encodeLocFrameHeader", () => { throw new Error("bad header"); });
  await assert.rejects(send("key"), /bad header/);
  gate.resolve();
  fin.resolve();
  await session._waitForUniDrain();
  assert.deepEqual(orders, [10, 10, ...Array(190).fill(100)]);
});

test("WT close releases drain and discards media still waiting on control", async t => {
  const {session, send, orders} = await publisher(t);
  const gate = Promise.withResolvers();
  session.actionChain = gate.promise;
  await send("key");
  let idle = false;
  const drained = session._waitForUniDrain().then(() => { idle = true; });
  await nextTurn();
  assert.equal(idle, false);
  session.close();
  await drained;
  gate.resolve();
  await nextTurn();
  assert.deepEqual(orders, []);
  assert.equal(session.mediaSendOccupancy, 0);
});

test("WT counts polled Wasm media and releases a timed-out drain without sending early", async t => {
  const {session, send, orders, fin} = await publisher(t);
  t.mock.timers.enable({apis: ["setTimeout"]});
  session.client.encodeLocFrameHeader = undefined;
  const gate = Promise.withResolvers();
  session.actionChain = gate.promise;
  const pending = [...Array.from({length: 64}, () => send()), send("audio")];
  assert.equal(session.canSendMedia(false, false), false);
  const timed = session._waitForUniDrain(10);
  const drained = session._waitForUniDrain();
  t.mock.timers.tick(10);
  await timed;
  assert.equal(session.uniIdleResolvers.length, 1);
  assert.equal(orders.length, 0);
  gate.resolve();
  fin.resolve();
  await Promise.all(pending);
  await drained;
  assert.deepEqual(orders, [...Array(64).fill(10), 100]);
  assert.equal(session.mediaSendOccupancy, 0);
});

test("failed WT falls back to WSS and still requires MOQT SETUP", async t => {
  const {peer, events, connect, written} = fixture(t, "auto");
  const setup = await written;
  await nextTurn();
  assert.deepEqual(events, []);
  peer.send(setup);
  assert.equal((await connect).transport, "ws");
  assert.deepEqual(events, ["Connected"]);
});

test("local SETUP failure promptly aborts the transport without a catalog request", async t => {
  const {session, peer, connect, written, failWrite} = fixture(t, "wt", {stallWrite: true});
  await written;
  failWrite(new Error("control write failed"));
  await assert.rejects(connect, /control write failed/);
  assert.equal(peer.closed, true);
  assert.equal(peer.subscriptions, 0);
  assert.equal(session.client, null);
});

test("close during module load cannot resurrect a session", async t => {
  const {session, connect} = fixture(t, "wt");
  session.close();
  await assert.rejects(connect, /closed/i);
  await nextTurn();
  assert.equal(session.client, null);
  assert.equal(session.wt, null);
});

test("a failed pinned opening gets one fresh WT session before any MOQT write", async t => {
  const pin = new Uint8Array(32).fill(42);
  const {peer, connect, written} = fixture(t, "wt", {openingFailures: 1, pin});
  const setup = await Promise.race([written, connect]);
  peer.send(setup);
  assert.equal((await connect).transport, "webtransport");
  assert.equal(peer.attempts.length, 2);
  for (const {url, options} of peer.attempts) {
    assert.equal(url, "https://local.test/moq");
    assert.deepEqual(options.serverCertificateHashes, [{algorithm: "sha-256", value: pin}]);
  }
  assert.equal(peer.setups, 1);
});

test("WT opening recovery stops after the second attempt", async t => {
  const {peer, connect} = fixture(t, "wt", {openingFailures: 3, pin: new Uint8Array(32)});
  await assert.rejects(connect, /Opening handshake failed/);
  assert.equal(peer.attempts.length, 2);
  assert.equal(peer.setups, 0);
});

test("a security error is terminal without a certificate rotation", async t => {
  const {peer, connect} = fixture(t, "wt", {openingFailures: 1, pin: new Uint8Array(32), failure: "SecurityError"});
  await assert.rejects(connect, /Opening handshake failed/);
  assert.equal(peer.attempts.length, 1);
  assert.equal(peer.setups, 0);
});

test("a late WT failure cannot renew the original opening deadline", async t => {
  let now = 0;
  t.mock.method(performance, "now", () => now);
  t.mock.timers.enable({apis: ["setTimeout"]});
  const first = Promise.withResolvers();
  const transports = [];
  const original = globalThis.WebTransport;
  globalThis.WebTransport = class {
    constructor() {
      this.ready = transports.length === 0 ? first.promise : new Promise(() => {});
      transports.push(this);
    }
    close() { this.wasClosed = true; }
  };
  t.after(() => {
    if (original) globalThis.WebTransport = original;
    else delete globalThis.WebTransport;
  });
  const session = new LunaCastSession({wasmUrl: wasm});
  const opening = session._connectWt("https://local.test/moq", "", new Uint8Array(32), 8000, true);
  now = 7800;
  t.mock.timers.tick(now);
  first.reject(new DOMException("Opening handshake failed", "NetworkError"));
  await nextTurn();
  assert.equal(transports.length, 2);
  assert.ok(transports[0].wasClosed);
  t.mock.timers.tick(200);
  await assert.rejects(opening, /timed out/);
  assert.ok(transports[1].wasClosed);
  assert.equal(session.pendingTransport, null);
  session.close();
});

function openingClock(t) {
  let now = 0;
  t.mock.method(performance, "now", () => now);
  t.mock.timers.enable({apis: ["setTimeout"]});
  return ms => {
    now += ms;
    t.mock.timers.tick(ms);
  };
}

test("a stalled pinned handshake retries at 4800 ms with the same pin and no certificate lookup", async t => {
  const tick = openingClock(t);
  const fetch = t.mock.method(globalThis, "fetch", async () => ({ok: true, text: async () => "00".repeat(32)}));
  const pin = new Uint8Array(32).fill(42);
  const {peer, connect, written, firstOpen} = fixture(t, "wt", {
    openingStalls: 1, pin, adminUrl: "https://local.test",
  });
  await firstOpen;
  tick(4799);
  await nextTurn();
  assert.equal(peer.attempts.length, 1);
  assert.equal(peer.attempts[0].closed, false);
  assert.equal(peer.setups, 0);
  tick(1);
  const setup = await Promise.race([written, connect]);
  assert.equal(peer.attempts[0].closed, true);
  assert.equal(peer.attempts.length, 2);
  assert.equal(fetch.mock.callCount(), 0);
  assert.deepEqual(peer.attempts[1].options.serverCertificateHashes, [{algorithm: "sha-256", value: pin}]);
  assert.equal(peer.setups, 1);
  peer.send(setup);
  assert.equal((await connect).transport, "webtransport");
});

test("two stalled pinned openings exhaust the original 8000 ms deadline", async t => {
  const tick = openingClock(t);
  const {peer, firstOpen, connect, session} = fixture(t, "wt", {openingStalls: 3, pin: new Uint8Array(32)});
  await firstOpen;
  tick(4800);
  await nextTurn();
  assert.equal(peer.attempts.length, 2);
  tick(3199);
  await nextTurn();
  assert.equal(peer.attempts[1].closed, false);
  tick(1);
  await assert.rejects(connect, /handshake timed out/);
  assert.deepEqual(peer.attempts.map(a => a.closed), [true, true]);
  assert.equal(peer.setups, 0);
  assert.equal(session.pendingTransport, null);
});

test("explicit close during a stalled pinned opening prevents a retry", async t => {
  const tick = openingClock(t);
  const {peer, firstOpen, connect, session} = fixture(t, "wt", {openingStalls: 2, pin: new Uint8Array(32)});
  await firstOpen;
  session.close();
  await assert.rejects(connect, /closed/i);
  tick(4800);
  await nextTurn();
  assert.equal(peer.attempts.length, 1);
  assert.equal(peer.attempts[0].closed, true);
  assert.equal(peer.setups, 0);
});

for (const [mode, timeout] of [["wt", 8000], ["auto", 3500]]) {
  test(mode + " keeps the full opening budget without a forced pin", async t => {
    const tick = openingClock(t);
    const {peer, firstOpen, connect, written} = fixture(t, mode, {
      openingStalls: 2, pin: mode === "auto" ? new Uint8Array(32) : undefined,
    });
    await firstOpen;
    tick(timeout - 1);
    await nextTurn();
    assert.equal(peer.attempts[0].closed, false);
    tick(1);
    if (mode === "auto") {
      const setup = await Promise.race([written, connect]);
      peer.send(setup);
      assert.equal((await connect).transport, "ws");
    } else {
      await assert.rejects(connect, /handshake timed out/);
    }
    assert.equal(peer.attempts.length, 1);
    assert.equal(peer.attempts[0].closed, true);
  });
}

test("a real opening error still checks for certificate rotation", async t => {
  const fetch = t.mock.method(globalThis, "fetch", async () => ({ok: true, text: async () => "ab".repeat(32)}));
  const {peer, connect, written} = fixture(t, "wt", {
    openingFailures: 1, failure: "SecurityError", pin: new Uint8Array(32), adminUrl: "https://local.test",
  });
  const setup = await Promise.race([written, connect]);
  assert.equal(fetch.mock.callCount(), 1);
  assert.equal(peer.attempts.length, 2);
  assert.deepEqual(peer.attempts[1].options.serverCertificateHashes, [{
    algorithm: "sha-256", value: new Uint8Array(32).fill(0xab),
  }]);
  peer.send(setup);
  assert.equal((await connect).transport, "webtransport");
});
