// Build web/lunacast_wasm.wasm first. Use the actual MOQT codec and state
// machine, with only the network under test control.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { setImmediate as nextTurn } from "node:timers/promises";
import test from "node:test";
import { LunaCastSession, QMUX_STREAM_DATA } from "../web/lunacast_client.js";

const wasm = readFileSync(new URL("../web/lunacast_wasm.wasm", import.meta.url));

function fixture(t, mode, {stallWrite = false} = {}) {
  const written = Promise.withResolvers();
  const startWrite = Promise.withResolvers();
  const peer = {subscriptions: 0, closed: false};
  const events = [];
  const session = new LunaCastSession({wasmUrl: wasm, onEvent: ev => events.push(ev.type)});
  const transport = mode === "wt" ? "WebTransport" : "WebSocket";
  const original = globalThis[transport];
  if (mode === "auto") {
    const prev = globalThis.WebTransport;
    globalThis.WebTransport = class {
      ready = Promise.reject(new Error("WT unavailable"));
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
      constructor() {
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
  const connect = session.connect({mode, wtUrl: "https://local.test/moq", wsUrl: "wss://local.test/ws"});
  return {
    session, peer, events, connect, written: written.promise,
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
