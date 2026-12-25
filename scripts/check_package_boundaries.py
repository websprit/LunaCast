#!/usr/bin/env python3
"""Machine-checked package boundary guard for LunaCast (websprit/lunacast).

Validates the full MoonBit package dependency graph via `moon tree --package --json`:
1. Every local package must be explicitly classified in `ALLOWED_LOCAL_DEPS`.
2. Production (`source`) local edges must stay within the explicit allowlist.
3. Sans-I/O cross-target packages (`cid`, `webtransport_h3`, `moqt/wire`,
   `moqt/session`, `loc`, `msf`, `relay`) must never depend on native I/O
   crates (`moonbitlang/async`, `moonquic`, `moontls`, `mooncred`, `moonseed`)
   or native/server/testkit/bench packages — including in tests — and must not
   pin `supported_targets = "native"`.
4. `testkit` may only be imported via test edges or from `bench/*`; no
   production package or `cmd/lunacast` may pull `testkit` or `bench/*` into
   its transitive production closure.
5. Production `.mbt` files must follow `moonbitlang/async` concurrency hygiene:
   - Never wrap `@async.Queue::get()` or stateful stream `.recv()` directly in
     `@async.with_timeout` / `@async.with_timeout_opt` (use `queue_get_timeout`
     in `server/async_util.mbt` and dedicated reader coroutines instead).
   - Never re-raise caught errors inside `if @async.is_being_cancelled() { raise ... }`
     (cancellation bypasses `catch` automatically; re-raising ordinary I/O errors
     during teardown turns graceful shutdown into `TaskGroup` failures).
"""

from __future__ import annotations

import json
import pathlib
import re
import subprocess
import sys

MODULE_NAME = "websprit/lunacast"
MOONQUIC_DIR = pathlib.Path("vendor/moonquic")
MOONQUIC_MODULE = "websprit/moonquic"

SANS_IO_PACKAGES = {
    "",
    "cid",
    "webtransport_h3",
    "moqt/wire",
    "moqt/session",
    "loc",
    "msf",
    "relay",
    "sframe",
    "sfu",
    "wasm_sdk",
}

FORBIDDEN_SANS_IO_EXT_MODULES = {
    "moonbitlang/async",
    MOONQUIC_MODULE,
    "moonbitstack/moonquic",
    "moonbitstack/moontls",
    "moonbitstack/mooncred",
    "moonbitstack/moonseed",
}

# Explicit production (`source`) local dependency allowlist for every package.
ALLOWED_LOCAL_DEPS: dict[str, set[str]] = {
    "": set(),
    # Layer 1 — Sans-I/O cross-target core (Native + Wasm-GC)
    "cid": set(),
    "webtransport_h3": set(),
    "moqt/wire": set(),
    "moqt/session": {"moqt/wire"},
    "loc": {"moqt/wire"},
    "msf": {"moqt/wire"},
    "relay": {"loc", "moqt/wire"},
    "sframe": set(),
    "sfu": {"loc", "moqt/wire", "msf", "relay"},
    "wasm_sdk": {"loc", "moqt/session", "moqt/wire", "msf"},
    # Layer 2 — Native transport, directory, cascade, client, archive, rtmp & server runtime
    "driver": {"cid"},
    "cluster": {"moqt/wire"},
    "client": {"driver", "loc", "moqt/session", "moqt/wire", "sframe"},
    "archive": {"loc", "moqt/wire", "msf", "sframe"},
    "rtmp": {"moqt/wire"},
    "cascade": {
        "cid",
        "cluster",
        "driver",
        "loc",
        "moqt/session",
        "moqt/wire",
        "relay",
    },
    "server": {
        "cascade",
        "cid",
        "cluster",
        "driver",
        "moqt/session",
        "moqt/wire",
        "msf",
        "relay",
        "sfu",
        "webtransport_h3",
    },
    # Layer 3 — Production CLI binaries & pure synchronous C ABI library
    "cmd/lunacast": {"cascade", "server"},
    "cmd/lunacast-cli": {"client", "loc", "moqt/wire", "msf"},
    "cmd/lunacast-recorder": {"archive", "client", "loc", "moqt/wire", "msf", "sframe"},
    "cmd/lunacast-rtmp-ingest": {"client", "loc", "moqt/wire", "msf", "rtmp"},
    "ffi": {"loc", "moqt/wire", "msf", "sframe"},
    # Layer 4 — Test harness & benchmark/probe tools (never in production closure)
    "testkit": {"client", "moqt/wire"},
    "bench/phase1_probe": set(),
    "bench/phase2_udp_bench": {"driver"},
    "bench/phase4_relay_bench": {
        "loc",
        "moqt/session",
        "moqt/wire",
        "msf",
        "relay",
        "sfu",
        "webtransport_h3",
    },
    "bench/wt_echo": {"driver", "webtransport_h3"},
    "bench/lunacast_bench": {"loc", "moqt/wire", "server", "sframe", "testkit"},
    "bench/udp_netem_proxy": {"driver"},
}


