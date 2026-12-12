#!/usr/bin/env python3
"""Exercise both Helm workloads and rendered alert rules in an isolated OrbStack namespace.

Requires a local validation image containing LunaCast and Python 3, and cached
Prometheus. The post-renderer runs in memory after helm template (Helm 3 and 4).
"""
import argparse
import json
from pathlib import Path
import secrets
import subprocess
import textwrap
from contextlib import ExitStack

CHART = Path(__file__).resolve().parents[1] / "deploy/helm/lunacast"
# Test both sets of rules by firing labels. Descriptions differ between manifests.
# Two drop reasons on the same node exercise many-to-one vector matching.
RULE_TEST = """
rule_files: [alerts.yml]
evaluation_interval: 1m
tests:
  - interval: 1m
    input_series:
      - series: lunacast_objects_fanned_out_total{node_id="7",worker_slot="0"}
        values: 0+600x6
      - series: lunacast_pacer_dropped_objects_total{node_id="7",worker_slot="0",reason="budget"}
        values: 0+60x6
      - series: lunacast_pacer_dropped_objects_total{node_id="7",worker_slot="0",reason="ttl"}
        values: 0+6x6
      - series: lunacast_route_leases{node_id="7",kind="origin",state="expired"}
        values: 1x6
      - series: lunacast_route_write_failures_total{node_id="7",kind="origin"}
        values: 0+3x6
      - series: lunacast_sfu_tick_overruns_total{node_id="7",worker_slot="0"}
        values: 0+12x6
      - series: lunacast_sfu_tick_duration_ms_count{node_id="7",worker_slot="0"}
        values: 0+600x6
    promql_expr_test:
      - expr: count by (alertname, node_id, reason, kind, worker_slot) (ALERTS{alertstate="firing"})
        eval_time: 6m
        exp_samples:
          - labels: '{alertname="LunaCastPacerDropSpike",node_id="7",reason="budget"}'
            value: 1
          - labels: '{alertname="LunaCastExpiredRoutes",node_id="7",kind="origin"}'
            value: 1
          - labels: '{alertname="LunaCastRouteWritesFailing",node_id="7",kind="origin"}'
            value: 1
          - labels: '{alertname="LunaCastSlowSFUTicks",node_id="7",worker_slot="0"}'
            value: 1
"""
METRICS = """
from urllib.request import Request, urlopen
token = open('/var/run/lunacast/secrets/admin-token').read().strip()
req = Request('http://127.0.0.1:8080/metrics', headers={'Authorization': 'Bearer ' + token})
data = urlopen(req, timeout=3).read().decode()
lines = [line for line in data.splitlines() if line.startswith('lunacast_active_peers{')]
if not lines:
    raise RuntimeError('missing active peer metrics')
print(*lines, sep='\\n')
"""


def run(*args, stdin=None):
    return subprocess.run(args, input=stdin, text=True, stdout=subprocess.PIPE,
                          check=True, timeout=55).stdout.strip()


