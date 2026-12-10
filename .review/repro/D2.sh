#!/usr/bin/env bash
# D2: #190 asks for the clone/du-vs-df gotcha in CLAUDE.md "Common gotchas"
# (where agents look first) and in docs/recovery-vectors.md. Neither is updated.
set -u
rc=0
awk '/^## Common gotchas/{s=1;next} /^## /{s=0} s' CLAUDE.md | grep -qiE 'clonefile|\bdf\b' \
  || { echo "FAIL: CLAUDE.md Common gotchas lacks clonefile/df note" >&2; rc=1; }
grep -qiE 'clonefile|logical size' docs/recovery-vectors.md \
  || { echo "FAIL: docs/recovery-vectors.md lacks clone/logical-size note" >&2; rc=1; }
[ $rc -eq 0 ] && echo OK
exit $rc
