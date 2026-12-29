#!/usr/bin/env python3
"""Machine-checked contract verifier for `deploy/` production manifests.

Verifies without third-party dependencies:
1. Every CLI `--flag` referenced across `deploy/k8s/*.yaml`, `deploy/systemd/lunacast.service`,
   and `deploy/windows/install-service.ps1` exists verbatim in `server/config*.mbt`.
2. Zero forbidden plaintext secret CLI flags (`--admin-token=`, `--cluster-secret=`,
   `--cert-seed=`, `--redis-password=`, `--auth-jwt-secret=`, `--webhook-secret=`) appear in `deploy/`.
3. Every `LUNACAST_*` environment variable in `deploy/systemd/lunacast.env.example` and
   K8s `secretKeyRef` env entries matches `server/config*.mbt` verbatim.
4. `deploy/k8s/kustomization.yaml` references existing YAML manifests on disk.
5. Kubernetes workload manifests (`daemonset.yaml`, `statefulset.yaml`) satisfy all
   architecture production rules:
   - `hostNetwork: true` & `dnsPolicy: ClusterFirstWithHostNet`
   - `terminationGracePeriodSeconds >= 60`
   - `readOnlyRootFilesystem: true` & `runAsNonRoot: true`
   - `requests.cpu` present and **NO `limits.cpu`** (zero Linux CFS throttling)
   - Dynamic `--node-id-from-hostname` (never static `--node-id=1` across multi-pod workloads)
   - Loopback-bound `--admin-http=127.0.0.1:` (never `0.0.0.0` under `hostNetwork: true`)
   - Separate `/livez` liveness and `/readyz` readiness probes
6. If PyYAML (`yaml`) is installed, also parses every `.yaml` file strictly.
7. Release identifiers, SDKs and default deployment images agree with `moon.mod`.
"""

from __future__ import annotations

import json
import pathlib
import re
import shutil
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
CONFIG_SOURCES = [
    ROOT / "server/config.mbt",
    ROOT / "server/config_parse.mbt",
]
METRICS_SOURCE = ROOT / "server/metrics.mbt"
DEPLOY_DIR = ROOT / "deploy"

FORBIDDEN_CLI_FLAGS = {
    "admin-token",
    "metrics-token",
    "redis-password",
    "cluster-secret",
    "etcd-token",
    "cert-seed",
    "auth-jwt-secret",
    "webhook-secret",
}


def check_release_versions(failures: list[str]) -> None:
    """Keep independent package and deployment entry points on the same release."""
    version_field = r'^version\s*=\s*"([^"]+)"'
    versions = re.findall(version_field, (ROOT / "moon.mod").read_text(encoding="utf-8"), re.MULTILINE)
    if len(versions) != 1:
        failures.append("moon.mod: expected a single module version")
        return
    version = versions[0]

    def expect(name: str, pattern: str, *, prefix: str = "") -> None:
        path = ROOT / name
        if not path.is_file():
            failures.append(f"Missing release metadata file: {name}")
            return
        found = re.findall(pattern, path.read_text(encoding="utf-8"), re.MULTILINE)
        expected = prefix + version
        if not found or any(value != expected for value in found):
            failures.append(f"{name}: expected {expected} from moon.mod, found {found}")

    expect("lunacast.mbt", r'fn version\(\)\s*->\s*String\s*\{\s*"([^"]+)"')
    expect("server/config_parse.mbt", r'version_string\s*:\s*String\s*=\s*"lunacast (\S+) ')
    # Include every SETUP implementation literal, including both server transport paths.
    for name in (
        "moqt/session/session_state.mbt", "server/peer_bridge.mbt", "server/ws_qmux.mbt",
        "cascade/mesh_quic.mbt", "client/config.mbt", "wasm_sdk/client.mbt",
        "cmd/lunacast-cli/main.mbt", "cmd/lunacast-recorder/main.mbt",
        "cmd/lunacast-rtmp-ingest/main.mbt", "testkit/client_harness.mbt",
    ):
        expect(name, r'\bimplementation(?:~\s*:\s*Bytes)?\s*=\s*b"[^"/]+/([^"]+)"')
    expect("ffi/c_bridge.c", r'return "lunacast-core/([^"]+)"')
    expect("ffi/include/lunacast.h", r'"lunacast-core/([^"]+)"')
    expect("sdk/python/pyproject.toml", version_field)
    expect("sdk/python/lunacast/__init__.py", r'^__version__\s*=\s*"([^"]+)"')
    expect("sdk/ts/package.json", r'^\s*"version"\s*:\s*"([^"]+)"')
    expect("deploy/helm/lunacast/Chart.yaml", r'^version:\s*"?([^"\s]+)')
    expect("deploy/helm/lunacast/Chart.yaml", r'^appVersion:\s*"?([^"\s]+)')
    expect("deploy/helm/lunacast/values.yaml", r'^\s*tag:\s*"?([^"\s]+)', prefix="v")
    for workload in ("daemonset", "statefulset"):
        expect(f"deploy/k8s/{workload}.yaml", r'^\s*image:\s*"?\S+/lunacast:([^"\s]+)', prefix="v")
    for name in ("README.md", "README.zh-CN.md"):
        expect(name, r'^> \*\*[^\n`]*`v([^`]+)`')


