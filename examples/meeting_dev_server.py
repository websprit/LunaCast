#!/usr/bin/env python3
"""Local & LAN development host, pluggable HTTPS server, WS proxy & JWT issuer for LunaCast Meeting.

Supports:
1. Loopback (`127.0.0.1` / `::1`) and multi-machine LAN (`0.0.0.0` / `<LAN_IP>`) testing.
2. Three-tier TLS / HTTPS (`--tls-mode=auto|https|http`):
   - External certificates via `--tls-cert` & `--tls-key` (compatible with Let's Encrypt `dns-01`
     split-horizon LAN domain certs and Let's Encrypt `shortlived` 160h public-IP certs), with
     zero-downtime automatic hot-reload on file `mtime` change.
   - Local CA via `mkcert` (when `mkcert -CAROOT` is already installed on the host).
   - Automatic `openssl` ECDSA P-256 self-signed fallback covering `127.0.0.1`, `::1`, `localhost`,
     detected LAN IPv4, and any `--public-host` SANs.
3. Same-origin `/certificate.sha256`, `/api/config`, `/api/token`, and bidirectional `/ws`
   WebSocket `QMUX-v1` reverse proxy to loopback `admin-http` (`127.0.0.1:8080`), eliminating
   HTTPS Mixed Content while keeping LunaCast's admin port strictly bound to `127.0.0.1`.

SECURITY NOTE:
- Development/testing helper only. Production apps must issue LunaCast JWTs from their own
  authenticated user/session backend.
"""

from __future__ import annotations

import argparse
import base64
import functools
import hashlib
import hmac
import http.server
import ipaddress
import json
import os
import pathlib
import re
import secrets
import selectors
import shutil
import socket
import socketserver
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import urllib.request
from typing import BinaryIO

IDENT_RE = re.compile(r"^[A-Za-z0-9_-]{1,32}$")
HEX64_RE = re.compile(r"^[0-9a-fA-F]{64}$")
DNS_HOST_RE = re.compile(r"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*$")
MAX_BODY_BYTES = 4096
MAX_WS_HANDSHAKE_BYTES = 8192
MAX_CONCURRENT_CONNS = 128
MAX_CONCURRENT_WS = 128
WS_IDLE_TIMEOUT_SEC = 120.0
AUTO_SELF_SIGNED_RENEW_SEC = 5 * 86400.0
TOKEN_MINT_SEMAPHORE = threading.BoundedSemaphore(4)
WS_CONN_SEMAPHORE = threading.BoundedSemaphore(MAX_CONCURRENT_WS)
_RATE_LIMIT_LOCK = threading.Lock()
_MAX_RATE_LIMIT_IPS = 10_000
_ACCESS_CODE_FAILS: dict[str, list[float]] = {}
_TOKEN_REQ_TIMESTAMPS: dict[str, list[float]] = {}


class ParticipantIdentityLedger:
    """Binds per-tab HMAC `identityToken` handles to `(room, uid)` with persistent monotonic `gen`."""

    def __init__(self, state_path: pathlib.Path | None = None) -> None:
        self._lock = threading.Lock()
        self._state_path = state_path
        self._hmac_key = secrets.token_bytes(32)
        self._next_global_gen = 1
        self._rooms: dict[str, dict[str, dict[str, object]]] = {}
        self._load()

    def _load(self) -> None:
        if not self._state_path or not self._state_path.is_file():
            return
        try:
            raw = json.loads(self._state_path.read_text(encoding="utf-8"))
            if isinstance(raw, dict):
                key_hex = str(raw.get("hmac_key_hex") or "")
                if len(key_hex) == 64:
                    self._hmac_key = bytes.fromhex(key_hex)
                self._next_global_gen = max(1, int(raw.get("next_global_gen", 1)))
                rooms = raw.get("rooms")
                if isinstance(rooms, dict):
                    self._rooms = rooms
        except (OSError, ValueError, TypeError, json.JSONDecodeError):
            pass

    def _save_locked(self) -> None:
        if not self._state_path:
            return
        try:
            payload = {
                "hmac_key_hex": self._hmac_key.hex(),
                "next_global_gen": self._next_global_gen,
                "rooms": self._rooms,
            }
            tmp = self._state_path.with_suffix(".tmp")
            fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as fp:
                json.dump(payload, fp, separators=(",", ":"))
            os.replace(tmp, self._state_path)
        except OSError:
            pass

    def _sign_cid(self, cid: str) -> str:
        mac = hmac.new(self._hmac_key, cid.encode("ascii"), hashlib.sha256).hexdigest()[:32]
        return f"{cid}.{mac}"

    def _verify_token(self, tok: str) -> str | None:
        if not tok or "." not in tok:
            return None
        cid, mac = tok.split(".", 1)
        if not cid or len(cid) > 64 or not IDENT_RE.match(cid):
            return None
        expected = hmac.new(self._hmac_key, cid.encode("ascii"), hashlib.sha256).hexdigest()[:32]
        return cid if hmac.compare_digest(mac, expected) else None

    def resolve_or_bind(
        self, room: str, requested_uid: str, raw_identity_token: str
    ) -> tuple[str, int, str] | None:
        """Return `(effective_uid, authorized_gen, signed_identity_token)` or `None` on UID impersonation."""
        cid = self._verify_token(raw_identity_token)
        if not cid:
            cid = "c_" + secrets.token_hex(12)
        with self._lock:
            rstate = self._rooms.setdefault(
                room, {"uid_to_cid": {}, "cid_to_uid": {}, "uid_gen": {}}
            )
            uid_to_cid = rstate["uid_to_cid"]
            cid_to_uid = rstate["cid_to_uid"]
            uid_gen = rstate["uid_gen"]

            # 1. If this client session already bound a UID in `room`, lock it so kicked users
            #    cannot evade revocation by typing a different nickname in the same session!
            bound = cid_to_uid.get(cid)
            if isinstance(bound, str) and bound:
                eff_uid = bound
            else:
                owner = uid_to_cid.get(requested_uid)
                if isinstance(owner, str) and owner != cid:
                    return None
                eff_uid = requested_uid
                uid_to_cid[eff_uid] = cid
                cid_to_uid[cid] = eff_uid

            gen_val = uid_gen.get(eff_uid)
            if not isinstance(gen_val, int) or gen_val < 1:
                gen_val = self._next_global_gen
                self._next_global_gen += 1
                uid_gen[eff_uid] = gen_val
            self._save_locked()
            return eff_uid, gen_val, self._sign_cid(cid)


_IDENTITY_LEDGER = ParticipantIdentityLedger()


def _prune_rate_map(table: dict[str, list[float]], now_m: float, window_sec: float) -> None:
    stale = [ip for ip, ts in table.items() if not ts or now_m - ts[-1] >= window_sec]
    for ip in stale:
        table.pop(ip, None)
    while len(table) > _MAX_RATE_LIMIT_IPS:
        oldest_ip = next(iter(table))
        table.pop(oldest_ip, None)


FAKE_IP_NET = ipaddress.ip_network("198.18.0.0/15")
SKIP_IF_PREFIXES = (
    "lo",
    "utun",
    "tun",
    "tap",
    "docker",
    "podman",
    "cni",
    "flannel",
    "cali",
    "cilium",
    "veth",
    "br-",
    "virbr",
    "lxcbr",
    "lxdbr",
    "bridge",
    "vmnet",
    "vboxnet",
    "awdl",
    "llw",
    "gif",
    "stf",
    "anpi",
    "wg",
    "zt",
    "tailscale",
)


def _is_usable_lan_ipv4(ip_str: str) -> bool:
    try:
        ip = ipaddress.ip_address(ip_str)
    except ValueError:
        return False
    return (
        isinstance(ip, ipaddress.IPv4Address)
        and ip.is_private
        and not ip.is_loopback
        and not ip.is_link_local
        and ip not in FAKE_IP_NET
    )


