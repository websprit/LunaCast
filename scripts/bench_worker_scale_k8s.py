#!/usr/bin/env python3
"""OrbStack cross-Pod QUIC smoke. Requires a local image with Python, lunacast,
lunacast_bench and lunacast-cli, and an existing disposable test namespace.
The 4-worker case runs a non-privileged UID 0 container with BPF and NET_ADMIN.
All other containers run as UID 10001 with no capabilities. No host networking.
"""
import argparse
import json
import secrets
import signal
import subprocess
import time

args = argparse.ArgumentParser(description=__doc__)
args.add_argument("--namespace", required=True)
args.add_argument("--image", required=True)
args.add_argument("--cases", nargs="+", choices=["1", "2", "4", "8", "rate"],
                  default=["1", "2", "4", "8", "rate"])
opts = args.parse_args()
prefix = "scale-" + secrets.token_hex(4)
owned = []


def kubectl(*argv, data=None, check=True):
    cmd = ["kubectl", "--context", "orbstack", "-n", opts.namespace, *argv]
    result = subprocess.run(cmd, input=data, text=True, capture_output=True, timeout=65)
    if check and result.returncode:
        # The Kubernetes API can echo rejected secret contents in diagnostics.
        if argv[0] == "create":
            raise RuntimeError("failed to create isolated test resource")
        raise RuntimeError(result.stderr[-1000:])
    return result.stdout


def create(kind, name, **body):
    manifest = {"apiVersion": "v1", "kind": kind, "metadata": {"name": name}, **body}
    kubectl("create", "-f", "-", data=json.dumps(manifest))
    owned.append(kind.lower() + "/" + name)


def launch(name, command, keys, ebpf=False):
    caps = {"drop": ["ALL"]}
    if ebpf:
        caps["add"] = ["BPF", "NET_ADMIN"]
    container = {
        "name": "test", "image": opts.image, "imagePullPolicy": "Never", "command": command,
        "securityContext": {"readOnlyRootFilesystem": True, "allowPrivilegeEscalation": False,
                            "capabilities": caps},
        "env": [{"name": k, "valueFrom": {"secretKeyRef": {"name": prefix, "key": k}}}
                for k in keys],
        "resources": {"requests": {"cpu": "100m", "memory": "64Mi"}, "limits": {"memory": "512Mi"}},
    }
    create("Pod", name, spec={
        "automountServiceAccountToken": False, "enableServiceLinks": False, "restartPolicy": "Never",
        "terminationGracePeriodSeconds": 5,
        # OrbStack drops the effective capabilities of non-root processes on exec.
        # Only the eBPF server needs UID 0 and the two capabilities above.
        "securityContext": {"runAsUser": 0 if ebpf else 10001, "runAsGroup": 10001,
                            "runAsNonRoot": not ebpf, "seccompProfile": {"type": "RuntimeDefault"}},
        "containers": [container],
    })
    for _ in range(80):
        pod = json.loads(kubectl("get", "pod", name, "-o", "json"))
        status = pod["status"]
        if status["phase"] == "Running":
            return status["podIP"]
        if status["phase"] in ("Failed", "Succeeded"):
            break
        time.sleep(.25)
    raise RuntimeError(f"{name} failed startup: " + kubectl("logs", name, check=False)[-500:])


def run(name, code, *argv):
    return json.loads(kubectl("exec", "-i", name, "--", "python3", "-", *map(str, argv), data=code))