def extract_supported_contract() -> tuple[set[str], set[str]]:
    src = "\n".join(p.read_text(encoding="utf-8") for p in CONFIG_SOURCES if p.is_file())
    flags = set(re.findall(r'^\s*"([a-z0-9-]+)"\s*=>', src, flags=re.MULTILINE))
    for bflag in (
        "high-throughput",
        "ebpf-fallback",
        "node-id-from-hostname",
        "auto-room-catalog",
        "allow-unauthenticated",
        "allow-insecure-transport",
    ):
        if f'"--{bflag}"' in src:
            flags.add(bflag)
    flags -= FORBIDDEN_CLI_FLAGS

    envs = set(re.findall(r'(?:@env\.get_env_var|\bread_env)\("(LUNACAST_[A-Z0-9_]+)"\)', src))
    return flags, envs


def check_cli_flags(path: pathlib.Path, valid_flags: set[str], failures: list[str]) -> None:
    text = path.read_text(encoding="utf-8")
    for lineno, line in enumerate(text.splitlines(), start=1):
        stripped = line.strip()
        if stripped.startswith("#"):
            continue
        for m in re.finditer(r"--([a-z0-9-]+)(?:=|\s|$|\"|\')", line):
            flag = m.group(1)
            if flag in FORBIDDEN_CLI_FLAGS:
                failures.append(
                    f"{path.relative_to(ROOT)}:{lineno}: forbidden plaintext secret CLI flag --{flag}"
                )
            elif flag not in valid_flags:
                failures.append(
                    f"{path.relative_to(ROOT)}:{lineno}: unknown CLI flag --{flag} (not in server/config*.mbt)"
                )


def check_env_file(path: pathlib.Path, valid_envs: set[str], failures: list[str]) -> None:
    for lineno, line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
        m = re.match(r"^\s*#?\s*(LUNACAST_[A-Z0-9_]+)\s*=", line)
        if m:
            var = m.group(1)
            if var not in valid_envs:
                failures.append(
                    f"{path.relative_to(ROOT)}:{lineno}: unknown env var {var} (not in server/config*.mbt)"
                )


def check_kustomization(path: pathlib.Path, failures: list[str]) -> None:
    rel = path.relative_to(ROOT)
    if not path.is_file():
        failures.append(f"Missing {rel}")
        return
    in_res = False
    for lineno, line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        if stripped == "resources:":
            in_res = True
            continue
        if in_res:
            if line.startswith("  - ") or line.startswith("- "):
                item = stripped.lstrip("-").strip()
                target = path.parent / item
                if not target.is_file():
                    failures.append(f"{rel}:{lineno}: referenced resource '{item}' does not exist")
            elif not line.startswith(" "):
                in_res = False


