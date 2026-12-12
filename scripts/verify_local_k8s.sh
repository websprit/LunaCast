#!/usr/bin/env bash
# Local OrbStack integration tests. Requires Docker, kubectl, Helm, host MoonBit,
# Google Chrome, Python 3 and openssl. Resources are scoped to a new namespace.
set -euo pipefail
cd "$(dirname "$0")/.."
image="${TEST_IMAGE:-lunacast-validation:local}"
out="${RESULTS_DIR:-$(mktemp -d)}"
mkdir -p "$out"
echo "Results: $out"
kube=(kubectl --context orbstack)
"${kube[@]}" get node orbstack -o name
if [[ "${SKIP_BUILD:-0}" != 1 ]]; then
  docker --context orbstack build --target validation -t "$image" .
fi
docker --context orbstack image inspect "$image" --format '{{.Id}}'
for dependency in redis:7-alpine bitnamilegacy/etcd:3.5.13 quay.io/prometheus/prometheus:v3.11.2; do
  if ! docker --context orbstack image inspect "$dependency" >/dev/null 2>&1; then
    docker --context orbstack pull "$dependency"
  fi
done
moon build --release --target native cmd/lunacast bench/udp_netem_proxy
./scripts/build_web_wasm.sh
helm lint deploy/helm/lunacast
ns="lunacast-verify-$(python3 -c 'import secrets;print(secrets.token_hex(5))')"
"${kube[@]}" create namespace "$ns"
cleanup() {
  kubectl --context orbstack delete namespace "$ns" --wait=false --ignore-not-found
}
trap cleanup EXIT
kube+=(-n "$ns")
for kind in DaemonSet StatefulSet; do
  helm template verify deploy/helm/lunacast --namespace "$ns" \
    --set "workloadKind=$kind" --set recorder.enabled=true --set rtmpIngest.enabled=true \
    | "${kube[@]}" create --dry-run=server -f -
done

python3 scripts/test_helm_local_k8s.py --namespace "$ns" --image "$image" | tee "$out/helm.log"

# Never mount the node network, Docker socket, source tree or service account.
"${kube[@]}" run checks --image="$image" --image-pull-policy=Never --restart=Never \
  --overrides='{"spec":{"automountServiceAccountToken":false,"terminationGracePeriodSeconds":2}}' \
  --command -- sleep infinity
"${kube[@]}" wait --for=condition=Ready pod/checks --timeout=90s
pod_exec() {
  "${kube[@]}" exec checks -- "$@"
}
pod_exec bash scripts/test_validation_pod.sh 2>&1 | tee "$out/pod.log"
python3 scripts/test_k8s_route_leases.py --context orbstack --namespace "$ns" --image "$image" \
  --workers 4 --gossip | tee "$out/routes.log"
python3 scripts/test_etcd_k8s.py --namespace "$ns" --image "$image" | tee "$out/etcd.log"
python3 scripts/bench_worker_scale_k8s.py --namespace "$ns" --image "$image" | tee "$out/workers.log"
python3 scripts/bench_chrome_k8s.py --namespace "$ns" --image "$image" | tee "$out/chrome.log"
python3 scripts/bench_chrome_k8s.py --namespace "$ns" --image "$image" \
  --quic-cc bbr --profile loss5_rtt60_reord2 | tee "$out/chrome-bbr.log"

if [[ -n "${IMQUIC_EXAMPLES_DIR:-}" ]] || command -v imquic-moq-interop-test >/dev/null; then
  for count in 1 4; do
    pod="imquic-$count"
    "${kube[@]}" run "$pod" --image="$image" --image-pull-policy=Never --restart=Never \
      --overrides='{"spec":{"automountServiceAccountToken":false,"terminationGracePeriodSeconds":2}}' \
      --command -- sh -ec '
        export LUNACAST_CLUSTER_SECRET="$(openssl rand -hex 32)"
        export LUNACAST_CERT_SEED="$(openssl rand -hex 32)"
        export LUNACAST_ADMIN_TOKEN="$(openssl rand -hex 32)"
        exec lunacast --role=standalone --workers="$1" --dispatch=pure \
          --allow-unauthenticated=true --listen=0.0.0.0:4433 \
          --admin-http=127.0.0.1:8080 --drain-grace-ms=200
      ' sh "$count"
    "${kube[@]}" wait --for=condition=Ready "pod/$pod" --timeout=90s
    "${kube[@]}" exec "$pod" -- curl --retry 10 --retry-connrefused --retry-delay 1 \
      -fsS http://127.0.0.1:8080/healthz >/dev/null
  done
  IMQUIC_SINGLE_HOST="$("${kube[@]}" get pod imquic-1 -o jsonpath='{.status.podIP}')" \
  IMQUIC_MULTI_HOST="$("${kube[@]}" get pod imquic-4 -o jsonpath='{.status.podIP}')" \
    ./scripts/interop_phase5_imquic.sh 2>&1 | tee "$out/imquic.log"
else
  echo "imquic skipped. Set IMQUIC_EXAMPLES_DIR to include independent interop tests."
fi