EXCLUDED_SCAN_DIRS = {".git", ".mooncakes", "_build", "target"}
TIMEOUT_CALL_RE = re.compile(r"\bwith_timeout(?:_opt)?\s*\(")
QUEUE_GET_CALL_RE = re.compile(r"\.get\s*\(\s*\)")
STREAM_RECV_CALL_RE = re.compile(r"\.recv\s*\(\s*\)")
CANCEL_RERAISE_RE = re.compile(
    r"\bif\s+@async\.is_being_cancelled\s*\(\s*\)\s*\{[^{}]*\braise\b"
)


def strip_mbt_comments_and_strings(text: str) -> str:
    """Replace // comments, #| raw strings, char and string literals with spaces while keeping line offsets."""
    out: list[str] = []
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if ch == "/" and i + 1 < n and text[i + 1] == "/":
            while i < n and text[i] != "\n":
                out.append(" ")
                i += 1
        elif ch == "#" and i + 1 < n and text[i + 1] == "|":
            while i < n and text[i] != "\n":
                out.append(" ")
                i += 1
        elif ch == "'":
            out.append(" ")
            i += 1
            while i < n:
                c = text[i]
                out.append("\n" if c == "\n" else " ")
                i += 1
                if c == "\\" and i < n:
                    out.append("\n" if text[i] == "\n" else " ")
                    i += 1
                elif c == "'" or c == "\n":
                    break
        elif ch == '"':
            out.append(" ")
            i += 1
            while i < n:
                c = text[i]
                out.append("\n" if c == "\n" else " ")
                i += 1
                if c == "\\" and i < n:
                    out.append("\n" if text[i] == "\n" else " ")
                    i += 1
                elif c == '"':
                    break
        else:
            out.append(ch)
            i += 1
    return "".join(out)


def check_async_concurrency_hygiene(
    root: pathlib.Path, failures: list[str]
) -> None:
    """Enforce `moonbitlang/async` timeout & cancellation hygiene in production `.mbt` files."""
    for path in sorted(root.rglob("*.mbt")):
        if path.is_relative_to(root / MOONQUIC_DIR):
            continue
        rel_parts = path.relative_to(root).parts
        if any(part in EXCLUDED_SCAN_DIRS for part in rel_parts):
            continue
        rel_posix = "/".join(rel_parts)
        if rel_posix.endswith(("_test.mbt", "_wbtest.mbt")):
            continue
        cleaned = strip_mbt_comments_and_strings(path.read_text(encoding="utf-8"))
        for match in CANCEL_RERAISE_RE.finditer(cleaned):
            line_no = cleaned.count("\n", 0, match.start()) + 1
            failures.append(
                f"{rel_posix}:{line_no}: forbidden `if @async.is_being_cancelled() {{ raise ... }}` "
                "(cancellation bypasses `catch` automatically; re-raising ordinary errors breaks teardown)"
            )
        if rel_posix == "server/async_util.mbt":
            continue
        for match in TIMEOUT_CALL_RE.finditer(cleaned):
            start = match.end() - 1  # position of '('
            depth = 0
            end = start
            while end < len(cleaned):
                if cleaned[end] == "(":
                    depth += 1
                elif cleaned[end] == ")":
                    depth -= 1
                    if depth == 0:
                        break
                end += 1
            call_body = cleaned[start : end + 1]
            if QUEUE_GET_CALL_RE.search(call_body):
                line_no = cleaned.count("\n", 0, match.start()) + 1
                failures.append(
                    f"{rel_posix}:{line_no}: forbidden `@async.with_timeout[_opt]` wrapping `.get()` "
                    "(drops messages on timer race; use `queue_get_timeout` from server/async_util.mbt)"
                )
            if STREAM_RECV_CALL_RE.search(call_body):
                line_no = cleaned.count("\n", 0, match.start()) + 1
                failures.append(
                    f"{rel_posix}:{line_no}: forbidden `@async.with_timeout[_opt]` wrapping stateful stream `.recv()` "
                    "(can cancel mid-frame; use a dedicated reader coroutine + `queue_get_timeout`)"
                )


