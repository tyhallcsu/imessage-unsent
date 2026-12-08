#!/usr/bin/env bash
# D1: History detail-sheet Compact on a grouped row whose primary recovered
# sends force=false for every archive, including failed retries the daemon
# refuses (no_recovered_text). Exits 1 while the view still does that; the
# XCTest ReviewMixedGroupCompactTests replays the exact call and shows the failure.
set -uo pipefail
cd "$(dirname "$0")/../.."
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
VIEW=gui/Sources/IMUMenuBar/Views/RecoveryDetailView.swift
if grep -q 'compact(ids: compactableIds, force: !entry.recovered)' "$VIEW"; then
  swift test --package-path gui --filter ReviewMixedGroupCompactTests 2>&1 | grep -E 'error:|failed' || true
  echo "DEFECT D1 present: $VIEW passes one primary-derived force flag for mixed recovered/failed ids"
  exit 1
fi
echo "D1 call site changed"; exit 0