def check_k8s_workload(path: pathlib.Path, valid_envs: set[str], failures: list[str]) -> None:
    text = path.read_text(encoding="utf-8")
    rel = path.relative_to(ROOT)

    required_snippets = [
        ("hostNetwork: true", "missing zero-conntrack `hostNetwork: true`"),
        ("dnsPolicy: ClusterFirstWithHostNet", "missing `dnsPolicy: ClusterFirstWithHostNet`"),
        ("readOnlyRootFilesystem: true", "missing `readOnlyRootFilesystem: true`"),
        ("runAsNonRoot: true", "missing `runAsNonRoot: true`"),
        ("path: /livez", "missing `/livez` livenessProbe"),
        ("path: /readyz", "missing `/readyz` readinessProbe"),
        ("--node-id-from-hostname", "missing dynamic `--node-id-from-hostname`"),
        ("--admin-http=127.0.0.1:", "admin HTTP must bind strictly to 127.0.0.1 under hostNetwork"),
    ]
    for snippet, err in required_snippets:
        if snippet not in text:
            failures.append(f"{rel}: {err}")

    for lineno, line in enumerate(text.splitlines(), start=1):
        if line.lstrip().startswith("#"):
            continue
        if "--node-id=1" in line:
            failures.append(f"{rel}:{lineno}: hardcoded `--node-id=1` forbidden in multi-pod K8s manifest")
        if "--admin-http=0.0.0.0" in line:
            failures.append(f"{rel}:{lineno}: public `--admin-http=0.0.0.0` forbidden under hostNetwork")

    if "serviceName: lunacast-headless" in text:
        if not (path.parent / "service-headless.yaml").is_file():
            failures.append(f"{rel}: references `lunacast-headless` but service-headless.yaml is missing")

    ns_file = path.parent / "namespace.yaml"
    if "hostNetwork: true" in text and ns_file.is_file():
        ns_text = ns_file.read_text(encoding="utf-8")
        if re.search(r"pod-security\.kubernetes\.io/enforce:\s*(baseline|restricted)\b", ns_text):
            failures.append(
                f"{ns_file.relative_to(ROOT)}: pod-security enforce=baseline/restricted conflicts with hostNetwork: true in {rel}"
            )

    m_grace = re.search(r"terminationGracePeriodSeconds:\s*(\d+)", text)
    if not m_grace or int(m_grace.group(1)) < 60:
        failures.append(f"{rel}: terminationGracePeriodSeconds must be >= 60")

    in_limits = False
    limits_indent = -1
    for lineno, line in enumerate(text.splitlines(), start=1):
        raw = line.rstrip()
        if not raw or raw.lstrip().startswith("#"):
            continue
        indent = len(raw) - len(raw.lstrip())
        if raw.lstrip() == "limits:":
            in_limits = True
            limits_indent = indent
            continue
        if in_limits:
            if indent <= limits_indent:
                in_limits = False
            elif re.match(r"^\s*cpu\s*:", raw):
                failures.append(
                    f"{rel}:{lineno}: FORBIDDEN `limits.cpu` (induces Linux CFS throttling stalls)"
                )

    for m in re.finditer(r"^\s*-\s*name:\s*(LUNACAST_[A-Z0-9_]+)\s*$", text, flags=re.MULTILINE):
        var = m.group(1)
        if var not in valid_envs:
            failures.append(f"{rel}: unknown pod env var {var} (not in server/config*.mbt)")


def check_meeting_defaults(name: str, text: str, failures: list[str]) -> None:
    """Check compiled-in defaults and Helm output without inspecting any secrets."""
    live = "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))
    required = (
        "--admin-http=127.0.0.1:", "--ws-listen=127.0.0.1:", "--enable-debug-http=false",
        "--auto-room-catalog=true", "--require-origin=true", "--allowed-origins=",
        "--admin-token-file=", "--metrics-token-file=", "--auth-jwt-ed25519-pub-file=",
        "--revocation-file=/var/lib/lunacast/revocations.log",
    )
    for snippet in required:
        if snippet not in live:
            failures.append(f"{name}: missing meeting protection {snippet}")
    for flag in ("max-rooms-per-node", "max-participants-per-room", "max-client-connections",
                 "max-ingress-bps", "max-publish-ops-per-track"):
        if not re.search(rf"--{flag}=[1-9][0-9]*(?=\s|$)", live):
            failures.append(f"{name}: missing positive integer --{flag}")
    for flag in ("--allow-insecure-transport", "--allow-unauthenticated", "--mesh-listen=",
                 "--auth-jwt-secret-file=", "--allowed-origins=*"):
        if flag in live:
            failures.append(f"{name}: unsafe public default {flag}")