def label(rel: str) -> str:
    return rel if rel else "(root)"


def check_moonquic(root: pathlib.Path, nodes: list[dict]) -> list[str]:
    """Compare the resolved release with the Git snapshot, excluding examples."""
    packages = [node for node in nodes if node["module"] == MOONQUIC_MODULE]
    if not packages or any(node["source"]["kind"] != "registry" for node in packages):
        return [f"{MOONQUIC_MODULE} must resolve from Mooncakes"]
    if any(node["module"] == "moonbitstack/moonquic" for node in nodes):
        return ["Unexpected second MoonQUIC implementation in the dependency graph"]

    reference = root / MOONQUIC_DIR
    installed = root / ".mooncakes" / MOONQUIC_MODULE
    # The fork publishes its six library packages and their tests. Git also
    # carries runnable examples, which are outside the distributed module.
    expected = {
        p.relative_to(reference)
        for p in (reference / "src").rglob("*")
        if p.is_file() and not p.is_relative_to(reference / "src/examples")
    }
    expected.update(map(pathlib.Path, ("moon.mod", "LICENSE", "NOTICE", "README.md")))
    actual = {p.relative_to(installed) for p in installed.rglob("*") if p.is_file()}
    problems = [f"MoonQUIC file set differs for {p}" for p in sorted(expected ^ actual)]
    for path in sorted(expected & actual):
        a, b = reference / path, installed / path
        if not a.is_file() or a.read_bytes() != b.read_bytes():
            problems.append(f"MoonQUIC release differs from {MOONQUIC_DIR}/{path}")
    return problems


