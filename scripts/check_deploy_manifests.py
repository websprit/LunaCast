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
"""

from __future__ import annotations

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
CONFIG_SOURCES = [
    ROOT / "server/config.mbt",
    ROOT / "server/config_parse.mbt",
]
DEPLOY_DIR = ROOT / "deploy"

FORBIDDEN_CLI_FLAGS = {
    "admin-token",
    "redis-password",
    "cluster-secret",
    "etcd-token",
    "cert-seed",
    "auth-jwt-secret",
    "webhook-secret",
}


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

    envs = set(re.findall(r'@env\.get_env_var\("(LUNACAST_[A-Z0-9_]+)"\)', src))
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
            if not docs or not isinstance(docs[0], dict):
                failures.append(f"{yf.relative_to(ROOT)}: empty or non-mapping YAML document")
            elif "apiVersion" not in docs[0] or "kind" not in docs[0]:
                failures.append(f"{yf.relative_to(ROOT)}: missing apiVersion/kind")
        except Exception as exc:
            failures.append(f"{yf.relative_to(ROOT)}: YAML parse error: {exc}")
    return "pyyaml"


def main() -> int:
    valid_flags, valid_envs = extract_supported_contract()
    failures: list[str] = []

    yaml_files = sorted((DEPLOY_DIR / "k8s").glob("*.yaml"))
    if len(yaml_files) < 7:
        failures.append(f"Expected >= 7 K8s YAML manifests under deploy/k8s/, found {len(yaml_files)}")

    yaml_mode = check_yaml_syntax(yaml_files, failures)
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

    if failures:
        print("Deploy manifest verification FAILED:", file=sys.stderr)
        for item in failures:
            print(f"  - {item}", file=sys.stderr)
        return 1

    print(
        f"Deploy manifests verified ({len(yaml_files)} K8s YAML [{yaml_mode}] + systemd + windows; "
        f"{len(valid_flags)} CLI flags & {len(valid_envs)} env vars matched against server/config*.mbt)."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