def detect_lan_ipv4s() -> list[str]:
    """Discover physical LAN IPv4 addresses while filtering out TUN/Fake-IP (`198.18.0.0/15`) & bridges."""
    ranked: list[tuple[int, str]] = []
    seen: set[str] = set()

    # 1. Linux `ip -4 -o addr show up`
    ip_bin = shutil.which("ip")
    if ip_bin:
        try:
            proc = subprocess.run(
                [ip_bin, "-4", "-o", "addr", "show", "up"],
                capture_output=True,
                text=True,
                timeout=2,
                check=False,
            )
            for line in proc.stdout.splitlines():
                parts = line.split()
                if len(parts) >= 4:
                    ifname = parts[1].rstrip(":")
                    if ifname.startswith(SKIP_IF_PREFIXES):
                        continue
                    ip_s = parts[3].split("/", 1)[0]
                    if _is_usable_lan_ipv4(ip_s) and ip_s not in seen:
                        seen.add(ip_s)
                        prio = 0 if ifname.startswith(("en", "eth", "wlan", "wl")) else 1
                        ranked.append((prio, ip_s))
        except (OSError, subprocess.SubprocessError):
            pass

    # 2. macOS / BSD `ifconfig` (only UP & non-inactive physical interfaces)
    ifconfig_bin = shutil.which("ifconfig")
    if ifconfig_bin:
        try:
            proc = subprocess.run(
                [ifconfig_bin],
                capture_output=True,
                text=True,
                timeout=2,
                check=False,
            )
            blocks: list[tuple[str, bool, list[str]]] = []
            cur_name = ""
            cur_up = False
            cur_lines: list[str] = []
            for line in proc.stdout.splitlines():
                m_if = re.match(r"^([A-Za-z0-9_.-]+):\s*flags=\d+<([^>]*)>", line)
                if m_if:
                    if cur_name:
                        blocks.append((cur_name, cur_up, cur_lines))
                    cur_name = m_if.group(1)
                    flags_tokens = m_if.group(2).split(",")
                    cur_up = "UP" in flags_tokens
                    cur_lines = []
                elif cur_name:
                    cur_lines.append(line)
            if cur_name:
                blocks.append((cur_name, cur_up, cur_lines))

            for ifname, is_up, b_lines in blocks:
                if not is_up or ifname.startswith(SKIP_IF_PREFIXES):
                    continue
                if any("status: inactive" in bl for bl in b_lines):
                    continue
                for bl in b_lines:
                    for m_ip in re.finditer(r"\binet\s+(\d+\.\d+\.\d+\.\d+)\b", bl):
                        ip_s = m_ip.group(1)
                        if _is_usable_lan_ipv4(ip_s) and ip_s not in seen:
                            seen.add(ip_s)
                            prio = 0 if ifname.startswith(("en", "eth", "wlan", "wl")) else 1
                            ranked.append((prio, ip_s))
        except (OSError, subprocess.SubprocessError):
            pass

    # 3. Fallback UDP route probe targeting RFC 1918 gateway (avoids TUN Fake-IP default routes).
    for probe_dst in ("192.168.1.1", "10.0.0.1", "172.16.0.1"):
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            sock.connect((probe_dst, 80))
            ip_s = sock.getsockname()[0]
            if _is_usable_lan_ipv4(ip_s) and ip_s not in seen:
                seen.add(ip_s)
                ranked.append((2, ip_s))
        except OSError:
            pass
        finally:
            sock.close()

    ranked.sort(key=lambda x: x[0])
    return [ip_s for _, ip_s in ranked]


def detect_lan_ipv4() -> str | None:
    ips = detect_lan_ipv4s()
    return ips[0] if ips else None


def is_loopback_host(host: str) -> bool:
    h = host.strip().strip("[]").lower()
    if h == "localhost":
        return True
    try:
        return ipaddress.ip_address(h).is_loopback
    except ValueError:
        return False


def normalize_host_token(raw: str) -> str:
    """Normalize IPv6 literals to compressed RFC 5952 form (without brackets) and lowercase DNS."""
    clean = raw.strip().strip("[]").lower()
    if not clean:
        return ""
    try:
        ip_obj = ipaddress.ip_address(clean)
        return ip_obj.compressed
    except ValueError:
        return clean


def sanitize_public_host_entry(raw: str) -> str:
    """Strip accidental scheme/port from a `--public-host` item and validate strict DNS or IP syntax."""
    s = raw.strip()
    if not s:
        return ""
    if "://" in s:
        parsed = urllib.parse.urlparse(s)
        s = parsed.hostname or ""
    else:
        name, _port = split_host_header(s)
        if name:
            s = name
        else:
            s = s.strip("[]").lower()
    norm = normalize_host_token(s)
    if not norm:
        return ""
    try:
        ipaddress.ip_address(norm)
        return norm
    except ValueError:
        pass
    if len(norm) <= 253 and DNS_HOST_RE.match(norm):
        return norm
    raise ValueError(f"invalid --public-host entry: {raw!r}")


def format_url_host(host: str) -> str:
    clean = normalize_host_token(host)
    try:
        ip_obj = ipaddress.ip_address(clean)
        if isinstance(ip_obj, ipaddress.IPv6Address):
            return f"[{ip_obj.compressed}]"
        return ip_obj.compressed
    except ValueError:
        return clean


def split_host_header(raw_host: str) -> tuple[str, int | None]:
    h = raw_host.strip()
    if not h:
        return "", None
    if h.startswith("["):
        end = h.find("]")
        if end < 0:
            return "", None
        addr = normalize_host_token(h[1:end])
        rest = h[end + 1 :]
        if not rest:
            return addr, None
        if rest.startswith(":") and rest[1:].isdigit():
            return addr, int(rest[1:])
        return "", None
    if ":" in h:
        name, port_s = h.rsplit(":", 1)
        if ":" not in name and port_s.isdigit():
            return normalize_host_token(name), int(port_s)
        return "", None
    return normalize_host_token(h), None