def main() -> int:
    root = pathlib.Path(__file__).resolve().parent.parent
    quic_dir = root / MOONQUIC_DIR
    if not (quic_dir / "moon.mod").is_file():
        print("Missing MoonQUIC. Run git submodule update --init --recursive", file=sys.stderr)
        return 1
    raw = subprocess.check_output(
        ["moon", "tree", "--package", "--json"],
        cwd=root,
        text=True,
    )
    graph = json.loads(raw)
    if graph.get("status") != "success":
        print(f"moon tree failed: {graph.get('error')}", file=sys.stderr)
        return 1
    if graph.get("version") not in (2, 3):
        print(
            f"Unsupported moon tree schema version: {graph.get('version')}",
            file=sys.stderr,
        )
        return 1

    nodes = graph["nodes"]
    local_ids = {
        nid for nid in graph["root"] if nodes[nid]["module"] == MODULE_NAME
    }
    failures = check_moonquic(root, nodes)

    # 1. Every local package must be classified.
    for nid in sorted(local_ids, key=lambda i: nodes[i]["rel"]):
        rel = nodes[nid]["rel"]
        if rel not in ALLOWED_LOCAL_DEPS:
            failures.append(f"Unclassified local package: {label(rel)}")

    # 2. Check direct edges.
    for edge in graph["edges"]:
        src_id = edge["from"]
        dst_id = edge["to"]
        if src_id not in local_ids:
            continue
        src_rel = nodes[src_id]["rel"]
        dst_node = nodes[dst_id]
        dst_rel = dst_node["rel"]
        dst_mod = dst_node["module"]
        is_prod = "source" in edge["kinds"]

        # 2a. Production local allowlist.
        if dst_id in local_ids and is_prod:
            allowed = ALLOWED_LOCAL_DEPS.get(src_rel, set())
            if dst_rel not in allowed:
                failures.append(
                    f"{label(src_rel)} must not import {label(dst_rel)} in production"
                )

        # 2b. `bench/*` must never be imported by any other package (even in tests).
        if dst_id in local_ids and dst_rel.startswith("bench/"):
            failures.append(
                f"{label(src_rel)} must not import benchmark package {dst_rel}"
            )

        # 2c. `testkit` must never be imported in production outside `bench/*`.
        if (
            dst_id in local_ids
            and dst_rel == "testkit"
            and is_prod
            and not src_rel.startswith("bench/")
        ):
            failures.append(
                f"{label(src_rel)} must not import testkit in production"
            )

        # 2d. `testkit` itself must stay decoupled from `server` / `cascade` / `cmd/*`.
        if src_rel == "testkit" and dst_id in local_ids:
            if dst_rel in {"server", "cascade"} or dst_rel.startswith(
                ("cmd/", "bench/")
            ):
                failures.append(
                    f"testkit must not depend on {label(dst_rel)}"
                )

        # 2e. Sans-I/O cross-target packages must stay pure (even in tests).
        if src_rel in SANS_IO_PACKAGES:
            if dst_mod in FORBIDDEN_SANS_IO_EXT_MODULES:
                failures.append(
                    f"Sans-I/O package {src_rel} must not depend on native module {dst_mod}"
                )
            if dst_id in local_ids and dst_rel not in SANS_IO_PACKAGES:
                failures.append(
                    f"Sans-I/O package {src_rel} must not depend on non-Sans-I/O package {label(dst_rel)}"
                )

    # 3. Verify `cmd/lunacast` & `cmd/lunacast-cli` full transitive production closures.
    prod_adj: dict[int, list[int]] = {}
    for edge in graph["edges"]:
        if "source" in edge["kinds"]:
            prod_adj.setdefault(edge["from"], []).append(edge["to"])

    def verify_binary_closure(entry_rel: str, extra_forbidden: set[str]) -> None:
        ids = [nid for nid in local_ids if nodes[nid]["rel"] == entry_rel]
        if len(ids) != 1:
            failures.append(f"Expected exactly one `{entry_rel}` entrypoint package")
            return
        visited: set[int] = set()
        stack = [ids[0]]
        while stack:
            cur = stack.pop()
            if cur in visited:
                continue
            visited.add(cur)
            if cur in local_ids:
                rel = nodes[cur]["rel"]
                if (
                    rel == "testkit"
                    or rel.startswith("bench/")
                    or rel in extra_forbidden
                ):
                    failures.append(
                        f"Production binary {entry_rel} must not transitively include {rel}"
                    )
            for nxt in prod_adj.get(cur, ()):
                if nxt not in visited:
                    stack.append(nxt)

    verify_binary_closure(
        "cmd/lunacast",
        {
            "archive",
            "rtmp",
            "client",
            "ffi",
            "cmd/lunacast-cli",
            "cmd/lunacast-recorder",
            "cmd/lunacast-rtmp-ingest",
        },
    )
    verify_binary_closure(
        "cmd/lunacast-cli",
        {
            "server",
            "cascade",
            "cluster",
            "archive",
            "rtmp",
            "cmd/lunacast",
            "cmd/lunacast-recorder",
            "cmd/lunacast-rtmp-ingest",
            "ffi",
        },
    )
    verify_binary_closure(
        "cmd/lunacast-recorder",
        {
            "server",
            "cascade",
            "cluster",
            "rtmp",
            "cmd/lunacast",
            "cmd/lunacast-cli",
            "cmd/lunacast-rtmp-ingest",
            "ffi",
        },
    )
    verify_binary_closure(
        "cmd/lunacast-rtmp-ingest",
        {
            "server",
            "cascade",
            "cluster",
            "archive",
            "cmd/lunacast",
            "cmd/lunacast-cli",
            "cmd/lunacast-recorder",
            "ffi",
        },
    )
    verify_binary_closure(
        "ffi",
        {
            "server",
            "cascade",
            "cluster",
            "driver",
            "client",
            "archive",
            "rtmp",
            "cmd/lunacast",
            "cmd/lunacast-cli",
            "cmd/lunacast-recorder",
            "cmd/lunacast-rtmp-ingest",
        },
    )

    # 4. Verify Sans-I/O packages do not restrict supported_targets to native-only.
    for pkg in sorted(SANS_IO_PACKAGES):
        pkg_file = (root / pkg / "moon.pkg") if pkg else (root / "moon.pkg")
        if not pkg_file.exists():
            failures.append(f"Missing moon.pkg for Sans-I/O package {label(pkg)}")
            continue
        text = pkg_file.read_text(encoding="utf-8")
        if 'supported_targets = "native"' in text:
            failures.append(
                f"Sans-I/O package {label(pkg)} must not pin supported_targets = \"native\""
            )

    # 5. Verify `moonbitlang/async` timeout & cancellation hygiene across production `.mbt` files.
    check_async_concurrency_hygiene(root, failures)

    if failures:
        print("Package boundary violations detected:", file=sys.stderr)
        for item in failures:
            print(f"  - {item}", file=sys.stderr)
        return 1

    print(
        f"Package boundaries verified for {len(local_ids)} packages "
        f"({len(SANS_IO_PACKAGES)} Sans-I/O cross-target + "
        f"{len(local_ids) - len(SANS_IO_PACKAGES)} native/bin/bench/testkit)."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
