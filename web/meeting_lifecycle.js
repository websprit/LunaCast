// Replacing an old session releases the same resources as leaving, but the
// new session still needs the AudioContext unlocked by the Join gesture.
export function createMeetingCleanup({release, activateAudio, audioContext}) {
  let chain = Promise.resolve();
  let revision = 0;
  return function cleanup({joining = false, handoffFrom = null} = {}) {
    const mine = ++revision;
    // The browser may require user activation before the first await.
    // A blocked resume must not stall a meeting without audio permission.
    if (joining) activateAudio();
    chain = chain.then(async () => {
      try {
        await release(handoffFrom);
      } finally {
        const ctx = audioContext();
        if (mine === revision && ctx && ctx.state !== "closed") {
          if (joining) {
            // A previous leave can finish suspending after the Join gesture.
            if (ctx.state === "suspended") activateAudio();
          } else {
            // Serialize suspension so the next join observes its final state.
            await ctx.suspend();
          }
        }
      }
    }).catch(() => {});
    return chain;
  };
}
