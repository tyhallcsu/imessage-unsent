#!/usr/bin/env bash
# D3: #190 requires every GUI surface that reports archive size to be df-sourced
# or explicitly labelled logical. The History "Disk" summary total and the
# per-row archive size (whose tooltip says "Archive size on disk") are still
# unlabelled clone-inflated sizes. Exits non-zero while either is unlabelled.
set -u
rc=0
h=gui/Sources/IMUMenuBar/Views/HistoryWindow.swift
r=gui/Sources/IMUMenuBar/Views/RecoveryRowView.swift
line=$(grep -n 'summaryItem(label: "Disk"' "$h")
if [ -n "$line" ]; then
  n=${line%%:*}
  sed -n "${n},$((n+2))p" "$h" | grep -qiE 'logical|up to' \
    || { echo "FAIL: $h:$n History \"Disk\" total shown with no logical/up-to label" >&2; rc=1; }
fi
if grep -n 'Archive size on disk' "$r" | grep -viqE 'logical|up to'; then
  echo "FAIL: $r row tooltip calls the clone-inflated size 'Archive size on disk' without a logical label" >&2; rc=1
fi
[ $rc -eq 0 ] && echo OK
exit $rc
