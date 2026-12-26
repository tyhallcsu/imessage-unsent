#!/usr/bin/env bash
# Run locally the checks .github/workflows/ci.yml runs, minus the ones that need
# heavy toolchains. Usage: bash scripts/ci_local.sh   (exit 0 = all ran checks passed)
#
# Mirrored from CI:   shellcheck, python-check (ruff + py_compile), fixture rebuild
#                     determinism, pytest, bats, README internal-link check.
# Skipped on purpose:
#   - workflow-lint (actionlint via docker, zizmor via pipx): needs docker/network.
#   - swift build/test for daemon/ and gui/: needs full Xcode and is slow; run
#     `swift test --package-path daemon|gui` by hand when touching Swift.
# Tools that are not installed (shellcheck, ruff, bats, pytest) are reported as
# SKIP rather than failing, so the script stays usable on a bare machine.
set -euo pipefail

cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

fails=0
step() { printf '\n==> %s\n' "$1"; }
skip() { printf 'SKIP: %s\n' "$1"; }
run() { if ! "$@"; then printf 'FAIL: %s\n' "$*"; fails=$((fails + 1)); fi; }

step "bash -n on shell sources"
for f in scripts/*.sh scripts/lib/*.sh script/*.sh tests/fixtures/*.sh; do
  [ -f "$f" ] && run bash -n "$f"
done

step "shellcheck (make shellcheck)"
if command -v shellcheck >/dev/null 2>&1; then
  run make --no-print-directory shellcheck
else
  skip "shellcheck not installed"
fi

step "python-check (ruff + py_compile)"
if command -v ruff >/dev/null 2>&1 || python3 -m ruff --version >/dev/null 2>&1; then
  if command -v ruff >/dev/null 2>&1; then ruff_cmd=(ruff); else ruff_cmd=(python3 -m ruff); fi
  # shellcheck disable=SC2046
  run "${ruff_cmd[@]}" check $(git ls-files 'scripts/*.py' 'scripts/lib/*.py' 'tests/python/*.py')
else
  skip "ruff not installed (CI installs it)"
fi
# py_compile into a throwaway dir so no __pycache__ lands in the tree
pyc_dir="$(mktemp -d)"
trap 'rm -rf "$pyc_dir"' EXIT
while IFS= read -r f; do
  run env PYTHONPYCACHEPREFIX="$pyc_dir" python3 -m py_compile "$f"
done < <(git ls-files 'scripts/*.py' 'scripts/lib/*.py' 'tests/python/*.py')

step "fixture rebuild must match committed bytes"
run make --no-print-directory fixture
run git diff --exit-code -- tests/fixtures/

step "pytest (tests/python)"
if python3 -m pytest --version >/dev/null 2>&1; then
  run python3 -m pytest -q -p no:cacheprovider tests/python
else
  skip "pytest not installed"
fi

step "bats (tests/bats)"
if command -v bats >/dev/null 2>&1; then
  run bats tests/bats
else
  skip "bats not installed"
fi

step "README internal links"
while IFS= read -r line; do
  target="${line#*](}"; target="${target%%)*}"
  case "$target" in
    http*|\#*|mailto:*) continue ;;
  esac
  file="${target%%#*}"; file="${file%%\?*}"
  [ -e "$file" ] || { echo "Broken link: $target"; fails=$((fails + 1)); }
done < <(grep -oE '\]\([^)]+\)' README.md)

echo
if [ "$fails" -ne 0 ]; then
  echo "ci_local: $fails check(s) FAILED"
  exit 1
fi
echo "ci_local: all checks passed"