WORKER = r"""
import glob, json, os, re, signal, sys, time, urllib.request
count, restart = map(int, sys.argv[1:])
def slots():
    result = {}
    for path in glob.glob('/proc/[0-9]*/cmdline'):
        try:
            cmd = open(path, 'rb').read().split(b'\0')
        except FileNotFoundError:
            continue
        if b'--role=worker' in cmd and cmd[0] == b'/usr/local/bin/lunacast':
            slot = next(int(a.split(b'=')[1]) for a in cmd if a.startswith(b'--worker-slot='))
            result[slot] = int(path.split('/')[2])
    return result

pids = slots()
if count > 1 and sorted(pids) != list(range(count)):
    raise RuntimeError('worker PID count mismatch')
if restart:
    slot = count - 1
    os.kill(pids[slot], signal.SIGKILL)
    for _ in range(100):
        new = slots().get(slot)
        if new and new != pids[slot]:
            break
        time.sleep(.05)
    else:
        raise RuntimeError('worker was not replaced')
    time.sleep(1.5)
req = urllib.request.Request('http://127.0.0.1:8080/metrics',
                             headers={'Authorization': 'Bearer ' + os.environ['LUNACAST_ADMIN_TOKEN']})
for _ in range(50):
    text = urllib.request.urlopen(req, timeout=2).read().decode()
    values = {int(s): int(n) for s,n in re.findall(
        r'^lunacast_objects_fanned_out_total\{[^}]*worker_slot="(\d+)"\} (\d+)', text, re.M)}
    if sorted(values) == list(range(count)) and sum(values.values()) > 0:
        break
    time.sleep(.2)
else:
    raise RuntimeError('incomplete worker metrics')
result = {'objects_fanned_out': values, 'pids': slots()}
if restart:
    result['replaced_pid'] = pids[slot]
if count == 4:
    programs = []
    for path in glob.glob('/proc/1/fdinfo/*'):
        try:
            info = dict(re.findall(r'^(prog_type|prog_id|map_type):\s*(\d+)', open(path).read(), re.M))
        except FileNotFoundError:
            continue
        if info.get('prog_type') == '21' and 'prog_id' in info:  # BPF_PROG_TYPE_SK_REUSEPORT
            programs.append(info)
    if not programs:
        raise RuntimeError('no live BPF program on supervisor')
    result['bpf'] = programs
print(json.dumps(result))
"""

MEDIA = r"""
import os, sys, subprocess
seed = os.environ['LUNACAST_CERT_SEED']
try:
    p = subprocess.run(['/usr/local/bin/lunacast_bench', 'netem-cell', sys.argv[1] + ':4433',
                        seed, '16', '2', '1', '20'], capture_output=True, timeout=50)
except subprocess.TimeoutExpired:
    raise RuntimeError('media test timed out') from None
if p.returncode:
    raise RuntimeError('media test failed: ' + p.stderr.decode(errors='replace').replace(seed, '***')[-500:])
sys.stdout.buffer.write(p.stdout)
"""


def verify(name, count, client, ip, phase):
    row = run(client, MEDIA, ip)
    if (row["received"] != 320 or row["expected"] != 320 or row["auth_errors"]
            or row["closed_early"] or not row["sframe"]):
        raise RuntimeError(f"{count} workers delivery failed: {row}")
    time.sleep(1.2)  # Worker zero aggregates the other slots every second.
    metrics = run(name, WORKER, count, 0)
    print(json.dumps(dict(workers=count, phase=phase, **row, **metrics)), flush=True)
    return metrics


def exercise(count, client, keys):
    mode = "ebpf" if count == 4 else "pure"
    name = f"{prefix}-{count}w"
    ip = launch(name, [
        "/usr/local/bin/lunacast", "--role=standalone", f"--dispatch={mode}",
        "--ebpf-fallback=false", f"--workers={count}", "--listen=0.0.0.0:4433",
        "--server-mode=relay", "--admin-http=127.0.0.1:8080",
        "--allow-unauthenticated=true", "--drain-grace-ms=300", "--high-throughput",
    ], keys, ebpf=count == 4)
    for _ in range(50):
        logs = kubectl("logs", name)
        if "LUNACAST_READY " in logs:
            break
        time.sleep(.2)
    else:
        raise RuntimeError(f"{name} did not become ready: {logs[-500:]}")
    if mode == "ebpf" and "SO_ATTACH_REUSEPORT_EBPF active" not in logs:
        raise RuntimeError("kernel dispatch missing")
    before = verify(name, count, client, ip, "initial")
    if count > 1:
        changed = run(name, WORKER, count, 1)
        after = verify(name, count, client, ip, "recovered")
        slot = str(count - 1)
        if before["pids"][slot] != changed["replaced_pid"] or after["pids"][slot] == changed["replaced_pid"]:
            raise RuntimeError("worker PID did not change")
        if count == 4 and before["bpf"] != after["bpf"]:
            raise RuntimeError("BPF program changed across worker restart")


