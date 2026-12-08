#!/usr/bin/env bash
# scripts/lib/wal.sh — Vector 4: extract pre-retract UTF-8 from chat.db-wal.
# Part of the modular library refactor — see issue #2.

[[ -n "${IMU_LIB_WAL:-}" ]] && return
IMU_LIB_WAL=1

set -uo pipefail

# imu_extract_from_wal <wal_path> <guid>
#
# Searches <wal_path> for byte occurrences of <guid> (36-byte ASCII). For each
# message-row hit it extracts the inline `text` column (exact length from the
# SQLite record header when it can be located, else the bytes up to the
# typedstream magic b'\x04\x0bstreamtyped') and the NSString inside
# `attributedBody`. Returns TSV on stdout:
#   <wal_offset>\t<text_length>\t<text>
# One line per distinct candidate. Empty stdout = no candidates.
#
# See README "Why the WAL vector works" for the byte-level rationale.
#
imu_extract_from_wal() {
  local wal_path="${1:?usage: imu_extract_from_wal <wal_path> <guid>}"
  local guid="${2:?usage: imu_extract_from_wal <wal_path> <guid>}"
  local lib_dir
  lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  python3 "$lib_dir/wal_extract.py" "$wal_path" "$guid"
}

imu_extract_from_wal_json() {
  local wal_path="${1:?usage: imu_extract_from_wal_json <wal_path> <guid>}"
  local guid="${2:?usage: imu_extract_from_wal_json <wal_path> <guid>}"
  local lib_dir
  lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  python3 "$lib_dir/wal_extract.py" --json "$wal_path" "$guid"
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
