#!/usr/bin/env bash
# PR #205 D1: after adding walBufferMiss.shortReason, the GUI suite is still red:
# HistoryGroupingTests.testRowTitleUsesShortReasonForEachCategory asserts its
# expected map covers every RecoveryFailureCategory case and omits walBufferMiss.
# Exits non-zero while the GUI test suite fails on that test.
set -euo pipefail
cd "$(dirname "$0")/../.."
DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}" \
  swift test --package-path gui \
  --filter 'IMUMenuBarCoreTests.HistoryGroupingTests/testRowTitleUsesShortReasonForEachCategory'
