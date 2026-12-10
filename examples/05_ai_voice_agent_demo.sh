#!/usr/bin/env bash
# LunaCast Example 05: Realtime Voice & Multimodal AI Agent Demo
# - Builds `cmd/lunacast`, `cmd/lunacast-cli`, and `liblunacast_core` (`ffi/`)
# - In `--smoke-check` mode: runs an automated end-to-end verification of HMAC-signed
#   `agent.dispatch` webhooks, Python `AgentSession`, streaming 48kHz TTS Subgroup audio,
#   MSF `eventtimeline` transcripts, and `<20ms` Barge-In QUIC `RESET_STREAM(CANCELLED=0x0)`.
# - Without `--smoke-check`: connects `examples/ai_agent_echo.py` to a target room.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

moon build --target native --release cmd/lunacast cmd/lunacast-cli

if [ "${1:-}" = "--smoke-check" ]; then
  exec python3 "$ROOT_DIR/examples/ai_agent_echo.py" --smoke-check
fi

exec python3 "$ROOT_DIR/examples/ai_agent_echo.py" "$@"
