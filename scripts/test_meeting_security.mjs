import {test} from "node:test";
import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import {cleanMeetingUrl, meetingConfig, meetingRequest, checkTicket,
  renewalDelay, validateTicketTargets} from "../web/meeting_security.js";

const origin = "https://meet.example.com";
const cfg = {
  development: false, requiresAccessCode: true, adminUrl: origin,
  wtUrl: origin + ":4433/moq", wsUrl: "wss://meet.example.com/ws",
};
const member = {room: "team", uid: "alice", accessCode: "A".repeat(43)};
const key = "af".repeat(32);
const ticket = {
  token: "a.b.c", room: "team", uid: "alice", canPublish: true, expiresIn: 600,
  requireE2ee: true, keySha256: createHash("sha256").update(key).digest("hex"),
};

test("lobby discards endpoint overrides, access codes and key material before any fetch", () => {
  const url = cleanMeetingUrl(origin + "/meeting.html?room=team&uid=alice&wt=x&admin=x&code=secret&e2ee=secret&rate=0#code=secret&e2ee=secret");
  assert.equal(url.href, origin + "/meeting.html?room=team&uid=alice");
});

test("production destinations match exact scheme, host, port and path, including fallback", () => {
  const trusted = meetingConfig(cfg, origin);
  assert.ok(Object.isFrozen(trusted));
  for (const bad of [
    {adminUrl: origin + ":8080"}, {wtUrl: origin + ":4434/moq"}, {wtUrl: cfg.wtUrl + "/extra"},
    {wtUrl: cfg.wtUrl + "?login"}, {wtUrl: "https://alice@meet.example.com:4433/moq"},
    {wsUrl: "ws://meet.example.com/ws"}, {wsUrl: "wss://meet.example.com:8443/ws"},
    {wsUrl: cfg.wsUrl + "/../ws"}, {wsUrl: cfg.wsUrl + "#x"}, {adminUrl: "https://other.example.com"},
  ]) {
    assert.throws(() => meetingConfig({...cfg, ...bad}, origin));
    assert.throws(() => validateTicketTargets(trusted, bad));
  }
  assert.throws(() => meetingConfig({...cfg, development: undefined}, origin));
  assert.throws(() => meetingConfig({...cfg, development: true}, "http://meet.example.com"));
  assert.throws(() => validateTicketTargets(trusted, {certSha256: "f".repeat(64)}));
});

test("a shared HTTPS site pins the digest and WS to the meeting directory", () => {
  const scoped = {...cfg, adminUrl: origin + "/meeting", wsUrl: "wss://meet.example.com/meeting/ws"};
  for (const href of [origin + "/meeting/", origin + "/meeting/meeting.html?room=team"]) {
    const trusted = meetingConfig(scoped, href);
    assert.equal(trusted.adminUrl, origin + "/meeting");
    assert.equal(trusted.wsUrl, scoped.wsUrl);
    assert.equal(trusted.wtUrl, cfg.wtUrl);
    for (const bad of [
      {adminUrl: origin}, {adminUrl: origin + "/another"}, {wsUrl: cfg.wsUrl},
      {wsUrl: "wss://meet.example.com/meeting/../ws"}, {wtUrl: cfg.wtUrl + "/meeting"},
    ]) {
      assert.throws(() => meetingConfig({...scoped, ...bad}, href));
      assert.throws(() => validateTicketTargets(trusted, bad));
    }
  }
  assert.throws(() => meetingConfig(scoped, origin + "/meeting.html"));
});

test("only explicit local development may use HTTP, and that config still pins WS and WT", () => {
  const url = "http://127.0.0.1:8090";
  const dev = meetingConfig({...cfg, development: true, adminUrl: url,
    wtUrl: "https://127.0.0.1:4567/moq", wsUrl: "ws://127.0.0.1:8090/ws"}, url);
  assert.throws(() => validateTicketTargets(dev, {wsUrl: "ws://127.0.0.1:8888/ws"}));
  assert.throws(() => meetingConfig({...dev, wsUrl: "ws://remote.test/ws"}, url));
  assert.equal(meetingRequest(dev, member, 1234, "dev-bind").identityToken, "dev-bind");
  assert.deepEqual(meetingRequest(cfg, {...member, e2eeKey: key}, 0, "dev-bind"), member);
});

test("a protected room checks a full key commitment and audience before media acquisition", async () => {
  const policy = await checkTicket(cfg, ticket, member, key);
  assert.equal(policy.canPublish, true);
  for (const value of ["", "bad-key", "ab".repeat(32)]) {
    await assert.rejects(checkTicket(cfg, ticket, member, value));
  }
  for (const bad of [{room: "other"}, {uid: "bob"}, {canPublish: 1}, {requireE2ee: null},
    {keySha256: ""}, {keySha256: ticket.keySha256.slice(0, 8)}, {expiresIn: 7200},
    {expiresIn: undefined}, {token: ""}, {wtUrl: "https://other:4433/moq"}]) {
    await assert.rejects(checkTicket(cfg, {...ticket, ...bad}, member, key));
  }
  const viewer = await checkTicket(cfg, {...ticket, canPublish: false}, member, key);
  assert.equal(viewer.canPublish, false);
  await assert.rejects(checkTicket(cfg, ticket, member, key, viewer));
  await assert.rejects(checkTicket(cfg, {...ticket, requireE2ee: false, keySha256: null}, member, "", policy));
  assert.equal(renewalDelay(600, 2000), 538000);
  assert.equal(renewalDelay(60, 2000), 38000);
});
