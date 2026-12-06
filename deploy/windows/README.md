# Windows Server Deployment Templates (`deploy/windows/` — Post-MVP Extension Slot)

> [!NOTE]
> Per [`docs/architecture.md`](../../docs/architecture.md#L197-L205), **Linux and macOS are the verified primary targets** for v0.1.0. Windows Server (`moonc native` + MSVC / IOCP) is preserved as a clean post-MVP extension slot.

## Architectural Notes for Windows

- **Pure MoonBit Multi-Core Dispatch (`--dispatch=pure`)**: Windows uses the exact same pure-MoonBit user-space `cid_router` and `127.0.0.1` Loopback TCP 32-byte L2 cascade as Linux and macOS (zero C/eBPF build dependencies).
- **Secret Hygiene**: `lunacast.exe` enforces the same strict ban on plaintext CLI secret flags (`--admin-token`, `--cluster-secret`, `--cert-seed`, `--redis-password`). Store secrets in ACL-restricted files (`icacls`) referenced via `--*-file=...` or machine-scoped environment variables (`LUNACAST_*`).
- **Service Registration**: See [`install-service.ps1`](./install-service.ps1) for a template using `sc.exe` / NSSM once a Windows native binary is built and validated in CI.