RATE = r"""
import json, os, subprocess, time
def mint(user, rate):
    return subprocess.check_output([
        '/usr/local/bin/lunacast', 'token', '--room=limited', '--sub=' + user,
        '--max-bitrate-bps=' + str(rate), '--ttl-sec=60',
    ], text=True).strip()
payload = b''.join(bytes([65 + i]) * 512 + b'\n' for i in range(10))
def trial(rate):
    args = ['--addr', '127.0.0.1:4433', '--insecure-dev-cert', '--token-env', 'JWT',
            '--ns', 'room/limited/alice', '--track', 'audio-' + str(rate),
            '--media-kind', 'audio', '--framing', 'line']
    cli = '/usr/local/bin/lunacast-cli'
    with subprocess.Popen([cli, 'subscribe', *args, '--timeout-ms', '6000', '--max-objects', '10'],
                          env=dict(os.environ, JWT=mint('bob', rate)), stdout=subprocess.PIPE) as sub:
        try:
            time.sleep(.15)
            started = time.monotonic()
            with subprocess.Popen([cli, 'publish', *args, '--hold-ms', '4000'],
                                  env=dict(os.environ, JWT=mint('alice', 0)), stdin=subprocess.PIPE) as pub:
                try:
                    pub.stdin.write(payload)
                    pub.stdin.close()
                    received = sub.communicate(timeout=8)[0]
                    elapsed = time.monotonic() - started
                    # Each line is a distinct MOQT group. Delivery order across groups can differ.
                    if sub.returncode or sorted(received.splitlines()) != sorted(payload.splitlines()):
                        raise RuntimeError('trial failed at %d bps: %d bytes' % (rate, len(received)))
                    return elapsed, received == payload
                finally:
                    pub.terminate()
        finally:
            sub.terminate()

(fast, fast_ordered), (limited, limited_ordered) = trial(0), trial(4000)
if limited - fast < .7:
    raise RuntimeError('expected at least 700ms added delay after exhausting the 4KiB burst')
print(json.dumps({'uncapped_s': fast, '4000bps_s': limited, 'payload_bytes': 5120,
                  'uncapped_in_order': fast_ordered, 'limited_in_order': limited_ordered}))
"""


def rate_check():
    name = prefix + "-rate"
    launch(name, ["/usr/local/bin/lunacast", "--listen=127.0.0.1:4433", "--server-mode=relay",
                  "--drain-grace-ms=300"], ["LUNACAST_CERT_SEED", "LUNACAST_AUTH_JWT_SECRET"])
    print(json.dumps(run(name, RATE)), flush=True)


def interrupted(sig, frame):
    raise SystemExit(128 + sig)


signal.signal(signal.SIGTERM, interrupted)
try:
    keys = ["LUNACAST_CERT_SEED", "LUNACAST_CLUSTER_SECRET", "LUNACAST_ADMIN_TOKEN"]
    create("Secret", prefix, stringData={k: secrets.token_hex(32) for k in keys + ["LUNACAST_AUTH_JWT_SECRET"]})
    client = prefix + "-client"
    if any(case != "rate" for case in opts.cases):
        launch(client, ["sleep", "600"], keys[:1])
    for case in opts.cases:
        if case == "rate":
            rate_check()
        else:
            exercise(int(case), client, keys)
finally:
    if owned:
        kubectl("delete", *reversed(owned), "--ignore-not-found", "--timeout=45s")
