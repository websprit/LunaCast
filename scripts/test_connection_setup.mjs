// Build web/lunacast_wasm.wasm first. Use the actual MOQT codec and state
// machine, with only the network under test control.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { setImmediate as nextTurn } from "node:timers/promises";
import test from "node:test";
import { LunaCastSession, QMUX_STREAM_DATA } from "../web/lunacast_client.js";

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
      async createUnidirectionalStream() {
        return new WritableStream({write(data) {
          peer.setups++;
          written.resolve(data.slice());
          if (stallWrite) return startWrite.promise;
        }});
      }
      async createBidirectionalStream() {
        return {
          readable: new ReadableStream(),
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