def check_meeting_boundary(failures: list[str]) -> None:
    for name in ("systemd/lunacast.service", "k8s/daemonset.yaml", "k8s/statefulset.yaml"):
        path = DEPLOY_DIR / name
        if path.is_file():
            check_meeting_defaults(name, path.read_text(encoding="utf-8"), failures)
    for name in ("k8s/monitoring/servicemonitor.yaml", "helm/lunacast/templates/servicemonitor.yaml"):
        text = (DEPLOY_DIR / name).read_text(encoding="utf-8")
        if "key: metrics-token" not in text or "scheme: https" not in text or "admin-token" in text:
            failures.append(f"{name}: use the dedicated read-only metrics credential over HTTPS")
    for name in ("k8s/configmap.yaml", "helm/lunacast/templates/configmap.yaml"):
        text = (DEPLOY_DIR / name).read_text(encoding="utf-8")
        for key in ("LUNACAST_AUTH_ISSUER", "LUNACAST_AUTH_AUDIENCE", "LUNACAST_ALLOWED_ORIGINS"):
            if key not in text:
                failures.append(f"{name}: missing {key}")
    site = (DEPLOY_DIR / "meeting/nginx.conf").read_text(encoding="utf-8")
    targets = re.findall(r"^\s*proxy_pass\s+([^;]+);", site, re.MULTILINE)
    expected = {"http://luna_issuer/api/config", "http://luna_issuer/api/token",
                "http://luna_browser/ws", "http://luna_browser/certificate.sha256"}
    if set(targets) != expected or len(targets) != len(expected) or ":8080" in site:
        failures.append("meeting/nginx.conf: public proxy endpoints must be explicitly allowlisted")
    for snippet in ("access_log off;", "location = /api/token", "location = /ws",
                    "limit_req zone=luna_tokens", "limit_conn luna_clients", "location / { return 404; }"):
        if snippet not in site:
            failures.append(f"meeting/nginx.conf: missing {snippet}")
    service = (DEPLOY_DIR / "meeting/lunacast-issuer.service").read_text(encoding="utf-8")
    if "admin-token" in service or any(line not in service.splitlines() for line in (
            "RestrictAddressFamilies=AF_UNIX AF_INET", "PrivateNetwork=true",
            "IPAddressDeny=any", "SocketBindDeny=any")):
        failures.append("meeting issuer must use a local socket and have no admin credential")


def check_yaml_syntax(yaml_files: list[pathlib.Path], failures: list[str]) -> str:
    try:
        import yaml  # type: ignore
    except ImportError:
        for yf in yaml_files:
            txt = yf.read_text(encoding="utf-8")
            if "apiVersion:" not in txt or "kind:" not in txt:
                failures.append(f"{yf.relative_to(ROOT)}: missing apiVersion or kind")
        return "structural"

    for yf in yaml_files:
        try:
            docs = list(yaml.safe_load_all(yf.read_text(encoding="utf-8")))
            if not docs or any(not isinstance(doc, dict) for doc in docs):
                failures.append(f"{yf.relative_to(ROOT)}: empty or non-mapping YAML document")
            elif any("apiVersion" not in doc or "kind" not in doc for doc in docs):
                failures.append(f"{yf.relative_to(ROOT)}: missing apiVersion/kind")
        except Exception as exc:
            failures.append(f"{yf.relative_to(ROOT)}: YAML parse error: {exc}")
    return "pyyaml"


def extract_exported_metrics() -> set[str]:
    src = METRICS_SOURCE.read_text(encoding="utf-8")
    names = set(re.findall(r'"(lunacast_[a-z0-9_]+)"', src))
    names.update(re.findall(r"(lunacast_[a-z0-9_]+)\{", src))
    # Histograms also export `_bucket`, `_sum`, and `_count` series in Prometheus format.
    for h in ("lunacast_subscribe_setup_duration_ms", "lunacast_first_frame_latency_ms", "lunacast_sfu_tick_duration_ms"):
        if h in names:
            names.add(f"{h}_bucket")
            names.add(f"{h}_sum")
            names.add(f"{h}_count")
    return names


def check_grafana_dashboard(
    path: pathlib.Path, exported_metrics: set[str], failures: list[str]
) -> int:
    if not path.is_file():
        failures.append(f"Missing Grafana dashboard: {path.relative_to(ROOT)}")
        return 0
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except Exception as exc:
        failures.append(f"{path.relative_to(ROOT)}: invalid JSON: {exc}")
        return 0
    panels = data.get("panels", [])
    if not isinstance(panels, list) or len(panels) < 8:
        failures.append(f"{path.relative_to(ROOT)}: expected >= 8 Grafana panels")
        return 0
    referenced: set[str] = set()
    for p in panels:
        for tgt in p.get("targets", []):
            expr = tgt.get("expr", "")
            for m in re.findall(r"\b(lunacast_[a-z0-9_]+)\b", expr):
                referenced.add(m)
                if m not in exported_metrics:
                    failures.append(
                        f"{path.relative_to(ROOT)}: unknown metric '{m}' in panel '{p.get('title')}' (not in server/metrics.mbt)"
                    )
    for tmpl in data.get("templating", {}).get("list", []):
        for m in re.findall(r"\b(lunacast_[a-z0-9_]+)\b", str(tmpl.get("query", ""))):
            referenced.add(m)
            if m not in exported_metrics:
                failures.append(
                    f"{path.relative_to(ROOT)}: unknown metric '{m}' in template variable (not in server/metrics.mbt)"
                )
    if len(referenced) < 10:
        failures.append(f"{path.relative_to(ROOT)}: expected >= 10 distinct metrics in dashboard")
    return len(referenced)


