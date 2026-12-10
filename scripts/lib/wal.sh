#!/usr/bin/env bash
# scripts/lib/wal.sh — Vector 4: extract pre-retract UTF-8 from chat.db-wal.
# Part of the modular library refactor — see issue #2.

[[ -n "${IMU_LIB_WAL:-}" ]] && return
IMU_LIB_WAL=1

set -uo pipefail

# imu_extract_from_wal <wal_path> <guid> [fallback_db]
#
# Searches <wal_path> for byte occurrences of <guid> (36-byte ASCII). For each
# message-row hit it extracts the inline `text` column (exact length from the
# SQLite record header when it can be located, else the bytes up to the
# typedstream magic b'\x04\x0bstreamtyped') and the NSString inside
# `attributedBody`. Returns TSV on stdout:
#   <wal_offset>\t<text_length>\t<text>
# One line per distinct candidate. Empty stdout = no candidates.
#
# Records that spill onto SQLite overflow pages are reassembled by following
# the chain through the WAL's other frames; [fallback_db] (the archived
# chat.db snapshot, optional) supplies chain pages no frame holds.
#
# See README "Why the WAL vector works" for the byte-level rationale.
#
imu_extract_from_wal() {
  local wal_path="${1:?usage: imu_extract_from_wal <wal_path> <guid>}"
  local guid="${2:?usage: imu_extract_from_wal <wal_path> <guid>}"
  local fallback_db="${3:-}"
  local lib_dir
  local -a extra=()
  lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  [[ -n "$fallback_db" && -f "$fallback_db" ]] && extra+=(--db "$fallback_db")
  python3 "$lib_dir/wal_extract.py" ${extra[@]+"${extra[@]}"} "$wal_path" "$guid"
}

# imu_extract_from_wal_json <wal_path> <guid> [fallback_db] [stats_json]
#
# JSON array of candidates on stdout. [stats_json] receives the scan counters
# (see `_new_stats` in wal_extract.py), read back by imu_wal_overflow_unfollowed.
imu_extract_from_wal_json() {
  local wal_path="${1:?usage: imu_extract_from_wal_json <wal_path> <guid> [fallback_db] [stats_json]}"
  local guid="${2:?usage: imu_extract_from_wal_json <wal_path> <guid> [fallback_db] [stats_json]}"
  local fallback_db="${3:-}"
  local stats_json="${4:-}"
  local lib_dir
  local -a extra=()
  lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  [[ -n "$fallback_db" && -f "$fallback_db" ]] && extra+=(--db "$fallback_db")
  [[ -n "$stats_json" ]] && extra+=(--stats-json "$stats_json")
  python3 "$lib_dir/wal_extract.py" --json ${extra[@]+"${extra[@]}"} "$wal_path" "$guid"
}

# imu_wal_overflow_unfollowed <stats_json> <wal_json>
#
# Prints 1 when the scan found the message row but emitted no candidate and at
# least one value sat on an overflow chain it could not complete
# (`overflow_unfollowed` > 0 in <stats_json>, <wal_json> an empty array);
# else 0. recover.sh maps 1 to failure_category `overflow_unfollowed`.
imu_wal_overflow_unfollowed() {
  local stats_json="${1:?usage: imu_wal_overflow_unfollowed <stats_json> <wal_json>}"
  local wal_json="${2:?usage: imu_wal_overflow_unfollowed <stats_json> <wal_json>}"
  python3 - "$stats_json" "$wal_json" <<'PY' 2>/dev/null || printf '0\n'
import json
import sys

try:
    stats = json.load(open(sys.argv[1]))
    candidates = json.load(open(sys.argv[2]))
except (OSError, ValueError):
    print(0)
    raise SystemExit(0)
print(1 if stats.get("overflow_unfollowed", 0) > 0 and not candidates else 0)
PY
}

# imu_count_wal_history <dir>
#
# Number of *.db-wal snapshots in a wal-history/ buffer dir (0 when absent).
# Feeds recovery.json `vectors.wal.history_scanned`, so a reader can tell a
# checkpointed WAL with no buffer from one where the buffer was searched too.
imu_count_wal_history() {
  local dir="${1:?usage: imu_count_wal_history <dir>}"
  [[ -d "$dir" ]] || { printf '0\n'; return; }
  find "$dir" -maxdepth 1 -type f -name '*.db-wal' 2>/dev/null | wc -l | tr -d ' '
}
