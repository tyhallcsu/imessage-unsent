#!/usr/bin/env bash
# D1: the failed-archive confirmation dialog still promises to "free" the full
# logical (du-style) size, unlabelled, though #190 requires GUI size surfaces to
# be labelled logical / "up to". Exits non-zero while the defect exists.
set -u
f=gui/Sources/IMUMenuBar/Views/HistoryWindow.swift
if grep -nE 'to free \\\(Self\.formatBytes' "$f"; then
  echo "FAIL: unqualified 'to free <logical bytes>' in $f" >&2
  exit 1
fi
echo OK