def _ensure_private_key_mode0600(key_file: pathlib.Path, precreate: bool = True) -> None:
    if precreate and not key_file.exists():
        fd = os.open(str(key_file), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        os.close(fd)
    if key_file.exists():
        os.chmod(key_file, 0o600)


def try_generate_mkcert(cert_file: pathlib.Path, key_file: pathlib.Path, sans: list[str]) -> bool:
    mkcert_bin = shutil.which("mkcert")
    if not mkcert_bin:
        return False
    clean_sans = [normalize_host_token(s) for s in sans if normalize_host_token(s)]
    if not clean_sans:
        return False
    try:
        caroot_proc = subprocess.run(
            [mkcert_bin, "-CAROOT"],
            capture_output=True,
            text=True,
            timeout=3,
            check=False,
        )
        if caroot_proc.returncode != 0:
            return False
        caroot = pathlib.Path(caroot_proc.stdout.strip())
        if not (caroot / "rootCA.pem").is_file():
            return False
        _ensure_private_key_mode0600(key_file, precreate=True)
        gen = subprocess.run(
            [
                mkcert_bin,
                "-cert-file",
                str(cert_file),
                "-key-file",
                str(key_file),
                "--",
                *clean_sans,
            ],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        if gen.returncode == 0 and cert_file.is_file() and key_file.is_file():
            _ensure_private_key_mode0600(key_file, precreate=False)
            return True
        return False
    except (OSError, subprocess.SubprocessError):
        return False


def generate_openssl_self_signed(
    cert_file: pathlib.Path, key_file: pathlib.Path, sans: list[str]
) -> None:
    openssl_bin = shutil.which("openssl")
    if not openssl_bin:
        raise RuntimeError("openssl binary not found to generate self-signed HTTPS certificate")
    san_entries: list[str] = []
    for item in sans:
        clean = normalize_host_token(item)
        if not clean:
            continue
        try:
            ip_obj = ipaddress.ip_address(clean)
            entry = f"IP:{ip_obj.compressed}"
        except ValueError:
            if DNS_HOST_RE.match(clean):
                entry = f"DNS:{clean}"
            else:
                continue
        if entry not in san_entries:
            san_entries.append(entry)
    if not san_entries:
        san_entries.append("DNS:localhost")
    san_ext = "subjectAltName=" + ",".join(san_entries)
    cn_cand = normalize_host_token(sans[0]) if sans else "localhost"
    cn = cn_cand[:60] if re.match(r"^[A-Za-z0-9._:-]+$", cn_cand) else "localhost"
    _ensure_private_key_mode0600(key_file, precreate=True)
    proc = subprocess.run(
        [
            openssl_bin,
            "req",
            "-x509",
            "-newkey",
            "ec",
            "-pkeyopt",
            "ec_paramgen_curve:prime256v1",
            "-sha256",
            "-days",
            "10",
            "-nodes",
            "-keyout",
            str(key_file),
            "-out",
            str(cert_file),
            "-subj",
            f"/CN={cn}",
            "-addext",
            san_ext,
        ],
        capture_output=True,
        text=True,
        timeout=10,
        check=False,
    )
    if proc.returncode != 0 or not cert_file.is_file() or not key_file.is_file():
        raise RuntimeError(f"openssl certificate generation failed: {proc.stderr.strip()}")
    _ensure_private_key_mode0600(key_file, precreate=False)


class HotReloadTlsManager:
    """Thread-safe TLS server context supporting Let's Encrypt symlink hot-reload & auto-renewal."""

    def __init__(
        self,
        cert_path: pathlib.Path,
        key_path: pathlib.Path,
        label: str,
        auto_renew_sans: list[str] | None = None,
    ) -> None:
        # IMPORTANT: Do NOT `.resolve()` symlinks — Certbot's `/etc/letsencrypt/live/<name>/fullchain.pem`
        # renews by atomically retargeting the symlink to `archive/<name>/fullchainN.pem`!
        self.cert_path = pathlib.Path(os.path.abspath(str(cert_path)))
        self.key_path = pathlib.Path(os.path.abspath(str(key_path)))
        self.label = label
        self._auto_renew_sans = list(auto_renew_sans) if auto_renew_sans else None
        self._last_generated_mono = time.monotonic()
        self._lock = threading.Lock()
        self._stat_sig: tuple[int, ...] = ()
        self._active_ctx = self._build_context()
        self._stat_sig = self._read_stat_sig()

    def _read_stat_sig(self) -> tuple[int, ...]:
        cs = os.stat(self.cert_path, follow_symlinks=True)
        ks = os.stat(self.key_path, follow_symlinks=True)
        return (
            cs.st_mtime_ns,
            cs.st_ctime_ns,
            cs.st_ino,
            cs.st_size,
            ks.st_mtime_ns,
            ks.st_ctime_ns,
            ks.st_ino,
            ks.st_size,
        )

    def _build_context(self) -> ssl.SSLContext:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        ctx.options |= getattr(ssl, "OP_CIPHER_SERVER_PREFERENCE", 0)
        ctx.load_cert_chain(certfile=str(self.cert_path), keyfile=str(self.key_path))
        return ctx

    def refresh_if_changed(self) -> ssl.SSLContext:
        now_mono = time.monotonic()
        need_auto_renew = (
            self._auto_renew_sans is not None
            and (now_mono - self._last_generated_mono) >= AUTO_SELF_SIGNED_RENEW_SEC
        )
        if not need_auto_renew:
            try:
                fast_sig = self._read_stat_sig()
            except OSError:
                return self._active_ctx
            if fast_sig == self._stat_sig:
                return self._active_ctx

        with self._lock:
            now_mono = time.monotonic()
            if (
                self._auto_renew_sans is not None
                and (now_mono - self._last_generated_mono) >= AUTO_SELF_SIGNED_RENEW_SEC
            ):
                try:
                    tmp_c = self.cert_path.with_suffix(".renew.crt")
                    tmp_k = self.key_path.with_suffix(".renew.key")
                    generate_openssl_self_signed(tmp_c, tmp_k, self._auto_renew_sans)
                    os.replace(tmp_k, self.key_path)
                    os.replace(tmp_c, self.cert_path)
                    self._last_generated_mono = now_mono
                except (OSError, RuntimeError):
                    self._last_generated_mono = now_mono - AUTO_SELF_SIGNED_RENEW_SEC + 300.0

            try:
                locked_sig = self._read_stat_sig()
            except OSError:
                return self._active_ctx
            if locked_sig == self._stat_sig:
                return self._active_ctx
            try:
                next_ctx = self._build_context()
                self._active_ctx = next_ctx
                self._stat_sig = locked_sig
            except (OSError, ssl.SSLError):
                # Keep serving last known-good context if ACME client updated cert before key.
                pass
            return self._active_ctx


class _NoRedirectHandler(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):  # type: ignore[override]
        return None


class CertHashCache:
    """Short-TTL cache fetching `/certificate.sha256` from LunaCast `admin-http` or native TLS WSS listener."""

    def __init__(self, admin_base_url: str, cafile: str = "") -> None:
        self._url = admin_base_url.rstrip("/") + "/certificate.sha256"
        handlers: list[urllib.request.BaseHandler] = [
            urllib.request.ProxyHandler({}),
            _NoRedirectHandler(),
        ]
        if cafile:
            ssl_ctx = ssl.create_default_context(cafile=cafile)
            handlers.append(urllib.request.HTTPSHandler(context=ssl_ctx))
        self._opener = urllib.request.build_opener(*handlers)
        self._lock = threading.Lock()
        self._hex = ""
        self._expires_at = 0.0

    def get_hex(self) -> str:
        now = time.monotonic()
        if self._hex and now < self._expires_at:
            return self._hex
        with self._lock:
            now = time.monotonic()
            if self._hex and now < self._expires_at:
                return self._hex
            fresh_hex = ""
            try:
                with self._opener.open(self._url, timeout=1.5) as resp:
                    if resp.status == 200:
                        cand = resp.read(256).decode("ascii", errors="ignore").strip()
                        if HEX64_RE.match(cand):
                            fresh_hex = cand.lower()
            except Exception:  # noqa: BLE001
                fresh_hex = ""
            self._hex = fresh_hex
            self._expires_at = (now + 5.0) if fresh_hex else 0.0
            return self._hex


def _pump_bidirectional_nonblocking(
    client_sock: socket.socket,
    upstream: socket.socket,
    initial_c2u: bytes = b"",
) -> None:
    """Single-thread non-blocking relay safe for `ssl.SSLSocket` with zero busy-spin & SSL want tracking."""
    MAX_BUF = 65536
    c2u = bytearray(initial_c2u)
    u2c = bytearray()
    c_eof = False
    u_eof = False
    c_shut_sent = False
    ssl_read_wants_write = False
    ssl_write_wants_read = False
    ssl_write_wants_write = False
    is_ssl_client = isinstance(client_sock, ssl.SSLSocket)
    last_activity = time.monotonic()

    client_sock.setblocking(False)
    upstream.setblocking(False)

    reg_masks: dict[socket.socket, int] = {}

    def sync_mask(sel: selectors.BaseSelector, sock: socket.socket, desired: int) -> None:
        prev = reg_masks.get(sock, 0)
        if desired == prev:
            return
        if desired == 0:
            sel.unregister(sock)
            reg_masks.pop(sock, None)
        elif prev == 0:
            sel.register(sock, desired)
            reg_masks[sock] = desired
        else:
            sel.modify(sock, desired)
            reg_masks[sock] = desired

    pending_tls_chunk = b""
    with selectors.DefaultSelector() as sel:
        while True:
            if (c_eof and not c2u and u_eof and not u2c and not pending_tls_chunk) or (
                u_eof and not u2c and not pending_tls_chunk
            ):
                break
            now_mono = time.monotonic()
            if now_mono - last_activity >= WS_IDLE_TIMEOUT_SEC:
                break

            c_ev = 0
            u_ev = 0

            # Never issue SSL_read while a partial SSL_write retry is still pending:
            # OpenSSL requires retrying SSL_write with the exact pending buffer first.
            tls_write_blocked = is_ssl_client and bool(pending_tls_chunk)
            want_client_read = (
                (not c_eof and len(c2u) < MAX_BUF and not tls_write_blocked)
                or ssl_write_wants_read
            )
            want_client_write = (
                (bool(u2c or pending_tls_chunk) and not ssl_write_wants_read)
                or ssl_read_wants_write
            )
            if want_client_read and not ssl_read_wants_write:
                c_ev |= selectors.EVENT_READ
            if want_client_write:
                c_ev |= selectors.EVENT_WRITE

            if not u_eof and len(u2c) < MAX_BUF:
                u_ev |= selectors.EVENT_READ
            if c2u:
                u_ev |= selectors.EVENT_WRITE

            if c_ev == 0 and u_ev == 0:
                break

            sync_mask(sel, client_sock, c_ev)
            sync_mask(sel, upstream, u_ev)

            has_ssl_pending = (
                is_ssl_client
                and not c_eof
                and not tls_write_blocked
                and len(c2u) < MAX_BUF
                and not ssl_read_wants_write
                and client_sock.pending() > 0
            )
            events = sel.select(timeout=0.0 if has_ssl_pending else 5.0)
            ready_objs = {key.fileobj: mask for key, mask in events}
            c_ready = ready_objs.get(client_sock, 0)
            u_ready = ready_objs.get(upstream, 0)

            # 1. Retry any pending TLS write BEFORE attempting SSL_read so OpenSSL's
            #    pending write buffer is always retired cleanly without interleaving.
            if (
                is_ssl_client
                and pending_tls_chunk
                and (
                    (not ssl_write_wants_read and (c_ready & selectors.EVENT_WRITE))
                    or (ssl_write_wants_read and (c_ready & selectors.EVENT_READ))
                )
            ):
                ssl_write_wants_read = False
                ssl_write_wants_write = False
                try:
                    sent = client_sock.send(pending_tls_chunk)
                    if sent >= len(pending_tls_chunk):
                        pending_tls_chunk = b""
                    elif sent > 0:
                        pending_tls_chunk = pending_tls_chunk[sent:]
                        ssl_write_wants_write = True
                    if sent > 0:
                        last_activity = time.monotonic()
                except (BlockingIOError, ssl.SSLWantWriteError):
                    ssl_write_wants_write = True
                except ssl.SSLWantReadError:
                    ssl_write_wants_read = True
                except (OSError, ssl.SSLError, ValueError):
                    return

            # 2. Read from client_sock (including any decrypted records already buffered inside OpenSSL).
            can_read_client = (
                not c_eof
                and len(c2u) < MAX_BUF
                and not (is_ssl_client and bool(pending_tls_chunk))
                and (
                    has_ssl_pending
                    or (not ssl_read_wants_write and (c_ready & selectors.EVENT_READ))
                    or (ssl_read_wants_write and (c_ready & selectors.EVENT_WRITE))
                )
            )
            if can_read_client:
                ssl_read_wants_write = False
                while len(c2u) < MAX_BUF:
                    try:
                        chunk = client_sock.recv(32768)
                        if not chunk:
                            c_eof = True
                            break
                        c2u.extend(chunk)
                        last_activity = time.monotonic()
                        if not (is_ssl_client and client_sock.pending() > 0):
                            break
                    except (BlockingIOError, ssl.SSLWantReadError):
                        break
                    except ssl.SSLWantWriteError:
                        ssl_read_wants_write = True
                        break
                    except (OSError, ssl.SSLError, ValueError):
                        c_eof = True
                        break

            # 3. Read from plain TCP upstream.
            if not u_eof and len(u2c) < MAX_BUF and (u_ready & selectors.EVENT_READ):
                try:
                    chunk = upstream.recv(32768)
                    if not chunk:
                        u_eof = True
                    else:
                        u2c.extend(chunk)
                        last_activity = time.monotonic()
                except BlockingIOError:
                    pass
                except OSError:
                    u_eof = True

            # 4. Flush c2u -> plain TCP upstream.
            if c2u and ((u_ready & selectors.EVENT_WRITE) or (c_ready & selectors.EVENT_READ) or has_ssl_pending):
                try:
                    sent = upstream.send(c2u)
                    if sent > 0:
                        del c2u[:sent]
                        last_activity = time.monotonic()
                except BlockingIOError:
                    pass
                except OSError:
                    return

            if c_eof and not c2u and not c_shut_sent:
                c_shut_sent = True
                try:
                    upstream.shutdown(socket.SHUT_WR)
                except OSError:
                    pass

            # 5. Flush u2c -> client_sock with frozen TLS slice (never mutating buffer across SSLWantWriteError).
            if is_ssl_client:
                can_start_tls_write = (
                    not pending_tls_chunk
                    and bool(u2c)
                    and not ssl_read_wants_write
                    and not ssl_write_wants_read
                    and not ssl_write_wants_write
                    and ((c_ready & selectors.EVENT_WRITE) or (u_ready & selectors.EVENT_READ))
                )
                if can_start_tls_write:
                    take = min(len(u2c), 16384)
                    pending_tls_chunk = bytes(u2c[:take])
                    del u2c[:take]
                    try:
                        sent = client_sock.send(pending_tls_chunk)
                        if sent >= len(pending_tls_chunk):
                            pending_tls_chunk = b""
                        elif sent > 0:
                            pending_tls_chunk = pending_tls_chunk[sent:]
                            ssl_write_wants_write = True
                        if sent > 0:
                            last_activity = time.monotonic()
                    except (BlockingIOError, ssl.SSLWantWriteError):
                        ssl_write_wants_write = True
                    except ssl.SSLWantReadError:
                        ssl_write_wants_read = True
                    except (OSError, ssl.SSLError, ValueError):
                        return
            elif u2c and ((c_ready & selectors.EVENT_WRITE) or (u_ready & selectors.EVENT_READ)):
                try:
                    sent = client_sock.send(u2c)
                    if sent > 0:
                        del u2c[:sent]
                        last_activity = time.monotonic()
                except BlockingIOError:
                    pass
                except OSError:
                    return


class MeetingDevHandler(http.server.SimpleHTTPRequestHandler):
    """Serves static `web/`, same-origin config/cert/token APIs, and `/ws` QMUX reverse proxy."""

    protocol_version = "HTTP/1.1"
    timeout = 10

    extensions_map = {
        **http.server.SimpleHTTPRequestHandler.extensions_map,
        ".wasm": "application/wasm",
        ".js": "text/javascript; charset=utf-8",
        ".mjs": "text/javascript; charset=utf-8",
        ".css": "text/css; charset=utf-8",
        ".html": "text/html; charset=utf-8",
    }

    def __init__(
        self,
        *args,
        directory: str,
        web_root: pathlib.Path,
        scheme: str,
        listen_port: int,
        lunacast_bin: str,
        static_wt_url: str,
        static_ws_url: str,
        quic_port: int,
        admin_url: str,
        upstream_ws_addr: tuple[str, int],
        cert_cache: CertHashCache,
        default_room: str,
        allowed_hosts: set[str],
        allowed_origins: set[str],
        csp_connect_src: str,
        access_code: str,
        **kwargs,
    ) -> None:
        self._web_root = web_root
        self._scheme = scheme
        self._listen_port = listen_port
        self._lunacast_bin = lunacast_bin
        self._static_wt_url = static_wt_url
        self._static_ws_url = static_ws_url
        self._quic_port = quic_port
        self._admin_url = admin_url
        self._upstream_ws_addr = upstream_ws_addr
        self._cert_cache = cert_cache
        self._default_room = default_room
        self._allowed_hosts = allowed_hosts
        self._allowed_origins = allowed_origins
        self._csp_connect_src = csp_connect_src
        self._access_code = access_code
        super().__init__(*args, directory=directory, **kwargs)

    def version_string(self) -> str:
        return "LunaCast"

    def log_message(self, format: str, *args) -> None:  # noqa: A002
        if os.environ.get("LUNACAST_DEV_SERVER_VERBOSE") == "1":
            # Never log a raw request target (including query-string secrets).
            super().log_message("%s %s", getattr(self, "command", "-"),
                                getattr(self, "path", "").split("?", 1)[0])

    def list_directory(self, path: str | os.PathLike[str]) -> BinaryIO | None:  # noqa: ARG002
        self._send_json(403, {"error": "directory listing disabled"})
        return None

    def send_response(self, code: int, message: str | None = None) -> None:
        self._sent_cache_control = False
        super().send_response(code, message)

    def send_header(self, keyword: str, value: str) -> None:
        if keyword.lower() == "cache-control":
            self._sent_cache_control = True
        super().send_header(keyword, value)

    def end_headers(self) -> None:
        if not getattr(self, "_sent_cache_control", False):
            self.send_header("Cache-Control", "no-cache")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header(
            "Content-Security-Policy",
            "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'; "
            f"connect-src {self._csp_connect_src}; media-src 'self' blob: mediastream:; "
            "img-src 'self' data: blob:; base-uri 'none'; frame-ancestors 'none'",
        )
        super().end_headers()

    def send_head(self) -> BinaryIO | None:
        translated = pathlib.Path(self.translate_path(self.path)).resolve()
        if not translated.is_relative_to(self._web_root) or translated.is_dir():
            self._send_json(404, {"error": "not found"})
            return None
        if any(part.startswith(".") for part in translated.relative_to(self._web_root).parts):
            self._send_json(404, {"error": "not found"})
            return None
        return super().send_head()

    def _send_json(self, code: int, payload: dict) -> None:
        raw = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(raw)

    def _validate_host(self) -> str | None:
        raw_host = self.headers.get("Host", "").strip()
        name, port = split_host_header(raw_host)
        if not name:
            return None
        default_port = 443 if self._scheme == "https" else 80
        eff_port = port if port is not None else default_port
        canonical = f"{format_url_host(name)}:{eff_port}"
        if canonical not in self._allowed_hosts:
            return None
        return name

    def _check_origin(self, *, require_present: bool) -> bool:
        origin = (self.headers.get("Origin") or "").strip()
        if not origin:
            return not require_present
        return origin.lower() in self._allowed_origins

    def _endpoints_for_host(self, req_hostname: str) -> tuple[str, str, str]:
        url_host = format_url_host(req_hostname)
        is_def = (self._scheme == "https" and self._listen_port == 443) or (
            self._scheme == "http" and self._listen_port == 80
        )
        port_sfx = "" if is_def else f":{self._listen_port}"
        origin_base = f"{self._scheme}://{url_host}{port_sfx}"
        ws_scheme = "wss" if self._scheme == "https" else "ws"
        ws_url = self._static_ws_url if self._static_ws_url else f"{ws_scheme}://{url_host}{port_sfx}/ws"
        if self._quic_port > 0:
            wt_url = f"https://{url_host}:{self._quic_port}/moq"
        else:
            wt_url = self._static_wt_url
        return wt_url, origin_base, ws_url

    def _proxy_websocket(self) -> None:
        self.close_connection = True
        if not self._check_origin(require_present=True):
            self._send_json(403, {"error": "forbidden websocket origin"})
            return
        if not WS_CONN_SEMAPHORE.acquire(blocking=False):
            self._send_json(503, {"error": "websocket proxy connection limit reached"})
            return
        # Hand off concurrency slot from HTTP API pool to dedicated WS pool so long-lived
        # WebSocket sessions cannot starve HTTP /api/config or static asset requests!
        release_http_slot = getattr(self.server, "_release_http_slot_once", None)
        if callable(release_http_slot):
            release_http_slot()
        try:
            self._proxy_websocket_inner()
        finally:
            WS_CONN_SEMAPHORE.release()

    def _proxy_websocket_inner(self) -> None:
        ws_key = (self.headers.get("Sec-WebSocket-Key") or "").strip()
        ws_ver = (self.headers.get("Sec-WebSocket-Version") or "13").strip()
        if not ws_key or "\r" in ws_key or "\n" in ws_key or "\r" in ws_ver or "\n" in ws_ver:
            self._send_json(400, {"error": "invalid WebSocket upgrade headers"})
            return

        up_host, up_port = self._upstream_ws_addr
        try:
            upstream = socket.create_connection((up_host, up_port), timeout=5.0)
        except OSError:
            self._send_json(502, {"error": "upstream SFU WebSocket unreachable"})
            return

        try:
            origin = (self.headers.get("Origin") or "").strip()
            req_lines = [
                "GET /ws HTTP/1.1",
                f"Host: {up_host}:{up_port}",
                "Upgrade: websocket",
                "Connection: Upgrade",
                f"Sec-WebSocket-Key: {ws_key}",
                f"Sec-WebSocket-Version: {ws_ver}",
            ]
            if origin and "\r" not in origin and "\n" not in origin:
                req_lines.append(f"Origin: {origin}")
            req_bytes = ("\r\n".join(req_lines) + "\r\n\r\n").encode("ascii", errors="ignore")
            upstream.sendall(req_bytes)

            resp_buf = bytearray()
            while b"\r\n\r\n" not in resp_buf:
                if len(resp_buf) >= MAX_WS_HANDSHAKE_BYTES:
                    self._send_json(502, {"error": "upstream handshake header too large"})
                    return
                chunk = upstream.recv(4096)
                if not chunk:
                    self._send_json(502, {"error": "upstream closed before WebSocket upgrade"})
                    return
                resp_buf.extend(chunk)

            first_line = bytes(resp_buf.split(b"\r\n", 1)[0]).decode("latin1", errors="replace")
            m_status = re.match(r"^HTTP/1\.[01]\s+(\d{3})(?:\s|$)", first_line)
            status_code = int(m_status.group(1)) if m_status else 502
            if status_code != 101:
                out_code = status_code if status_code in (400, 401, 403, 429, 503) else 502
                self._send_json(out_code, {"error": f"upstream rejected WebSocket upgrade ({status_code})"})
                return

            self.wfile.flush()
            client_sock: socket.socket = self.connection
            # Set non-blocking BEFORE `read1` so an empty `BufferedReader` returns immediately
            # instead of blocking waiting for client frames prior to `101 Switching Protocols`!
            client_sock.setblocking(False)
            prefetched = b""
            read1_fn = getattr(self.rfile, "read1", None)
            if callable(read1_fn):
                try:
                    prefetched = read1_fn(65536) or b""
                except (
                    BlockingIOError,
                    ssl.SSLWantReadError,
                    ssl.SSLWantWriteError,
                    OSError,
                    ValueError,
                ):
                    prefetched = b""

            client_sock.setblocking(True)
            client_sock.settimeout(5.0)
            client_sock.sendall(resp_buf)
            _pump_bidirectional_nonblocking(client_sock, upstream, initial_c2u=prefetched)
        finally:
            try:
                upstream.close()
            except OSError:
                pass

    def do_HEAD(self) -> None:
        if self._validate_host() is None:
            self.send_response(403)
            self.end_headers()
            return
        clean_path = self.path.split("?", 1)[0]
        if clean_path == "/":
            self.send_response(302)
            self.send_header("Location", "/meeting.html")
            self.end_headers()
            return
        if clean_path in ("/certificate.sha256", "/api/config"):
            self.do_GET()
            return
        super().do_HEAD()

    def do_GET(self) -> None:
        req_hostname = self._validate_host()
        if req_hostname is None:
            self._send_json(403, {"error": "forbidden Host header"})
            return

        clean_path = self.path.split("?", 1)[0]
        if clean_path == "/ws" and (self.headers.get("Upgrade") or "").lower() == "websocket":
            self._proxy_websocket()
            return
        if clean_path == "/":
            self.send_response(302)
            self.send_header("Location", "/meeting.html")
            self.end_headers()
            return
        if clean_path == "/certificate.sha256":
            if not self._check_origin(require_present=False):
                self._send_json(403, {"error": "forbidden origin"})
                return
            cert_hex = self._cert_cache.get_hex()
            if not cert_hex:
                self._send_json(503, {"error": "certificate digest unavailable"})
                return
            body = (cert_hex + "\n").encode("ascii")
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(body)
            return
        if clean_path == "/api/config":
            if not self._check_origin(require_present=False):
                self._send_json(403, {"error": "forbidden origin"})
                return
            wt_url, same_origin_admin, ws_url = self._endpoints_for_host(req_hostname)
            self._send_json(
                200,
                {
                    "development": True,
                    "wtUrl": wt_url,
                    "adminUrl": same_origin_admin,
                    "wsUrl": ws_url,
                    "certSha256": self._cert_cache.get_hex(),
                    "defaultRoom": self._default_room,
                    "requiresAccessCode": bool(self._access_code),
                },
            )
            return
        super().do_GET()

    def do_POST(self) -> None:
        req_hostname = self._validate_host()
        if req_hostname is None:
            self._send_json(403, {"error": "forbidden Host header"})
            return

        clean_path = self.path.split("?", 1)[0]
        if clean_path != "/api/token":
            self._send_json(404, {"error": "not found"})
            return
        if not self._check_origin(require_present=True):
            self._send_json(403, {"error": "same-origin Origin header required"})
            return
        sec_site = (self.headers.get("Sec-Fetch-Site") or "").strip().lower()
        if sec_site and sec_site not in ("same-origin", "none"):
            self._send_json(403, {"error": "cross-site request rejected"})
            return
        ctype = (self.headers.get("Content-Type") or "").split(";", 1)[0].strip().lower()
        if ctype != "application/json":
            self._send_json(415, {"error": "Content-Type must be application/json"})
            return

        try:
            content_len = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            self._send_json(400, {"error": "invalid Content-Length"})
            return
        if content_len <= 0 or content_len > MAX_BODY_BYTES:
            self._send_json(413, {"error": "request body must be 1..4096 bytes"})
            return
        raw = self.rfile.read(content_len)
        try:
            data = json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            self._send_json(400, {"error": "malformed JSON body"})
            return
        if not isinstance(data, dict):
            self._send_json(400, {"error": "JSON object required"})
            return

        client_ip = self.client_address[0] if self.client_address else "unknown"
        now_m = time.monotonic()
        with _RATE_LIMIT_LOCK:
            _prune_rate_map(_TOKEN_REQ_TIMESTAMPS, now_m, 60.0)
            req_hist = [t for t in _TOKEN_REQ_TIMESTAMPS.get(client_ip, []) if now_m - t < 60.0]
            if len(req_hist) >= 60:
                self._send_json(429, {"error": "too many token requests; retry later"})
                return
            req_hist.append(now_m)
            _TOKEN_REQ_TIMESTAMPS[client_ip] = req_hist

        if self._access_code:
            with _RATE_LIMIT_LOCK:
                _prune_rate_map(_ACCESS_CODE_FAILS, now_m, 60.0)
                fails = [t for t in _ACCESS_CODE_FAILS.get(client_ip, []) if now_m - t < 60.0]
                if len(fails) >= 5:
                    self._send_json(429, {"error": "too many invalid access code attempts; retry later"})
                    return
            provided = str(data.get("accessCode") or "")
            p_hash = hashlib.sha256(provided.encode("utf-8")).digest()
            e_hash = hashlib.sha256(self._access_code.encode("utf-8")).digest()
            if not hmac.compare_digest(p_hash, e_hash):
                with _RATE_LIMIT_LOCK:
                    fails2 = [t for t in _ACCESS_CODE_FAILS.get(client_ip, []) if now_m - t < 60.0]
                    fails2.append(now_m)
                    _ACCESS_CODE_FAILS[client_ip] = fails2
                self._send_json(401, {"error": "invalid or missing meeting access code"})
                return

        room = str(data.get("room", "")).strip()
        uid = str(data.get("uid", "")).strip()
        if not IDENT_RE.match(room):
            self._send_json(400, {"error": "room must match [A-Za-z0-9_-]{1,32}"})
            return
        if not IDENT_RE.match(uid):
            self._send_json(400, {"error": "uid must match [A-Za-z0-9_-]{1,32}"})
            return

        max_bps_raw = data.get("maxBitrateBps", 0)
        if isinstance(max_bps_raw, bool):
            self._send_json(400, {"error": "maxBitrateBps must be an integer"})
            return
        try:
            max_bps = int(max_bps_raw)
        except (TypeError, ValueError):
            self._send_json(400, {"error": "maxBitrateBps must be an integer"})
            return
        if max_bps < 0 or max_bps > 20_000_000:
            self._send_json(400, {"error": "maxBitrateBps out of range (0..20000000)"})
            return
        max_bps = min(max_bps or 4_000_000, 4_000_000)

        raw_id_tok = str(data.get("identityToken") or "").strip()
        resolved = _IDENTITY_LEDGER.resolve_or_bind(room, uid, raw_id_tok)
        if resolved is None:
            self._send_json(
                409,
                {"error": f"participant uid '{uid}' is already claimed by another active session"},
            )
            return
        uid, auth_gen, signed_id_tok = resolved

        ed_seed_hex = os.environ.get("LUNACAST_AUTH_ED25519_SEED_HEX", "").strip()
        secret = os.environ.get("LUNACAST_AUTH_JWT_SECRET", "")
        allowed_sources = ["camera", "microphone", "screen"]

        if len(ed_seed_hex) == 64:
            cmd = [
                self._lunacast_bin,
                "token",
                "--alg=EdDSA",
                f"--sub={uid}",
                f"--room={room}",
                f"--gen={auth_gen}",
                f"--sources={','.join(allowed_sources)}",
                "--ttl-sec=7200",
            ]
            if max_bps > 0:
                cmd.append(f"--max-bitrate-bps={max_bps}")
            env_sub = {
                "PATH": os.environ.get("PATH", ""),
                "LUNACAST_AUTH_ED25519_SEED_HEX": ed_seed_hex,
            }
            with TOKEN_MINT_SEMAPHORE:
                try:
                    proc = subprocess.run(
                        cmd, env=env_sub, capture_output=True, text=True, timeout=5, check=False
                    )
                except (OSError, subprocess.SubprocessError) as exc:
                    self._send_json(500, {"error": f"EdDSA token minting failed: {exc}"})
                    return
            if proc.returncode != 0 or not proc.stdout.strip():
                self._send_json(500, {"error": "EdDSA token minting command failed"})
                return
            token = proc.stdout.strip()
        elif len(secret.encode("utf-8")) >= 32:
            now_sec = int(time.time())
            claims: dict[str, object] = {
                "iss": "lunacast",
                "aud": "lunacast-moq",
                "uid": uid,
                "root": f"room/{room}",
                "pub": [uid],
                "sub": [""],
                "gen": auth_gen,
                "can_pub_sources": allowed_sources,
                "nbf": now_sec,
                "exp": now_sec + 7200,
            }
            if max_bps > 0:
                claims["rate"] = max_bps
            hdr_b64 = base64.urlsafe_b64encode(
                json.dumps({"alg": "HS256", "typ": "JWT"}, separators=(",", ":")).encode("utf-8")
            ).rstrip(b"=").decode("ascii")
            pay_b64 = base64.urlsafe_b64encode(
                json.dumps(claims, separators=(",", ":")).encode("utf-8")
            ).rstrip(b"=").decode("ascii")
            signing_input = f"{hdr_b64}.{pay_b64}".encode("ascii")
            sig = hmac.new(secret.encode("utf-8"), signing_input, hashlib.sha256).digest()
            sig_b64 = base64.urlsafe_b64encode(sig).rstrip(b"=").decode("ascii")
            token = f"{hdr_b64}.{pay_b64}.{sig_b64}"
        else:
            self._send_json(
                500,
                {"error": "server JWT signing key (LUNACAST_AUTH_ED25519_SEED_HEX or LUNACAST_AUTH_JWT_SECRET) not configured"},
            )
            return

        wt_url, same_origin_admin, ws_url = self._endpoints_for_host(req_hostname)
        self._send_json(
            200,
            {
                "token": token,
                "room": room,
                "uid": uid,
                "gen": auth_gen,
                "identityToken": signed_id_tok,
                "wtUrl": wt_url,
                "adminUrl": same_origin_admin,
                "wsUrl": ws_url,
                "certSha256": self._cert_cache.get_hex(),
            },
        )


def parse_upstream_ws_addr(admin_url: str) -> tuple[str, int]:
    parsed = urllib.parse.urlparse(admin_url)
    host = parsed.hostname or "127.0.0.1"
    port = parsed.port or (443 if parsed.scheme == "https" else 80)
    return host, port


def resolve_bind_family(bind_host: str, port: int) -> tuple[int, bool]:
    """Resolve `AF_INET` vs `AF_INET6` via `getaddrinfo` and report whether IPv6 loopback is reachable."""
    clean = bind_host.strip().strip("[]")
    try:
        ip_obj = ipaddress.ip_address(clean)
        if isinstance(ip_obj, ipaddress.IPv6Address):
            return socket.AF_INET6, True
        return socket.AF_INET, False
    except ValueError:
        pass
    try:
        infos = socket.getaddrinfo(
            clean or None, port, family=socket.AF_UNSPEC, type=socket.SOCK_STREAM, flags=socket.AI_PASSIVE
        )
        if infos:
            fam = infos[0][0]
            return fam, fam == socket.AF_INET6
    except OSError:
        pass
    return socket.AF_INET, False


def build_server_class(
    bind_host: str, port: int, tls_mgr: HotReloadTlsManager | None
) -> tuple[type[http.server.ThreadingHTTPServer], bool]:
    clean = bind_host.strip().strip("[]")
    fam, supports_v6 = resolve_bind_family(clean, port)
    conn_sem = threading.BoundedSemaphore(MAX_CONCURRENT_CONNS)
    http_slot_local = threading.local()

    class _Server(http.server.ThreadingHTTPServer):
        allow_reuse_address = True
        allow_reuse_port = False
        daemon_threads = True
        address_family = fam

        def server_bind(self) -> None:
            if fam == socket.AF_INET6 and clean == "::":
                try:
                    self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
                except OSError:
                    pass
            # HTTPServer.server_bind also runs getfqdn() before listening.
            # Keep startup independent of reverse DNS for local addresses.
            socketserver.TCPServer.server_bind(self)
            self.server_name, self.server_port = self.server_address[:2]

        def process_request(self, request: socket.socket, client_address: object) -> None:
            if not conn_sem.acquire(blocking=False):
                self.shutdown_request(request)
                return
            try:
                super().process_request(request, client_address)
            except Exception:
                conn_sem.release()
                self.shutdown_request(request)
                raise

        def process_request_thread(self, request: socket.socket, client_address: object) -> None:
            http_slot_local.released = False
            try:
                if tls_mgr is not None:
                    try:
                        request.settimeout(10.0)
                        tls_conn = tls_mgr.refresh_if_changed().wrap_socket(
                            request, server_side=True
                        )
                    except (OSError, ssl.SSLError):
                        self.shutdown_request(request)
                        return
                    super().process_request_thread(tls_conn, client_address)
                else:
                    super().process_request_thread(request, client_address)
            finally:
                self._release_http_slot_once()

        def _release_http_slot_once(self) -> None:
            if not getattr(http_slot_local, "released", True):
                http_slot_local.released = True
                conn_sem.release()

        def handle_error(self, request: object, client_address: object) -> None:
            exc = sys.exc_info()[1]
            if isinstance(
                exc,
                (
                    BrokenPipeError,
                    ConnectionResetError,
                    ConnectionAbortedError,
                    TimeoutError,
                    ssl.SSLError,
                ),
            ):
                if os.environ.get("LUNACAST_DEV_SERVER_VERBOSE") == "1":
                    print(f"[dev-server] client {client_address} disconnected: {exc}", file=sys.stderr)
                return
            super().handle_error(request, client_address)

    return _Server, supports_v6


def main() -> int:
    parser = argparse.ArgumentParser(
        description="LunaCast browser meeting local/LAN HTTPS static + WS proxy + JWT dev server"
    )
    parser.add_argument("--host", default="127.0.0.1", help="Bind address (e.g. 0.0.0.0 or 127.0.0.1)")
    parser.add_argument("--port", type=int, default=8090)
    parser.add_argument("--web-dir", default="")
    parser.add_argument("--lunacast-bin", default="")
    parser.add_argument("--wt-url", default="")
    parser.add_argument("--ws-url", default="", help="Optional direct SFU WSS URL (e.g. wss://<k8s-node>:8443/ws)")
    parser.add_argument("--quic-port", type=int, default=0)
    parser.add_argument("--admin-url", default="")
    parser.add_argument(
        "--upstream-tls-ca",
        default="",
        help="Optional CA/cert PEM file verifying an https:// --admin-url (e.g. K8s native TLS listener)",
    )
    parser.add_argument("--print-lan-ip", action="store_true", help="Print primary physical LAN IPv4 and exit")
    parser.add_argument(
        "--print-all-lan-ips",
        action="store_true",
        help="Print all detected physical LAN IPv4 addresses (one per line) and exit",
    )
    parser.add_argument(
        "--print-sanitized-hosts",
        default="",
        help="Normalize comma-separated PUBLIC_HOST entries (one per line) and exit",
    )
    parser.add_argument("--default-room", default="standup")
    parser.add_argument(
        "--public-host",
        default="",
        help="Optional comma-separated extra hostnames/IPs (e.g. meet.lan.example.com or LAN/public IP)",
    )
    parser.add_argument(
        "--tls-mode",
        choices=("auto", "https", "http"),
        default="auto",
        help="auto: HTTPS when non-loopback or --tls-cert set, HTTP on pure loopback",
    )
    parser.add_argument("--tls-cert", default="", help="External PEM cert (Let's Encrypt domain/IP or CA)")
    parser.add_argument("--tls-key", default="", help="External PEM private key")
    parser.add_argument("--development-only", action="store_true",
                        help="Enable the local demo issuer. Never publish it through a reverse proxy.")
    parser.add_argument(
        "--identity-state-file",
        default=os.environ.get("LUNACAST_MEETING_STATE_FILE", ""),
        help="Optional JSON file persisting participant identity bindings and monotonic JWT generations across restarts",
    )
    args = parser.parse_args()
    if args.print_lan_ip:
        print(detect_lan_ipv4() or "")
        return 0
    if args.print_all_lan_ips:
        for ip_s in detect_lan_ipv4s():
            print(ip_s)
        return 0
    if args.print_sanitized_hosts:
        for extra in args.print_sanitized_hosts.split(","):
            try:
                eh = sanitize_public_host_entry(extra)
            except ValueError as exc:
                print(f"ERROR: {exc}", file=sys.stderr)
                return 2
            if eh:
                print(eh)
        return 0
    if not args.development_only:
        parser.error("This shared-code demo requires --development-only. Use deploy/meeting for public meetings.")
    args.access_code = os.environ.get("LUNACAST_MEETING_ACCESS_CODE", "")
    if not args.web_dir or not args.lunacast_bin or not args.admin_url:
        print("ERROR: --web-dir, --lunacast-bin, and --admin-url are required", file=sys.stderr)
        return 2

    if bool(args.tls_cert) != bool(args.tls_key):
        print("ERROR: --tls-cert and --tls-key must be provided together", file=sys.stderr)
        return 2

    bind_loopback = is_loopback_host(args.host)
    if args.tls_mode == "https" or args.tls_cert:
        use_https = True
    elif args.tls_mode == "http":
        use_https = False
    else:
        use_https = not bind_loopback

    if not bind_loopback and (not use_https or len(args.access_code) < 16):
        parser.error("LAN development requires HTTPS and LUNACAST_MEETING_ACCESS_CODE (at least 16 characters)")
    scheme = "https" if use_https else "http"
    web_root = pathlib.Path(args.web_dir).resolve()
    if not web_root.is_dir():
        print(f"ERROR: --web-dir does not exist: {web_root}", file=sys.stderr)
        return 2

    quic_port = args.quic_port
    if quic_port <= 0 and args.wt_url:
        parsed_wt = urllib.parse.urlparse(args.wt_url)
        wt_host = (parsed_wt.hostname or "").lower()
        # Only rewrite host dynamically when `--wt-url` points to a local/wildcard host;
        # preserve explicit remote SFU hostnames (e.g. separate K8s node IP).
        if parsed_wt.port and wt_host in ("", "127.0.0.1", "localhost", "::1", "0.0.0.0", "::"):
            quic_port = parsed_wt.port

    _, bind_supports_v6 = resolve_bind_family(args.host, args.port)
    host_candidates: list[str] = ["127.0.0.1", "localhost"]
    if bind_supports_v6:
        host_candidates.append("::1")
    clean_bind = normalize_host_token(args.host)
    if clean_bind not in ("0.0.0.0", "::", "") and clean_bind not in host_candidates:
        host_candidates.append(clean_bind)
    if not bind_loopback:
        for lan_ip in detect_lan_ipv4s():
            if lan_ip.lower() not in host_candidates:
                host_candidates.append(lan_ip.lower())
    if args.public_host:
        for extra in args.public_host.split(","):
            try:
                eh = sanitize_public_host_entry(extra)
            except ValueError as exc:
                print(f"ERROR: {exc}", file=sys.stderr)
                return 2
            if eh and eh not in host_candidates:
                host_candidates.append(eh)

    allowed_hosts = {f"{format_url_host(h)}:{args.port}" for h in host_candidates}
    allowed_origins = {f"{scheme}://{format_url_host(h)}:{args.port}" for h in host_candidates}
    if (scheme == "https" and args.port == 443) or (scheme == "http" and args.port == 80):
        allowed_origins |= {f"{scheme}://{format_url_host(h)}" for h in host_candidates}

    global _IDENTITY_LEDGER  # noqa: PLW0603
    state_file = pathlib.Path(args.identity_state_file).resolve() if args.identity_state_file else None
    _IDENTITY_LEDGER = ParticipantIdentityLedger(state_file)

    # Build strict CSP `connect-src` restricted to same-origin + configured SFU / loopback dev targets.
    csp_sources: list[str] = ["'self'"]
    for h in host_candidates:
        uh = format_url_host(h)
        ws_proto = "wss" if use_https else "ws"
        csp_sources.append(f"{scheme}://{uh}:{args.port}")
        csp_sources.append(f"{ws_proto}://{uh}:{args.port}")
        if quic_port > 0:
            csp_sources.append(f"https://{uh}:{quic_port}")
    if args.wt_url:
        pwt = urllib.parse.urlparse(args.wt_url)
        if pwt.scheme and pwt.netloc:
            csp_sources.append(f"{pwt.scheme}://{pwt.netloc}")
    if args.ws_url:
        pws = urllib.parse.urlparse(args.ws_url)
        if pws.scheme and pws.netloc:
            csp_sources.append(f"{pws.scheme}://{pws.netloc}")
            http_eq = "https" if pws.scheme == "wss" else "http"
            csp_sources.append(f"{http_eq}://{pws.netloc}")
    csp_connect_src = " ".join(dict.fromkeys(csp_sources))

    tmp_tls_dir: str | None = None
    tls_mgr: HotReloadTlsManager | None = None
    try:
        if use_https:
            if args.tls_cert and args.tls_key:
                # Preserve symlink paths (`abspath`, NOT `resolve`) so Let's Encrypt live/ symlinks hot-reload!
                cert_path = pathlib.Path(os.path.abspath(args.tls_cert))
                key_path = pathlib.Path(os.path.abspath(args.tls_key))
                if not cert_path.is_file() or not key_path.is_file():
                    print("ERROR: --tls-cert or --tls-key file does not exist", file=sys.stderr)
                    return 2
                tls_mgr = HotReloadTlsManager(cert_path, key_path, "external")
            else:
                tmp_tls_dir = tempfile.mkdtemp(prefix="lunacast_dev_tls_")
                os.chmod(tmp_tls_dir, 0o700)
                cert_path = pathlib.Path(tmp_tls_dir) / "cert.pem"
                key_path = pathlib.Path(tmp_tls_dir) / "key.pem"
                if try_generate_mkcert(cert_path, key_path, host_candidates):
                    tls_mgr = HotReloadTlsManager(cert_path, key_path, "mkcert")
                else:
                    generate_openssl_self_signed(cert_path, key_path, host_candidates)
                    tls_mgr = HotReloadTlsManager(
                        cert_path,
                        key_path,
                        "openssl-self-signed",
                        auto_renew_sans=host_candidates,
                    )

        cert_cache = CertHashCache(args.admin_url, cafile=args.upstream_tls_ca)
        upstream_ws_addr = parse_upstream_ws_addr(args.admin_url)
        handler = functools.partial(
            MeetingDevHandler,
            directory=str(web_root),
            web_root=web_root,
            scheme=scheme,
            listen_port=args.port,
            lunacast_bin=args.lunacast_bin,
            static_wt_url=args.wt_url,
            static_ws_url=args.ws_url,
            quic_port=quic_port,
            admin_url=args.admin_url,
            upstream_ws_addr=upstream_ws_addr,
            cert_cache=cert_cache,
            default_room=args.default_room,
            allowed_hosts=allowed_hosts,
            allowed_origins=allowed_origins,
            csp_connect_src=csp_connect_src,
            access_code=args.access_code,
        )
        srv_cls, _ = build_server_class(args.host, args.port, tls_mgr)
        bind_target = args.host.strip().strip("[]")
        httpd = srv_cls((bind_target, args.port), handler)
        try:
            print(f"[dev-server] listening on {scheme}://{format_url_host(httpd.server_name)}:{httpd.server_port}",
                  flush=True)
            httpd.serve_forever()
        except KeyboardInterrupt:
            pass
        finally:
            httpd.server_close()
        return 0
    finally:
        if tmp_tls_dir is not None:
            shutil.rmtree(tmp_tls_dir, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
