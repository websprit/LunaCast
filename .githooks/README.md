# Git Hooks

## Pre-commit Hook

The tracked pre-commit hook runs these checks in strict fail-fast order:

```sh
# 1. Pre-check: reject unstaged tracked diffs or untracked MoonBit inputs + verify `moon` in PATH
python3 scripts/check_package_boundaries.py
python3 scripts/check_deploy_manifests.py
moon check --target native --deny-warn
moon check --target wasm-gc --deny-warn . cid webtransport_h3 moqt/wire moqt/session loc msf relay sfu wasm_sdk
# plus docs/architecture.md <-> docs/architecture.zh-CN.md line-count parity check
moon fmt
moon info --target native
# 2. Post-check: re-verify no unstaged diffs or untracked MoonBit inputs were introduced
git diff --cached --check
```

### Enable Locally

Git does not activate repository hooks automatically on clone. Enable them once per clone:

```sh
chmod +x .githooks/pre-commit
git config --local core.hooksPath .githooks
```

### Index Safety

Stage all tracked changes and new MoonBit inputs before running `git commit`. The hook rejects unstaged tracked diffs and untracked `.mbt` / `.mbt.md` / `.mbti` / `moon.pkg(.json)` / `moon.mod(.json)` files both before and after running `moon fmt` / `moon info`. If formatting or `.mbti` generation modifies any file, the commit stops so you can inspect and stage the update explicitly.
