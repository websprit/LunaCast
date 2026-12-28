# Windows Server deployment templates

> [!NOTE]
> Windows (`windows-amd64`, MoonBit Native + MSVC + IOCP) and Linux run in CI on every push and pull request to `main`. [macOS verification](../../.github/workflows/macos.yml) runs on demand. Windows coverage includes native QUIC/WebTransport, pure-MoonBit TLS 1.3/1.2 WSS & RTMPS, multi-worker `--dispatch=pure` clustering, `SIGBREAK` graceful drain, and C ABI FFI (`liblunacast_core.lib` / `lunacast_core.dll`).

## Architectural Notes for Windows

- **Pure MoonBit Multi-Core Dispatch (`--dispatch=pure`)**: Windows uses the exact same pure-MoonBit user-space `cid_router` and `127.0.0.1` Loopback TCP 32-byte L2 cascade as Linux and macOS (zero C/eBPF build dependencies).
- **Native Pure-MoonBit TLS 1.3/1.2 (`WSS` & `RTMPS`)**: Both `--ws-listen` + `--tls-cert-file`/`--tls-key-file` (WSS) and `lunacast-rtmp-ingest.exe` (RTMPS) terminate TLS directly using `moontls` (`driver/tls_server.mbt`) with zero OpenSSL runtime dependency.
- **Graceful Shutdown (`SIGBREAK` / `SIGINT`)**: All four Windows binaries (`lunacast.exe`, `lunacast-cli.exe`, `lunacast-recorder.exe`, `lunacast-rtmp-ingest.exe`) register `SIGINT` (`CTRL_C_EVENT`) and `SIGBREAK` (`CTRL_BREAK_EVENT`) for cooperative MOQT `GOAWAY` + WebTransport `DRAIN` shutdown and multi-worker supervisor drain.
- **Secret Hygiene**: `lunacast.exe` enforces the same strict ban on plaintext CLI secret flags (`--admin-token`, `--cluster-secret`, `--cert-seed`, `--redis-password`, `--auth-jwt-secret`, `--webhook-secret`). Store secrets in ACL-restricted files (`icacls`) referenced via `--*-file=...` or machine-scoped environment variables (`LUNACAST_*`).
- **Service Registration**: [`install-service.ps1`](./install-service.ps1) provides a `sc.exe create` template; because `lunacast.exe` is a console executable (without Windows SCM `StartServiceCtrlDispatcher` integration), wrap it with **NSSM** or **WinSW** (which deliver `CTRL_BREAK_EVENT` on service stop) when running as a production Windows Service.
