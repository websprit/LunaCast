#!/usr/bin/env python3
"""Exercise L3 discovery on real Pods in an existing, isolated local namespace.

Requires kubectl and preloaded images. The validation image contains lunacast,
lunacast-cli and python3. No host ports, image pulls or persistent volumes.
"""
import argparse
import concurrent.futures
import json
import re
import secrets
import signal
import subprocess
import time


def check(ok, message):
    if not ok:
        raise RuntimeError(message)


def wait_for(message, probe, timeout=35):
    end = time.monotonic() + timeout
    last = None
    while time.monotonic() < end:
        try:
            value = probe()
            if value:
                return value
        except RuntimeError as error:
            last = error
        except subprocess.TimeoutExpired:
            last = RuntimeError("kubectl timed out")
        time.sleep(0.4)
    raise RuntimeError("Timed out waiting for " + message) from last


# Keep a publisher alive for every directory transition. Each subscriber
# checks the origin-specific payload and that the source sequence advances.
NODE = r"""
import os, pathlib, subprocess, sys, time, urllib.request
node, workers, directory = sys.argv[1:]
endpoint = pathlib.Path("/tmp/endpoints")
while not endpoint.exists():
    time.sleep(.1)
ip = os.environ["POD_IP"]
server = subprocess.Popen([
    "/usr/local/bin/lunacast", "--role=standalone", "--server-mode=relay",
    "--workers="+workers, "--node-id="+node, "--listen=127.0.0.1:4433", "--dispatch=pure",
    "--mesh-listen="+ip+":4444", "--mesh-advertise="+ip+":4444",
    "--admin-http=127.0.0.1:8080", "--cluster="+directory,
    "--gossip-listen="+ip+":4555", "--cluster-endpoints="+endpoint.read_text(),
    "--allow-unauthenticated=true", "--allow-insecure-transport=true",
    "--cascade-reannounce="+("true" if node == "2" else "false"),
])
req = urllib.request.Request("http://127.0.0.1:8080/metrics",
    headers={"Authorization": "Bearer "+os.environ["LUNACAST_ADMIN_TOKEN"]})
for _ in range(200):
    if server.poll() is not None:
        raise SystemExit(1)
    try:
        with urllib.request.urlopen(req,timeout=1) as r:
            if r.read().count(b'lunacast_active_tracks{') == int(workers):
                break
    except OSError:
        pass
    time.sleep(.1)
else:
    raise SystemExit(2)
# Rotate the first real publication across the router's worker slots.
for _ in range(int(node) % int(workers)):
    subprocess.run(["/usr/local/bin/lunacast-cli", "probe", "--addr", "127.0.0.1:4433",
                    "--insecure-dev-cert"], check=True, timeout=5)
pub = subprocess.Popen([
    "/usr/local/bin/lunacast-cli", "publish", "--addr", "127.0.0.1:4433",
    "--insecure-dev-cert", "--ns", "room/tree-"+node+"/alice", "--track", "data",
    "--framing", "line", "--media-kind", "data", "--input", "-", "--hold-ms", "0",
],stdin=subprocess.PIPE)
i = 0
while not pathlib.Path("/tmp/end").exists():
    i += 1
    pub.stdin.write(f"source-{node}-{i}\n".encode())
    pub.stdin.flush()
    time.sleep(.2)
pub.stdin.close()
if pub.wait(timeout=5) != 0:
    raise SystemExit(3)
server.wait()
"""

METRICS = r"""
import os, urllib.request
q = urllib.request.Request("http://127.0.0.1:8080/metrics",
    headers={"Authorization": "Bearer "+os.environ["LUNACAST_ADMIN_TOKEN"]})
for line in urllib.request.urlopen(q,timeout=2).read().decode().splitlines():
    if line.startswith(("lunacast_route_", "lunacast_active_tracks{",
                        "lunacast_cascade_upstream_pulls_total{")):
        print(line)
"""