# Keep incomplete measurements and fail at the end if any setup or authentication failed.
status=0
# Require sustained output in each direction. Keep running the other
# profiles and native tests if one encrypted call stalls.
for loss in 8 10; do
  python3 scripts/bench_chrome_k8s.py --namespace "$ns" --image "$image" \
    --quic-cc bbr --profile "loss${loss}_rtt60_reord2" --sample-seconds 15 --require-output \
    2>&1 | tee "$out/chrome-bbr-loss$loss.log" || status=1
done
# Use the same impairment profile as the BBR Chrome call. Keep the full
# latency distribution comparable by requiring delivery of every object.
pod_exec env SKIP_BUILD=1 NETEM_CC=bbr PROFILE=loss5_rtt60_reord2 NETEM_FRAMES=500 \
  SUBS=1 MBPS=10 SFRAME=0 REQUIRE_FULL_DELIVERY=1 OUT_JSON=/tmp/bbr.json \
  ./scripts/bench_netem_matrix.sh 2>&1 | tee "$out/bbr.log" || status=1
pod_exec cat /tmp/bbr.json > "$out/bbr.json" || status=1
# Exercise the long idle-to-media recovery and the endpoint's fair send
# loop separately, so a busy fan-out does not skew the long-flow sample.
pod_exec env SKIP_BUILD=1 NETEM_CC=bbr PROFILE=loss5_rtt60_reord2 NETEM_FRAMES=1000 \
  SEED=20261211 SUBS=1 MBPS=10 SFRAME=0 REQUIRE_FULL_DELIVERY=1 OUT_JSON=/tmp/bbr-long.json \
  ./scripts/bench_netem_matrix.sh 2>&1 | tee "$out/bbr-long.log" || status=1
pod_exec cat /tmp/bbr-long.json > "$out/bbr-long.json" || status=1
pod_exec env SKIP_BUILD=1 NETEM_CC=bbr PROFILE=loss5_rtt60_reord2 NETEM_FRAMES=20 \
  SEED=20261209 SUBS=100 MBPS=10 REQUIRE_FULL_DELIVERY=1 OUT_JSON=/tmp/bbr-fanout.json \
  ./scripts/bench_netem_matrix.sh 2>&1 | tee "$out/bbr-fanout.log" || status=1
pod_exec cat /tmp/bbr-fanout.json > "$out/bbr-fanout.json" || status=1
# Include setup and recovery from a cold start, then span multiple BBR
# minimum-RTT refresh periods. Each run starts fresh workers and proxies.
for seed in 20261210 20261211 20261213; do
  label="bbr-sframe-$seed"
  pod_exec env SKIP_BUILD=1 NETEM_CC=bbr PROFILE=loss5_rtt60_reord2 NETEM_FRAMES=3000 \
    SEED="$seed" SUBS=100 MBPS=10 SFRAME=1 NETEM_SHARDS=5 NETEM_SPLIT_RELAY=1 \
    REQUIRE_SUBSECOND="${FANOUT_REQUIRE_SUBSECOND:-0}" NETEM_REPORT_DIR="/tmp/$label" \
    OUT_JSON="/tmp/$label.json" ./scripts/bench_netem_matrix.sh 2>&1 \
    | tee "$out/$label.log" || status=1
  pod_exec cat "/tmp/$label.json" > "$out/$label.json" || status=1
  pod_exec tar -czf - -C /tmp "$label" > "$out/$label.tar.gz" || status=1
done
# Keep five subscriber-side relay workers. Split decryption across ten
# receiver processes so socket overruns are visible independently of BBR.
for loss in 8 10; do
  for seed in 20261210 20261230; do
    label="bbr-sframe-loss$loss-$seed"
    pod_exec env SKIP_BUILD=1 NETEM_CC=bbr PROFILE="loss${loss}_rtt60_reord2" NETEM_FRAMES=3000 \
      SEED="$seed" SUBS=100 MBPS=10 SFRAME=1 NETEM_SHARDS=10 NETEM_SPLIT_RELAY=1 \
      NETEM_RECEIVERS_PER_RELAY=2 REQUIRE_SUBSECOND="${FANOUT_REQUIRE_SUBSECOND:-1}" \
      NETEM_REPORT_DIR="/tmp/$label" OUT_JSON="/tmp/$label.json" \
      ./scripts/bench_netem_matrix.sh 2>&1 | tee "$out/$label.log" || status=1
    pod_exec cat "/tmp/$label.json" > "$out/$label.json" || status=1
    pod_exec tar -czf - -C /tmp "$label" > "$out/$label.tar.gz" || status=1
  done
done
for mode in sweep matrix; do
  sweep=0
  if [[ "$mode" == sweep ]]; then sweep=1; fi
  pod_exec env SKIP_BUILD=1 SWEEP="$sweep" OUT_JSON="/tmp/$mode.json" \
    ./scripts/bench_netem_matrix.sh 2>&1 | tee "$out/$mode.log" || status=1
  pod_exec cat "/tmp/$mode.json" > "$out/$mode.json" || status=1
done
exit "$status"
