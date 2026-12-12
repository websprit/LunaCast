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
for mode in sweep matrix; do
  sweep=0
  if [[ "$mode" == sweep ]]; then sweep=1; fi
  pod_exec env SKIP_BUILD=1 SWEEP="$sweep" OUT_JSON="/tmp/$mode.json" \
    ./scripts/bench_netem_matrix.sh 2>&1 | tee "$out/$mode.log" || status=1
  pod_exec cat "/tmp/$mode.json" > "$out/$mode.json" || status=1
done
exit "$status"