def post_render(manifests, kubectl, kind):
    # Use kubectl's YAML decoder so this also works without PyYAML or plugins.
    rendered = kubectl("create", "--dry-run=client", "-f", "-", "-o", "json", stdin=manifests)
    while rendered:
        item, end = json.JSONDecoder().raw_decode(rendered)
        rendered = rendered[end:].lstrip()
        if item["kind"] == kind:
            spec = item["spec"]["template"]["spec"]
            spec.pop("hostNetwork")
            spec["dnsPolicy"] = "ClusterFirst"
            for container in spec["containers"]:
                for port in container["ports"]:
                    port.pop("hostPort", None)
                # Without host networking, kubelet's loopback is not the pod's.
                for probe in ("readinessProbe", "livenessProbe"):
                    check = container[probe].pop("httpGet")
                    url = f"http://127.0.0.1:{check['port']}{check['path']}"
                    container[probe]["exec"] = {"command": [
                        "python3", "-c", f"import urllib.request; urllib.request.urlopen('{url}')"]}
        elif item["kind"] not in ("ConfigMap", "ServiceAccount", "Service", "PodDisruptionBudget"):
            raise ValueError(item["kind"])
        yield item


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--namespace", required=True)
    parser.add_argument("--image", required=True)
    parser.add_argument("--prometheus-image", default="quay.io/prometheus/prometheus:v3.11.2")
    args = parser.parse_args()
    repo, tag = args.image.rsplit(":", 1)
    prefix = "helm-smoke-" + secrets.token_hex(5)
    ns = args.namespace

    def kubectl(*command, stdin=None):
        return run("kubectl", "--context", "orbstack", "--namespace", ns, *command, stdin=stdin)

    def create(obj):
        metadata = obj["metadata"]
        if not metadata["name"].startswith(prefix) or metadata.get("namespace", ns) != ns:
            raise ValueError("unexpected resource name or namespace")
        ref = kubectl("create", "-f", "-", "-o", "name", stdin=json.dumps(obj))
        cleanup.callback(kubectl, "delete", ref, "--ignore-not-found",
                         "--cascade=foreground", "--timeout=40s")
        return ref

    def render(release, *options):
        return run("helm", "template", release, str(CHART), "--namespace", ns, *options)

    with ExitStack() as cleanup:
        rules = render(prefix, "--show-only", "templates/prometheusrule.yaml")
        raw = (CHART.parents[1] / "k8s/monitoring/prometheusrule.yaml").read_text()
        files = {}
        for name, doc in (("helm", rules), ("k8s", raw)):
            files[name + ".yml"] = textwrap.dedent(doc.split("\nspec:\n", 1)[1])
            files[name + "-test.yml"] = RULE_TEST.replace("alerts.yml", name + ".yml")
        create({"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": prefix},
                "data": files})
        promtool = create({"apiVersion": "v1", "kind": "Pod", "metadata": {"name": prefix},
            "spec": {"restartPolicy": "Never", "automountServiceAccountToken": False,
                     "containers": [{"name": "check", "image": args.prometheus_image,
                         "imagePullPolicy": "Never",
                         "workingDir": "/rules",
                         "command": ["/bin/sh", "-ec", "for name in helm k8s; do "
                                     "/bin/promtool check rules $name.yml; "
                                     "/bin/promtool test rules $name-test.yml; done"],
                         "volumeMounts": [{"name": "rules", "mountPath": "/rules"}]}],
                     "volumes": [{"name": "rules", "configMap": {"name": prefix}}]}})
        try:
            kubectl("wait", promtool, "--for=jsonpath={.status.containerStatuses[0].state.terminated.exitCode}",
                    "--timeout=30s")
        finally:
            print(kubectl("logs", promtool), flush=True)
        if kubectl("get", promtool, "-o", "jsonpath={.status.containerStatuses[0].state.terminated.exitCode}") != "0":
            raise RuntimeError("promtool failed")
        create({"apiVersion": "v1", "kind": "Secret", "metadata": {"name": prefix},
                "stringData": {key: secrets.token_hex(32) for key in
                               ("admin-token", "cluster-secret", "cert-seed", "auth-jwt-secret")}})
        for kind in ("DaemonSet", "StatefulSet"):
            release = prefix + "-" + kind.lower()
            rendered = render(release, "--set-string", f"image.repository={repo},image.tag={tag}",
                              "--set", f"workloadKind={kind},existingSecret={prefix},replicaCount=1,"
                              "image.pullPolicy=Never,server.dispatch=pure,server.workers=1,"
                              "server.drainGraceMs=200,terminationGracePeriodSeconds=5,"
                              "resources.requests.cpu=50m,resources.requests.memory=64Mi,"
                              "resources.limits.memory=256Mi,monitoring.serviceMonitor.enabled=false,"
                              "monitoring.prometheusRule.enabled=false")
            for obj in post_render(rendered, kubectl, kind):
                create(obj)
            workload = kind.lower() + "/" + release + "-lunacast"
            print(kubectl("rollout", "status", workload, "--timeout=35s"), flush=True)
            pods = json.loads(kubectl("get", "pods", "-l", "app.kubernetes.io/instance=" + release,
                                      "-o", "json"))["items"]
            if len(pods) != 1 or not pods[0]["status"]["containerStatuses"][0]["ready"]:
                raise RuntimeError(f"{kind}: expected one ready pod")
            print(kind, "Ready", kubectl("exec", pods[0]["metadata"]["name"],
                                         "--", "python3", "-c", METRICS), flush=True)
    print(prefix, "cleaned up")


if __name__ == "__main__":
    main()