def check_prometheus_rules(
    path: pathlib.Path, exported_metrics: set[str], failures: list[str]
) -> int:
    if not path.is_file():
        failures.append(f"Missing PrometheusRule: {path.relative_to(ROOT)}")
        return 0
    text = path.read_text(encoding="utf-8")
    refs = set(re.findall(r"\b(lunacast_[a-z0-9_]+)\b", text))
    if not refs:
        failures.append(f"{path.relative_to(ROOT)}: no lunacast_* metrics referenced in alert rules")
    for m in sorted(refs):
        if m not in exported_metrics:
            failures.append(
                f"{path.relative_to(ROOT)}: unknown alert metric '{m}' (not in server/metrics.mbt)"
            )
    return len(refs)


def check_helm_chart(
    chart_dir: pathlib.Path,
    valid_flags: set[str],
    valid_envs: set[str],
    exported_metrics: set[str],
    failures: list[str],
) -> str:
    required_files = [
        "Chart.yaml",
        "values.yaml",
        "templates/_helpers.tpl",
        "templates/daemonset.yaml",
        "templates/statefulset.yaml",
        "templates/service.yaml",
        "templates/pdb.yaml",
        "templates/serviceaccount.yaml",
        "templates/configmap.yaml",
        "templates/servicemonitor.yaml",
        "templates/prometheusrule.yaml",
    ]
    for rf in required_files:
        if not (chart_dir / rf).is_file():
            failures.append(f"Missing Helm chart file: {(chart_dir / rf).relative_to(ROOT)}")
    if failures:
        return "missing"

    helpers = chart_dir / "templates/_helpers.tpl"
    check_cli_flags(helpers, valid_flags, failures)
    # Check Helm podSpec production redlines (ignoring Go template expression in terminationGracePeriodSeconds).
    htext = helpers.read_text(encoding="utf-8")
    for snippet, err in [
        ("hostNetwork: true", "missing hostNetwork: true"),
        ("dnsPolicy: ClusterFirstWithHostNet", "missing dnsPolicy: ClusterFirstWithHostNet"),
        ("readOnlyRootFilesystem: true", "missing readOnlyRootFilesystem: true"),
        ("runAsNonRoot: true", "missing runAsNonRoot: true"),
        ("path: /livez", "missing /livez probe"),
        ("path: /readyz", "missing /readyz probe"),
        ("--node-id-from-hostname", "missing --node-id-from-hostname"),
        ("--admin-http=127.0.0.1:", "admin HTTP must bind to 127.0.0.1"),
    ]:
        if snippet not in htext:
            failures.append(f"{helpers.relative_to(ROOT)}: {err}")
    for m in re.finditer(r"^\s*-\s*name:\s*(LUNACAST_[A-Z0-9_]+)\s*$", htext, flags=re.MULTILINE):
        if m.group(1) not in valid_envs:
            failures.append(f"{helpers.relative_to(ROOT)}: unknown env var {m.group(1)}")

    # Ensure values.yaml never sets limits.cpu (zero CFS throttling).
    vtext = (chart_dir / "values.yaml").read_text(encoding="utf-8")
    in_lim = False
    lim_ind = -1
    for lineno, line in enumerate(vtext.splitlines(), start=1):
        raw = line.rstrip()
        if not raw or raw.lstrip().startswith("#"):
            continue
        ind = len(raw) - len(raw.lstrip())
        if raw.lstrip() == "limits:":
            in_lim = True
            lim_ind = ind
            continue
        if in_lim:
            if ind <= lim_ind:
                in_lim = False
            elif re.match(r"^\s*cpu\s*:", raw):
                failures.append(f"{(chart_dir / 'values.yaml').relative_to(ROOT)}:{lineno}: FORBIDDEN limits.cpu")

    check_prometheus_rules(chart_dir / "templates/prometheusrule.yaml", exported_metrics, failures)

    # Also enforce non-root, readOnlyRootFilesystem, and zero limits.cpu on auxiliary sidecar/deployments!
    for aux in ("templates/recorder-deployment.yaml", "templates/rtmp-ingest-deployment.yaml"):
        ap = chart_dir / aux
        if ap.is_file():
            at = ap.read_text(encoding="utf-8")
            for req_s in ("runAsNonRoot: true", "readOnlyRootFilesystem: true"):
                if req_s not in at:
                    failures.append(f"{ap.relative_to(ROOT)}: missing {req_s}")
            if re.search(r"limits:\n\s+cpu:", at):
                failures.append(f"{ap.relative_to(ROOT)}: FORBIDDEN limits.cpu")

    if shutil.which("helm"):
        for extra in (
            ["--set", "workloadKind=DaemonSet"],
            ["--set", "workloadKind=StatefulSet", "--set", "recorder.enabled=true", "--set", "rtmpIngest.enabled=true"],
        ):
            proc = subprocess.run(
                ["helm", "template", "lunacast", str(chart_dir), *extra],
                capture_output=True,
                text=True,
                check=False,
            )
            if proc.returncode != 0:
                failures.append(f"helm template {' '.join(extra)} failed: {proc.stderr.strip()}")
            elif re.search(r"limits:\n\s+cpu:", proc.stdout):
                failures.append(f"helm template {' '.join(extra)} rendered FORBIDDEN limits.cpu")
            else:
                check_meeting_defaults("helm " + " ".join(extra), proc.stdout, failures)
        return "helm-template"
    return "structural"