# Persist only a startup marker. Give the relays time to observe a failed write
# while the replacement Redis container is down. No AOF or RDB is loaded.
REDIS = r"""
if [ -f /state/boot ]; then sleep 6; fi
touch /state/boot
printf 'bind 0.0.0.0\nsave ""\nappendonly no\nrequirepass %s\n' "$REDISCLI_AUTH" | redis-server -
"""


class Cluster:
    def __init__(self, args):
        self.args = args
        self.command = ["kubectl", "--context", args.context, "-n", args.namespace]
        self.prefix = "tree-" + secrets.token_hex(4)
        self.created = []
        self.secret = self.prefix + "-env"
        self.redis = self.prefix + "-redis"

    def kubectl(self, *cmd, data=None, timeout=15):
        result = subprocess.run(self.command + list(cmd), text=True, input=data,
                                capture_output=True, timeout=timeout)
        # Never print manifests, credentials or unfiltered container output.
        if result.returncode:
            detail = re.search(r"MOQT handshake failed|SUBSCRIBE timed out|MOQT error code \d+|"
                               r"exit code \d+|connection refused|container not found",
                               result.stdout + result.stderr) if cmd[0] == "exec" else None
            suffix = " " + detail.group() if detail else ""
            raise RuntimeError(f"kubectl {cmd[0]} failed for {cmd[1]}{suffix}")
        return result.stdout.strip()

    def create(self, kind, name, **fields):
        doc = {"apiVersion": "v1", "kind": kind, "metadata": {"name": name}, **fields}
        self.kubectl("create", "-f", "-", data=json.dumps(doc))
        self.created.append(kind.lower()+"/"+name)

    def cleanup(self):
        if self.created:
            self.kubectl("delete", *reversed(self.created), "--ignore-not-found=true",
                         "--wait=true", "--timeout=60s", timeout=70)
            print("Cleaned", self.prefix, len(self.created), "resources", flush=True)

    def diagnostics(self):
        for resource in self.created:
            if not resource.startswith("pod/"):
                continue
            name = resource.split("/")[1]
            try:
                status = self.status(name)
                state = status.get("containerStatuses", [{}])[0].get("state", {})
                print(name, status["phase"], list(state), state.get("terminated", {}).get("exitCode"))
                if name.startswith(self.prefix + "-n") and status["phase"] == "Running":
                    print(json.dumps(self.stats(int(name.split("-n")[-1]))))
            except (RuntimeError, subprocess.TimeoutExpired):
                pass

    def pod(self, name, image, command, env, **spec):
        container = dict(name="test", image=image, imagePullPolicy="Never", command=command,
                         env=env, securityContext=dict(allowPrivilegeEscalation=False,
                                                        capabilities={"drop": ["ALL"]}))
        if name == self.redis:
            container["volumeMounts"] = [{"name": "state", "mountPath": "/state"}]
        self.create("Pod", name, spec=dict(containers=[container],
                    automountServiceAccountToken=False, enableServiceLinks=False,
                    terminationGracePeriodSeconds=2, **spec))

    def env(self, name, key):
        return dict(name=name, valueFrom=dict(secretKeyRef=dict(name=self.secret, key=key)))

    def status(self, name):
        return json.loads(self.kubectl("get", "pod", name, "-o", "json"))["status"]

    def ip(self, name):
        def ready():
            status = self.status(name)
            return status["phase"] == "Running" and status.get("podIP")
        return wait_for(name+" pod IP", ready)

    def run(self, pod, *command):
        timeout = 105 if "subscribe" in command else 35
        return self.kubectl("exec", pod, "--", *command, timeout=timeout)

    def redis_cli(self, *args):
        return self.run(self.redis, "redis-cli", "--raw", *args)

    def start(self):
        print("Starting", self.prefix, self.args.workers, "workers per node", flush=True)
        self.create("Secret", self.secret, stringData={
            name: secrets.token_hex(32) for name in
            ["CLUSTER_SECRET", "ADMIN_TOKEN", "CERT_SEED", "REDIS_PASSWORD"]
        })
        self.pod(self.redis, self.args.redis_image, ["sh", "-ec", REDIS],
                 [self.env("REDISCLI_AUTH", "REDIS_PASSWORD")], restartPolicy="Always",
                 volumes=[{"name": "state", "emptyDir": {}}])
        self.endpoint = "redis://"+self.ip(self.redis)+":6379"
        wait_for("Redis", lambda: self.redis_cli("ping") == "PONG")

    def name(self, node):
        return f"{self.prefix}-n{node}"

    def nodes(self, ids, backend="redis"):
        for node in ids:
            env = [self.env("LUNACAST_"+key, key) for key in
                   ["CLUSTER_SECRET", "ADMIN_TOKEN", "CERT_SEED", "REDIS_PASSWORD"]]
            env.append(dict(name="POD_IP", valueFrom=dict(fieldRef=dict(fieldPath="status.podIP"))))
            self.pod(self.name(node), self.args.image,
                     ["python3", "-u", "-c", NODE, str(node), str(self.args.workers), backend],
                     env, restartPolicy="Never")
        ips = {node: self.ip(self.name(node)) for node in ids}
        for node in ids:
            endpoint = self.endpoint if backend in ("redis", "etcd") else ",".join(
                ip+":4555" for key, ip in ips.items() if key != node)
            self.run(self.name(node), "python3", "-c",
                     "import os,sys;open('/tmp/config','w').write(sys.argv[1]);"
                     "os.replace('/tmp/config','/tmp/endpoints')", endpoint)
        for node in ids:
            def ready():
                stats = self.stats(node)
                if stats["origin.live"] == 1 and stats["tracks"]:
                    return stats["tracks"]
            slots = wait_for(f"node {node} live route", ready)
            print(backend, "node", node, "publisher slots", slots, flush=True)

    def stats(self, node):
        data = self.run(self.name(node), "python3", "-c", METRICS)
        stats = {"workers": 0, "pulls": 0, "tracks": [], "pull_workers": []}
        for line in data.splitlines():
            value = int(line.split()[-1])
            labels = dict(re.findall(r'(\w+)="([^"]+)"', line))
            if line.startswith("lunacast_active_tracks"):
                stats["workers"] += 1
                if value:
                    stats["tracks"].append(int(labels["worker_slot"]))
            elif line.startswith("lunacast_cascade_upstream_pulls_total"):
                stats["pulls"] += value
                if value:
                    stats["pull_workers"].append(int(labels["worker_slot"]))
            else:
                stats[labels["kind"]+"."+labels.get("state", "failures")] = value
        required = {f"{kind}.{state}" for kind in ("origin", "cascade")
                    for state in ("pending", "live", "expired", "failures")}
        check(stats["workers"] == self.args.workers and required.issubset(stats),
              f"node {node} missing worker or lease metrics")
        return stats

    def route_ttl(self, origin, mid=False):
        parts = ["room", f"tree-{origin}"] + ([] if mid else ["alice"])
        key = ".".join(s.encode().hex() for s in parts)
        return int(self.redis_cli("pttl", f"lunacast:v1:route:{key}@{2 if mid else origin}"))

    def subscribe(self, pair, count=6):
        source, dest = pair
        text = self.run(self.name(dest), "/usr/local/bin/lunacast-cli", "subscribe",
                        "--addr", "127.0.0.1:4433", "--insecure-dev-cert", "--ns",
                        f"room/tree-{source}/alice", "--track", "data", "--framing", "line",
                        "--max-objects", str(count), "--timeout-ms", "8000", "--output", "-")
        seq = [int(v) for v in re.findall(rf"^source-{source}-(\d+)$", text, re.M)]
        check(len(seq) == count and max(seq) > min(seq),
              f"invalid payload {source}->{dest}: got {len(seq)} of {count} {seq[:2]}..{seq[-2:]}")
        if count > 256:
            check(seq == list(range(seq[0], seq[0] + count)),
                  f"missing or reordered frames {source}->{dest}: {seq[0]}..{seq[-1]}")
        return f"{source}->{dest}:{min(seq)}..{max(seq)}"

    def mesh(self, ids):
        pairs = [(a, b) for a in ids for b in ids if a != b]
        with concurrent.futures.ThreadPoolExecutor(max_workers=5) as pool:
            results = list(pool.map(self.subscribe, pairs))
        print(f"{len(ids)} nodes, {len(results)} directions:", *results, flush=True)
        time.sleep(1.3)
        for node in ids:
            stats = self.stats(node)
            check(stats["origin.live"] == 1 and stats["origin.expired"] == 0
                  and stats["pulls"] > 0, f"invalid node {node} metrics {stats}")
            print("node", node, json.dumps(stats), flush=True)

    def test(self):
        self.start()
        self.nodes([1])
        wait_for("initial route", lambda: self.route_ttl(1) > 0)
        time.sleep(11)
        ttl = self.route_ttl(1)
        check(0 < ttl <= 10000, "origin lease expired")
        print("Origin lease after 11 seconds, PTTL", ttl, flush=True)
        self.nodes([2])
        with concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
            # One subscription crosses both the native and L3 idle deadlines
            # and consumes more than each peer's initial stream credit.
            started = time.monotonic()
            delivery = pool.submit(self.subscribe, (1, 2), 340)
            wait_for("Mid route", lambda: self.route_ttl(1, mid=True) > 0 and
                     self.stats(2)["cascade.live"] == 1, 10)
            time.sleep(10.5)
            mid_ttl = self.route_ttl(1, mid=True)
            check(mid_ttl > 0, "Mid lease expired")
            print("Mid lease after 10.5 seconds, PTTL", mid_ttl, json.dumps(self.stats(2)),
                  flush=True)
            result = delivery.result()
            elapsed = time.monotonic() - started
            check(elapsed > 60 and self.route_ttl(1) > 0 and self.route_ttl(1, mid=True) > 0,
                  "continuous delivery did not span the L3 idle deadline")
            print("Late join", result, "340 frames in", round(elapsed, 2), "seconds", flush=True)
        self.mesh([1, 2])
        before = self.stats(1)["origin.failures"]
        canary = self.prefix + "-canary"
        check(self.redis_cli("set", canary, "1") == "OK", "Redis marker write failed")
        self.redis_cli("shutdown", "nosave")
        wait_for("Redis container restart", lambda:
                 self.status(self.redis)["containerStatuses"][0]["restartCount"] > 0)
        wait_for("empty-store restart and route recovery", lambda:
                 self.redis_cli("ping") == "PONG" and self.route_ttl(1) > 0)
        check(self.redis_cli("exists", canary) == "0", "Redis restored pre-restart data")
        after = self.stats(1)["origin.failures"]
        check(after > before, "write failure counter did not advance")
        print("Redis restarted without persistence, origin route restored, write failures",
              before, "->", after, flush=True)
        self.nodes([3])
        self.mesh([1, 2, 3])
        self.nodes([4, 5])
        self.mesh([1, 2, 3, 4, 5])
        self.run(self.name(1), "touch", "/tmp/end")
        wait_for("origin withdrawal", lambda: self.route_ttl(1) == -2
                 and self.stats(1)["origin.live"] == 0)
        print("Origin withdrawal confirmed", flush=True)
        if self.args.gossip:
            self.nodes([6, 7], "gossip")
            time.sleep(11)
            self.mesh([6, 7])
        print("K8S_ROUTE_LEASES_OK", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--context", required=True, choices=["orbstack"])
    parser.add_argument("--namespace", required=True)
    parser.add_argument("--image", required=True)
    parser.add_argument("--redis-image", default="redis:7-alpine")
    parser.add_argument("--workers", type=int, default=4)
    parser.add_argument("--gossip", action="store_true")
    cluster = Cluster(parser.parse_args())
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    try:
        cluster.test()
    except Exception:
        cluster.diagnostics()
        raise
    finally:
        cluster.cleanup()
