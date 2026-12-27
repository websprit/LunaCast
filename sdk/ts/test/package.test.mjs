import test from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

test("a packed SDK works in an offline project outside the repository", async t => {
  const sdk = fileURLToPath(new URL("..", import.meta.url));
  const cwd = await mkdtemp(join(tmpdir(), "lunacast-sdk-"));
  t.after(() => rm(cwd, { recursive: true, force: true }));
  // CI builds the runtime before testing. No lifecycle script can repair
  // missing files or reach back into the repository at install time.
  const npmShell = process.platform === "win32";
  const file = execFileSync("npm", [
    "pack", "--offline", "--silent", "--ignore-scripts", "--pack-destination", cwd,
  ], { cwd: sdk, encoding: "utf8", shell: npmShell }).trim();
  assert.match(file, /^lunacast-client-.*\.tgz$/);
  execFileSync("npm", ["install", "--offline", "--ignore-scripts", "--no-audit",
    "--no-fund", "--no-save", join(cwd, file)], { cwd, shell: npmShell });
  const installed = join(cwd, "node_modules/@lunacast/client");
  const manifest = JSON.parse(await readFile(join(installed, "package.json"), "utf8"));
  assert.equal(manifest.license, "Apache-2.0");
  for (const name of ["LICENSE", "NOTICE"]) {
    assert.deepEqual(await readFile(join(installed, name)), await readFile(join(sdk, "../..", name)));
  }
  execFileSync(process.execPath, ["--input-type=module", "-e", `
    import assert from "node:assert/strict";
    import { readFile } from "node:fs/promises";
    import * as sdk from "@lunacast/client";
    import * as timeline from "@lunacast/client/timeline";
    import * as e2ee from "@lunacast/client/e2ee";
    assert.equal(typeof sdk.LunaCastSession, "function");
    assert.equal(typeof e2ee.createRoomE2eeContext, "function");
    assert.equal(sdk.SFrameContext, e2ee.SFrameContext);
    assert.equal(typeof timeline.EventTimelineClient, "function");
    assert.equal(timeline.EventTimelineClient, sdk.EventTimelineClient);
    const bytes = await readFile(new URL(import.meta.resolve("@lunacast/client/lunacast_wasm.wasm")));
    const module = await sdk.loadLunaCastWasm(bytes);
    const client = module.createClient();
    assert.ok(client.startHandshake().length > 0);
    client.close();
  `], { cwd });
});
