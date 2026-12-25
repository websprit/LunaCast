#!/usr/bin/env bash
# Runs inside the validation image, including private loopback test servers.
set -euo pipefail
cd "$(dirname "$0")/.."
targets=(. cid webtransport_h3 moqt/wire moqt/session loc msf sframe relay sfu wasm_sdk)
uname -sm
moon version
moon run --deny-warn scripts/check_toolchain.mbtx
lunacast --version
python3 scripts/check_package_boundaries.py
python3 scripts/check_protocol_matrix.py
python3 scripts/check_deploy_manifests.py
make -C bpf selftest CLANG=gcc
moon fmt --check
moon check --target native --deny-warn
moon check --target wasm-gc --deny-warn "${targets[@]}"
./scripts/build_web_wasm.sh
moon test --target native -j 2
LUNACAST_TEST_REDIS=1 moon test --target native server/route_redis_test.mbt
moon test --target wasm-gc "${targets[@]}"
node scripts/test_sframe_webcrypto.mjs
node --test scripts/test_video_reorder.mjs scripts/test_connection_setup.mjs scripts/test_camera_adapt.mjs scripts/test_camera_fec.mjs scripts/test_chrome_quality.mjs
node --test scripts/test_camera_repair.mjs scripts/test_camera_budget.mjs scripts/test_key_shards.mjs scripts/test_key_fec.mjs scripts/test_key_delivery.mjs scripts/test_sliding_fec.mjs
node --test scripts/test_camera_open.mjs scripts/test_camera_rate_guard.mjs
python3 scripts/test_chrome_netem.py
python3 scripts/test_chrome_groups.py
python3 scripts/test_chrome_media.py
python3 scripts/test_chrome_trials.py
python3 scripts/test_summarize_quic_matrix.py
node --check scripts/chrome_group_trace.js
node --check scripts/chrome_uplink.js
./scripts/test_cli_e2e.sh
moon run --deny-warn scripts/test_cli_capture.mbtx
moon run --deny-warn scripts/check_loc_allocations.mbtx
if [[ "${LUNACAST_TEST_QUIC_PLUGINS:-0}" == 1 ]]; then
  cc -I "$HOME/.moon/include" engines/bridge_test.c "$HOME/.moon/lib/runtime/runtime.c" \
    -ldl -lm -o /tmp/lc-bridge-test
  /tmp/lc-bridge-test
  for engine in msquic quiche picoquic; do
    LUNACAST_TEST_QUIC_ENGINE="$engine" ./scripts/test_cli_e2e.sh
  done
fi
./scripts/build_ffi.sh
python3 sdk/python/tests/test_python_sdk.py -v
node --test sdk/ts/test/*.test.mjs
./examples/05_ai_voice_agent_demo.sh --smoke-check
./examples/06_obs_rtmp_to_moq_demo.sh --smoke-check
# Only skip the old external cluster probe. The host validates the live
# worker slots and eBPF attachments separately, in this same namespace.
./scripts/bench_chaos_k8s.sh --skip-k8s
./scripts/bench_phase5_cluster.sh
RUNS=1 ./scripts/bench_phase4_relay.sh
for n in 500 1000; do phase4_relay_bench latency "$n"; done
moon bench --target native server/sfu_schedule_wbtest.mbt
echo VALIDATION_POD_OK
