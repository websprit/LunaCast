# LunaCast Production Deployment Manifests (`deploy/`)

For an invitation-only meeting on a Linux VM, start with the [English](./meeting/README.md) or [Chinese](./meeting/README.zh-CN.md) runbook. It uses native systemd services and Nginx. The sample issuer is a separate process with a private membership database. The SFU holds the Ed25519 public key.

Production deployment templates enforcing the non-negotiable runtime rules from [`docs/architecture.md`](../docs/architecture.md):

1. **Zero-Conntrack UDP Path**: Kubernetes manifests default to `hostNetwork: true` and `dnsPolicy: ClusterFirstWithHostNet` so high-rate QUIC/WebTransport UDP traffic bypasses `iptables`/`IPVS` conntrack bottlenecks.
2. **Zero Linux CFS CPU Throttling**: Containers set `requests.cpu` only — **never `limits.cpu`** — to prevent kernel CFS quota stalls on real-time media pacing.
3. **Zero Plaintext CLI Secrets**: `cmd/lunacast` hard-rejects `--admin-token`, `--cluster-secret`, `--cert-seed`, `--redis-password`, `--auth-jwt-secret`, and `--webhook-secret` on `argv`. All manifests pass secrets exclusively via mounted files (`--*-file=...`) or `LUNACAST_*` environment variables sourced from Kubernetes Secrets / root-owned systemd env files.
4. **Make-Before-Break Graceful Drain**: `SIGTERM` triggers `ClusterDirectory` `Draining` status plus MOQT `GOAWAY` + WebTransport `DRAIN_WEBTRANSPORT_SESSION (0x78ae)` across all workers (`--drain-grace-ms=30000`, `terminationGracePeriodSeconds: 90`).

## Port Matrix

| Port | Protocol | Flag | Purpose |
| --- | --- | --- | --- |
| `4433` (or `443`) | UDP | `--listen` | Public client ingress (Raw QUIC `moqt-23` + WebTransport HTTP/3 `h3`) |
| `443` | TCP | Nginx | HTTPS meeting, exact API routes and WSS |
| `8443` | TCP | `--ws-listen` | Loopback browser upstream for `/ws` and `/certificate.sha256` only |
| `4434` | UDP | `--mesh-listen` | Private inter-node L3 Raw QUIC mTLS 1.3 cascade |
| `8080` | TCP | `--admin-http` | Loopback/private `/healthz`, `/readyz`, `/livez`, `/metrics`, `POST /drain`, `/rooms/*`, `/certificate.sha256` (pass `--enable-debug-http=false` in production to disable `/announced` & `/fetch`) |
| `7946` | UDP | `--gossip-listen` | Optional authenticated UDP gossip (`--cluster=gossip`) |

> For the end-to-end video meeting deployment walkthrough (Docker, Kubernetes, `systemd`, and frontend integration), see [`docs/meeting-guide.md`](../docs/meeting-guide.md) / [`docs/meeting-guide.zh-CN.md`](../docs/meeting-guide.zh-CN.md).

## Directory Layout

- [`helm/lunacast/`](./helm/lunacast/) — Production Helm Chart (`Chart.yaml`, `values.yaml`, 11 templates) supporting `DaemonSet` / `StatefulSet`, `--server-mode=sfu|relay`, 3-tier `--cascade-reannounce` tree routing, `ServiceMonitor` / `PrometheusRule`, and optional `lunacast-recorder` & `lunacast-rtmp-ingest` Deployments.
- [`grafana/`](./grafana/) — Ready-to-import Grafana Dashboard (`lunacast-overview.json`) covering all 26 Prometheus metrics from `server/metrics.mbt` (node health, throughput & P50/P95/P99 latency histograms, PeerPacer drops & cache hit ratio, L2/L3 cascade traffic, route leases, directory write failures and SFU tick duration and overruns).
- [`k8s/`](./k8s/) — Raw Kustomize manifests (`Namespace`, headless `Service`, `DaemonSet`, anti-affinity `StatefulSet`, `PodDisruptionBudget`, `ServiceAccount`, `ConfigMap`, `Secret` template, `kustomization.yaml`) plus [`k8s/monitoring/`](./k8s/monitoring/) (`ServiceMonitor` with Bearer Secret auth + `PrometheusRule` alerts).
- [`systemd/`](./systemd/) — Bare-metal / VM systemd unit (`lunacast.service`), environment file template (`lunacast.env.example`), and Linux kernel UDP tuning (`99-lunacast-udp.conf`).
- [`windows/`](./windows/) — Windows Server deployment templates (`--dispatch=pure`, IOCP + native pure-MoonBit WSS/RTMPS TLS).

## Validation & Helm Usage

Build the server, recorder and RTMP gateway with the [local image and Helm instructions](../docs/build-and-interop.md). The example renders all three repository overrides and does not assume anonymous registry access.

The optional cluster templates default to a single StatefulSet replica and no mesh. Prepare the existing `lunacast-state` claim with a nonempty, initialized `revocations.log` writable by UID 10001. Supply the separate `lunacast-metrics` Secret. Only enable ServiceMonitor with a private read-only HTTPS collector. The DaemonSet requires one explicitly labelled node. A multi-node deployment needs coordinated authorization, distinct per-node journal volumes and private mesh addresses. The single-node issuer is deployed separately.

Run the machine-checked manifest, Helm template, Grafana metric & PrometheusRule verifier before deploying:

```bash
python3 scripts/check_deploy_manifests.py
helm lint deploy/helm/lunacast
helm template lunacast deploy/helm/lunacast --set workloadKind=DaemonSet
```