def main() -> int:
    valid_flags, valid_envs = extract_supported_contract()
    exported_metrics = extract_exported_metrics()
    failures: list[str] = []
    check_release_versions(failures)
    check_meeting_boundary(failures)

    yaml_files = sorted((DEPLOY_DIR / "k8s").glob("*.yaml"))
    mon_yaml_files = sorted((DEPLOY_DIR / "k8s/monitoring").glob("*.yaml"))
    if len(yaml_files) < 7:
        failures.append(f"Expected >= 7 K8s YAML manifests under deploy/k8s/, found {len(yaml_files)}")

    yaml_mode = check_yaml_syntax(yaml_files + mon_yaml_files, failures)
    check_kustomization(DEPLOY_DIR / "k8s/kustomization.yaml", failures)

    for target in [
        DEPLOY_DIR / "k8s/daemonset.yaml",
        DEPLOY_DIR / "k8s/statefulset.yaml",
        DEPLOY_DIR / "systemd/lunacast.service",
        DEPLOY_DIR / "windows/install-service.ps1",
    ]:
        if not target.is_file():
            failures.append(f"Missing required deploy file: {target.relative_to(ROOT)}")
            continue
        check_cli_flags(target, valid_flags, failures)

    check_env_file(DEPLOY_DIR / "systemd/lunacast.env.example", valid_envs, failures)
    check_k8s_workload(DEPLOY_DIR / "k8s/daemonset.yaml", valid_envs, failures)
    check_k8s_workload(DEPLOY_DIR / "k8s/statefulset.yaml", valid_envs, failures)

    graf_metrics = check_grafana_dashboard(
        DEPLOY_DIR / "grafana/lunacast-overview.json", exported_metrics, failures
    )
    alert_metrics = check_prometheus_rules(
        DEPLOY_DIR / "k8s/monitoring/prometheusrule.yaml", exported_metrics, failures
    )
    if not (DEPLOY_DIR / "k8s/monitoring/servicemonitor.yaml").is_file():
        failures.append("Missing deploy/k8s/monitoring/servicemonitor.yaml")
    helm_mode = check_helm_chart(
        DEPLOY_DIR / "helm/lunacast", valid_flags, valid_envs, exported_metrics, failures
    )

    if failures:
        print("Deploy manifest verification FAILED:", file=sys.stderr)
        for item in failures:
            print(f"  - {item}", file=sys.stderr)
        return 1

    print(
        f"Deploy manifests verified ({len(yaml_files)} K8s + {len(mon_yaml_files)} monitoring YAML [{yaml_mode}] + "
        f"Helm [{helm_mode}] + Grafana [{graf_metrics} metrics] + Alerts [{alert_metrics} metrics] + systemd + windows; "
        f"{len(valid_flags)} CLI flags & {len(valid_envs)} env vars matched against server/config*.mbt)."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
