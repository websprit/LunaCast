// Test-only injection by the headless meeting harness. Let the peer see
// the real PUBLISH, but hold local write completion past its deadline.
(async options => {
  const {LunaCastSession} = await import("./lunacast_client.js");
  const proto = LunaCastSession.prototype;
  const publish = proto.publishTrack;
  const confirm = proto.publishConfirmedTrack;
  const execute = proto._execAction;
  const release = Promise.withResolvers();
  let owner, audioId, held = false, videos = 0;
  proto.publishTrack = function(ns, name, alias, opts = {}) {
    if (!name.startsWith("audio")) return publish.call(this, ns, name, alias, opts);
    owner = this;
    return publish.call(this, ns, name, alias, {
      ...opts,
      onAllocated(id) {
        audioId = id;
        opts.onAllocated?.(id);
      },
    });
  };
  proto.publishConfirmedTrack = async function(...args) {
    const sid = await confirm.apply(this, args);
    if (args[1].startsWith("video")) videos++;
    return sid;
  };
  proto._execAction = async function(action) {
    const result = await execute.call(this, action);
    if (this === owner && !held && action.type === "WriteStream" &&
        action.streamId === audioId && result === true) {
      held = true;
      await release.promise;
    }
    return result;
  };
  let timer;
  try {
    const deadline = new Promise((_, reject) => {
      timer = setTimeout(() => reject(new Error("Meeting cleanup blocked on an expired publish")), 15000);
    });
    await Promise.race([window.__lunacastMeeting.join(options), deadline]);
    const state = {
      videos, held, closed: owner?.closed,
      lobby: !document.getElementById("lobbyPanel").hidden,
      enabled: !document.getElementById("btnJoin").disabled,
      timedOut: /publication timed out/i.test(document.getElementById("lobbyError").textContent),
      released: !document.getElementById("localVideo").srcObject && owner?.publicationAcks.size === 0,
    };
    if (videos < 1 || !held || !state.closed || !state.lobby || !state.enabled ||
        !state.timedOut || !state.released) {
      throw new Error("Bad meeting state before write release " + JSON.stringify(state));
    }
    return state;
  } finally {
    clearTimeout(timer);
    proto.publishTrack = publish;
    proto.publishConfirmedTrack = confirm;
    proto._execAction = execute;
    release.resolve();
  }
})
