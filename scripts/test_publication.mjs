// Exercise the release Wasm state machine with controlled WebTransport byte streams.
import {test} from "node:test";
import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
import {setImmediate as turn} from "node:timers/promises";
import {LunaCastSession, loadLunaCastWasm} from "../web/lunacast_client.js";

const wasm = readFileSync(new URL("../web/lunacast_wasm.wasm", import.meta.url));
const ns = ["room", "test", "alice"];
const ok = () => Uint8Array.of(7, 1, 0);

async function fixture(t, plan) {
  const events = [], streams = [];
  const session = new LunaCastSession({wasmUrl: wasm, onEvent: ev => events.push(ev)});
  const mod = await loadLunaCastWasm(wasm);
  session.client = mod.createClient({transport: "webtransport", authJwt: "", targetBufferMs: 60});
  session.client.startHandshake();
  const setup = session.client.pollActions().find(a => a.type === "OpenControlStream");
  session.client.onUniData(3n, setup.data, false);
  session.drainEvents();
  assert.equal(events.at(-1).type, "Connected");
  const release = Promise.withResolvers();
  session.transportKind = "webtransport";
  session.wt = {
    async createBidirectionalStream() {
      const behavior = plan[streams.length];
      const channel = {writes: 0};
      streams.push(channel);
      return {
        readable: new ReadableStream({start(c) { channel.feed = bytes => c.enqueue(bytes); }}),
        writable: new WritableStream({
          write() {
            if (channel.writes++ !== 0) return;
            if (behavior === "stall") return release.promise;
            if (behavior !== "delayed") channel.feed(ok());
          },
          close() {
            if (behavior === "blocked-fin") return release.promise;
          },
        }),
      };
    },
    // A platform write may not settle synchronously on close.
    close() {},
  };
  t.after(() => { session.close(); release.resolve(); });
  return {session, events, streams, release};
}

test("normal two-track confirmation and teardown", async t => {
  const {session} = await fixture(t, ["ok", "ok"]);
  const camera = await session.publishConfirmedTrack(ns, "video", 1n);
  const mic = await session.publishConfirmedTrack(ns, "audio", 2n);
  assert.equal(await session.unpublishTrack(mic), true);
  assert.equal(await session.unpublishTrack(camera), true);
  assert.equal(session.closed, false);
});

test("camera and microphone confirmations remain independent during handoff", async t => {
  const {session, streams} = await fixture(t, ["delayed", "delayed", "delayed"]);
  const accepted = [];
  const requests = [["video-720p", 1n], ["video-360p", 0n], ["audio", 2n]].map(
    async ([name, alias]) => {
      const id = await session.publishConfirmedTrack(ns, name, alias);
      accepted.push(name);
      return id;
    });
  await turn();
  assert.equal(streams.length, 3);
  for (const i of [2, 0, 1]) {
    streams[i].feed(ok());
    await turn();
  }
  const ids = await Promise.all(requests);
  assert.equal(new Set(ids).size, 3);
  assert.deepEqual(accepted, ["audio", "video-720p", "video-360p"]);
  assert.equal(session.publicationAcks.size, 0);
});

test("a prepared handoff can retire a live track while old media FINs are outstanding", async t => {
  const {session, streams} = await fixture(t, ["ok", "ok"]);
  const first = await session.publishConfirmedTrack(ns, "video", 1n);
  const second = await session.publishConfirmedTrack(ns, "audio", 2n);
  session.uniInFlight = session.uniClosing = 30;
  const leaving = session.unpublishTrack(first);
  await turn();
  assert.equal(session.uniIdleResolvers.length, 1, "ordinary teardown drains media");
  const handoff = session.unpublishTrack(second, {drainMedia: false});
  await turn();
  assert.equal(session.uniIdleResolvers.length, 1, "handoff does not wait for old pictures");
  assert.equal(await handoff, true);
  assert.equal(streams[1].writes, 2, "still send PUBLISH_DONE");
  session.uniInFlight = session.uniClosing = 0;
  session._notifyUniIdleIfDrained();
  assert.equal(await leaving, true);
});

test("an expired publication releases an earlier track without waiting for the write", {timeout: 2000}, async t => {
  const {session} = await fixture(t, ["ok", "stall"]);
  const video = await session.publishConfirmedTrack(ns, "video", 1n);
  await assert.rejects(session.publishConfirmedTrack(ns, "audio", 2n, {timeoutMs: 50}), /timed out/);
  assert.equal(session.closed, true);
  assert.equal(await session.unpublishTrack(video), false);
  assert.equal(session.publicationAcks.size, 0);
  assert.equal(session.wtBidiWriters.size, 0);
});

test("late REQUEST_OK cannot create a publication or affect a new join", async t => {
  const old = await fixture(t, ["delayed"]);
  await assert.rejects(old.session.publishConfirmedTrack(ns, "audio", 1n, {timeoutMs: 50}), /timed out/);
  const fresh = await fixture(t, ["ok"]);
  const audio = await fresh.session.publishConfirmedTrack(ns, "audio", 1n);
  assert.throws(() => old.streams[0].feed(ok()), TypeError);
  await turn();
  assert.equal(old.events.some(ev => ev.type === "PublishAccepted"), false);
  assert.equal(fresh.events.filter(ev => ev.type === "PublishAccepted").length, 1);
  assert.equal(await fresh.session.unpublishTrack(audio), true);
});

test("leaving bounds both a stalled FIN and a control queue blocked by an earlier write", {timeout: 2000}, async t => {
  for (const stalled of ["blocked-fin", "stall"]) {
    const {session} = await fixture(t, [stalled === "stall" ? "ok" : stalled, "stall"]);
    const camera = await session.publishConfirmedTrack(ns, "video", 1n);
    let audio;
    if (stalled === "stall") {
      audio = assert.rejects(session.publishConfirmedTrack(ns, "audio", 2n), /closed/);
    }
    assert.equal(await session.unpublishTrack(camera, {timeoutMs: 50}), false);
    assert.equal(session.closed, true);
    await audio;
  }
});

test("explicit close releases a pending unpublish and never sends a second request", {timeout: 2000}, async t => {
  const {session, streams, release} = await fixture(t, ["blocked-fin"]);
  const camera = await session.publishConfirmedTrack(ns, "video", 1n);
  const done = session.unpublishTrack(camera, {timeoutMs: 5000});
  await turn();
  session.close();
  assert.equal(await done, false);
  release.resolve();
  await turn();
  assert.equal(streams.length, 1);
  assert.equal(session.wtBidiReaders.size, 0);
});
