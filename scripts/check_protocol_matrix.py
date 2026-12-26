#!/usr/bin/env python3
"""Validate `docs/protocol-matrix.json` schema and verify every bound test declaration by regex."""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MATRIX = ROOT / "docs" / "protocol-matrix.json"
REQUIRED_TOP = {"schema_version", "baseline_commit", "protocols"}
VALID_STATUSES = {"implemented", "partial", "planned"}
VALID_IETF_STATUSES = {"standard", "wg-draft", "individual-draft", "project-defined"}


def fail(message: str) -> None:
    print(f"protocol matrix error: {message}", file=sys.stderr)
    raise SystemExit(1)


def verify_test_marker(path: Path, marker: str, reference: str) -> None:
    text = path.read_text(encoding="utf-8")
    escaped = re.escape(marker)
    suffix = path.suffix
    if suffix == ".mbt":
        # Match actual MoonBit test declarations (`test "..."` or `async test "..."`), never comments.
        pattern = re.compile(
            rf'^\s*(?:async\s+)?test\s+"[^"]*{escaped}[^"]*"',
            re.MULTILINE,
        )
    elif suffix == ".mbtx" and path.name == "imquic_control.mbtx":
        # Bind end-to-end claims to named stages actually scheduled in each release round.
        stages = re.search(
            r"^let release_stages : Array\[String\] = \[\n(.*?)^\]",
            text,
            re.MULTILINE | re.DOTALL,
        )
        if not stages or not re.search(r"^\s*if !suite\(prefix, base, release_stages, cpu\)", text, re.M):
            fail("release suite missing or not scheduled")
        text = stages.group(1)
        pattern = re.compile(rf'(?:^|,)\s*"{escaped}"\s*(?:,|$)', re.MULTILINE)
    elif suffix in (".mjs", ".js"):
        # Match explicit `[PASS]` assertions or test function declarations in JS verification scripts.
        pattern = re.compile(
            rf'(?:console\.log\(\s*["\']\[PASS\][^"\']*{escaped}[^"\']*["\']|^\s*(?:async\s+)?function\s+[^\n(]*{escaped})',
            re.MULTILINE,
        )
    elif suffix == ".py":
        pattern = re.compile(
            rf'^\s*(?:async\s+)?def\s+test_[^\n(]*{escaped}|CHROME_SUITE[^\n]*{escaped}',
            re.MULTILINE,
        )
    else:
        fail(f"unsupported bound test file extension for {reference}")

    if not pattern.search(text):
        fail(f"bound test declaration not matched by regex: {reference}")


def check_reference(reference: str) -> None:
    if "::" in reference:
        relative, marker = reference.split("::", 1)
    else:
        relative, marker = reference, None
    path = ROOT / relative
    if not path.is_file():
        fail(f"missing bound test file: {reference}")
    if marker is not None:
        if not marker.strip():
            fail(f"empty test marker in reference: {reference}")
        verify_test_marker(path, marker, reference)


def main() -> int:
    try:
        data = json.loads(MATRIX.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        fail(f"cannot read valid JSON: {exc}")

    if not isinstance(data, dict) or not REQUIRED_TOP <= data.keys():
        fail("top-level keys must include schema_version, baseline_commit, protocols")
    if data["schema_version"] != 1:
        fail(f"unsupported schema_version: {data['schema_version']!r}")
    if not isinstance(data["baseline_commit"], str) or not data["baseline_commit"].strip():
        fail("baseline_commit must be a non-empty string")

    protocols = data["protocols"]
    if not isinstance(protocols, list) or not protocols:
        fail("protocols must be a non-empty array")

    seen_ids: set[str] = set()
    total_caps = 0
    total_refs = 0
    for proto in protocols:
        if not isinstance(proto, dict):
            fail("each protocol entry must be an object")
        for key in ("id", "spec", "ietf_status", "capabilities", "intentional_non_goals"):
            if key not in proto or not proto[key]:
                fail(f"protocol {proto.get('id', '<unknown>')} lacks non-empty {key}")
        pid = proto["id"]
        if pid in seen_ids:
            fail(f"duplicate protocol id: {pid}")
        seen_ids.add(pid)
        if proto["ietf_status"] not in VALID_IETF_STATUSES:
            fail(f"invalid ietf_status in {pid}: {proto['ietf_status']!r}")
        if not isinstance(proto["intentional_non_goals"], list):
            fail(f"intentional_non_goals must be an array in {pid}")
        caps = proto["capabilities"]
        if not isinstance(caps, list) or not caps:
            fail(f"capabilities must be a non-empty array in {pid}")
        for cap in caps:
            total_caps += 1
            if not isinstance(cap, dict):
                fail(f"invalid capability entry in {pid}")
            for key in ("feature", "section", "status", "bound_tests"):
                if key not in cap or not cap[key]:
                    fail(f"capability in {pid} lacks non-empty {key}")
            if cap["status"] not in VALID_STATUSES:
                fail(f"invalid status in {pid}: {cap['status']!r}")
            refs = cap["bound_tests"]
            if not isinstance(refs, list) or not refs:
                fail(f"bound_tests must be a non-empty array in {pid}")
            for ref in refs:
                if not isinstance(ref, str) or not ref.strip():
                    fail(f"invalid bound_tests entry in {pid}")
                check_reference(ref)
                total_refs += 1

    en_doc = ROOT / "docs" / "protocol-matrix.md"
    zh_doc = ROOT / "docs" / "protocol-matrix.zh-CN.md"
    if not en_doc.is_file() or not zh_doc.is_file():
        fail("both docs/protocol-matrix.md and docs/protocol-matrix.zh-CN.md must exist")
    en_lines = len(en_doc.read_text(encoding="utf-8").splitlines())
    zh_lines = len(zh_doc.read_text(encoding="utf-8").splitlines())
    if en_lines != zh_lines:
        fail(
            f"protocol-matrix.md ({en_lines} lines) and protocol-matrix.zh-CN.md ({zh_lines} lines) line counts differ"
        )

    print(
        f"Protocol matrix verified: {len(protocols)} protocols, {total_caps} capabilities, "
        f"{total_refs} regex-checked bound tests."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
