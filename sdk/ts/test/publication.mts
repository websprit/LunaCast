import { LunaCastSession } from "@lunacast/client";

const session = new LunaCastSession();
const ns = ["room", "example", "alice"];
const id: Promise<bigint> = session.publishTrack(ns, "video", 1n);
const confirmed: Promise<bigint> = session.publishConfirmedTrack(ns, "audio", 2n, {
  timeoutMs: 5000,
  delays: [250, 500] as const,
  onRetry: attempt => attempt.toFixed(),
});
session.publishTrack(ns, "screen", 3n, { onAllocated: sid => sid + 1n });
const closed: Promise<boolean> = session.unpublishTrack(await confirmed, { timeoutMs: 500 });
session.unpublishTrack(await id);
// @ts-expect-error a stream id must not be truncated to a JS number
session.publishTrack(ns, "bad", 4n, { onAllocated: (sid: number) => sid });
// @ts-expect-error delay units are milliseconds
session.publishConfirmedTrack(ns, "bad", 5n, { delays: ["1s"] });
void closed;
