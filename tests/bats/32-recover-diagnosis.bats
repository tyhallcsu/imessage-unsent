#!/usr/bin/env bats

# recover.sh diagnosis honesty:
#   - vectors.wal.history_scanned reports how many wal-history/ snapshots were
#     searched, and a miss after searching them is wal_buffer_miss rather than
#     wal_checkpointed;
#   - a WAL candidate that is only U+FFFC (an attachment-only body) is
#     attachment_only, never recovered text and never "unknown";
#   - a --work dir holding a bare WAL-mode chat.db (no -wal / -shm) opens.
# All data is synthetic: the checked-in fixture plus hand-built byte files.

load helpers

# A WAL-mode chat.db with the fixture's rows checkpointed in and no -wal/-shm
# beside it — the shape that used to die at step [1] with SQLite error 14.
build_bare_chatdb() {
  local destination="${1:?usage: build_bare_chatdb <dir>}"
  mkdir -p "$destination"
  cp "$FIXTURE_DIR/chat.db" "$FIXTURE_DIR/chat.db-wal" "$destination/"
  python3 - "$destination/chat.db" <<'PY'
import sqlite3
import sys

conn = sqlite3.connect(sys.argv[1])
conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
conn.close()
PY
  rm -f "$destination/chat.db-wal" "$destination/chat.db-shm"
}

# A byte file shaped like a WAL frame for <guid>: the GUID, then <body>, then
# the attributedBody typedstream marker that terminates the text column.
# <body> takes Python escapes (e.g. '\uFFFC'): bash 3.2 has no $'\u...'.
write_synthetic_wal() {
  local path="${1:?usage: write_synthetic_wal <path> <guid> <body>}"
  local guid="${2:?}"
  local body="${3-}"
  python3 - "$path" "$guid" "$body" <<'PY'
import sys

path, guid, body = sys.argv[1], sys.argv[2], sys.argv[3]
body = body.encode("ascii").decode("unicode_escape")
data = b"\x00" * 64 + guid.encode() + b"\x01" + body.encode("utf-8")
data += b"\x04\x0bstreamtyped" + b"\x00" * 64
open(path, "wb").write(data)
PY
}

# A wal-history snapshot that never held the row (GUID absent).
write_unrelated_wal() {
  local path="${1:?usage: write_unrelated_wal <path>}"
  printf 'synthetic wal-history snapshot without the target row\n' > "$path"
}

run_recover() {
  run env \
    PATH="$IMU_TEST_BIN:$PATH" \
    HOME="$IMU_TEST_HOME" \
    "$REPO_DIR/scripts/recover.sh" \
    --handle '+15551234567' \
    --work "$IMU_TEST_WORK" \
    --json "$@"
}

json_field() {
  printf '%s\n' "$output" | tail -n 1 | python3 -c '
import json, sys
value = json.load(sys.stdin)
for key in sys.argv[1].split("."):
    value = value[int(key)] if isinstance(value, list) else value[key]
print(json.dumps(value) if isinstance(value, (dict, list, bool)) or value is None else value)' "$1"
}

@test "bare WAL-mode chat.db (no -wal/-shm) in --work opens and resolves the handle" {
  local root
  root="$(imu_test_root)/bare"
  setup_fixture_recover_env "$root"
  build_bare_chatdb "$IMU_TEST_WORK"
  # Header bytes 18/19 == 2: still a WAL-mode database.
  [ "$(python3 -c 'import sys; print(open(sys.argv[1], "rb").read()[18:20].hex())' "$IMU_TEST_WORK/chat.db")" = "0202" ]

  run_recover

  [ "$status" -eq 0 ]
  [[ "$output" != *"unable to open database file"* ]]
  [[ "$output" == *"-> handle.ROWID = "* ]]
  [ "$(json_field candidate.guid)" = "$EXPECTED_GUID" ]
  [[ "$output" == *"opening it immutable"* ]]
}

@test "no live WAL and no wal-history: wal_checkpointed, history_scanned 0" {
  local root
  root="$(imu_test_root)/no-history"
  setup_fixture_recover_env "$root"
  build_bare_chatdb "$IMU_TEST_WORK"

  run_recover

  [ "$status" -eq 0 ]
  [ "$(json_field vectors.wal.history_scanned)" = "0" ]
  [ "$(json_field recovered.failure_category)" = "wal_checkpointed" ]
}

@test "wal-history scanned without a usable candidate: wal_buffer_miss with the count" {
  local root
  root="$(imu_test_root)/buffer-miss"
  setup_fixture_recover_env "$root"
  build_bare_chatdb "$IMU_TEST_WORK"
  mkdir -p "$IMU_TEST_WORK/wal-history"
  write_unrelated_wal "$IMU_TEST_WORK/wal-history/1.db-wal"
  write_unrelated_wal "$IMU_TEST_WORK/wal-history/2.db-wal"
  write_unrelated_wal "$IMU_TEST_WORK/wal-history/3.db-wal"

  run_recover

  [ "$status" -eq 0 ]
  [[ "$output" == *"wal-history scan: 3 snapshot(s)"* ]]
  [ "$(json_field vectors.wal.history_scanned)" = "3" ]
  [ "$(json_field recovered.failure_category)" = "wal_buffer_miss" ]
}

@test "wal-history holding the pre-retract frame still recovers, history_scanned 1" {
  local root
  root="$(imu_test_root)/buffer-hit"
  setup_fixture_recover_env "$root"
  build_bare_chatdb "$IMU_TEST_WORK"
  mkdir -p "$IMU_TEST_WORK/wal-history"
  cp "$FIXTURE_DIR/chat.db-wal" "$IMU_TEST_WORK/wal-history/1.db-wal"

  run_recover

  [ "$status" -eq 0 ]
  [ "$(json_field vectors.wal.history_scanned)" = "1" ]
  local text
  text=$(json_field recovered.text_b64 | python3 -c 'import base64, sys; print(base64.b64decode(sys.stdin.read()).decode())')
  [ "$text" = "$EXPECTED_TEXT" ]
}

@test "--wal-only reports history_scanned and wal_buffer_miss" {
  local root
  root="$(imu_test_root)/wal-only-buffer-miss"
  setup_fixture_recover_env "$root"
  mkdir -p "$IMU_TEST_WORK/wal-history"
  write_unrelated_wal "$IMU_TEST_WORK/wal-history/1.db-wal"
  write_unrelated_wal "$IMU_TEST_WORK/wal-history/2.db-wal"

  run_recover --wal-only --guid "$EXPECTED_GUID"

  [ "$status" -eq 0 ]
  [ ! -e "$IMU_TEST_WORK/chat.db" ]
  [ "$(json_field vectors.wal.history_scanned)" = "2" ]
  [ "$(json_field recovered.failure_category)" = "wal_buffer_miss" ]
}

@test "U+FFFC-only WAL candidate is attachment_only and never recovered text" {
  local root
  root="$(imu_test_root)/attachment-only"
  setup_fixture_recover_env "$root"
  mkdir -p "$IMU_TEST_WORK"
  write_synthetic_wal "$IMU_TEST_WORK/chat.db-wal" "$EXPECTED_GUID" '\uFFFC\uFFFC'

  run_recover --wal-only --guid "$EXPECTED_GUID"

  [ "$status" -eq 0 ]
  [ "$(json_field vectors.wal.hit)" = "true" ]
  [ "$(json_field vectors.wal.candidates.0.human_readable)" = "false" ]
  [ "$(json_field vectors.wal.candidates.0.selected_for_recovery)" = "false" ]
  [ "$(json_field recovered.text_b64)" = "null" ]
  [ "$(json_field recovered.failure_category)" = "attachment_only" ]
}

@test "U+FFFC-only candidate in wal-history beats wal_buffer_miss (full path)" {
  local root
  root="$(imu_test_root)/attachment-only-history"
  setup_fixture_recover_env "$root"
  build_bare_chatdb "$IMU_TEST_WORK"
  mkdir -p "$IMU_TEST_WORK/wal-history"
  write_synthetic_wal "$IMU_TEST_WORK/wal-history/1.db-wal" "$EXPECTED_GUID" '\uFFFC \uFFFC\n'
  write_unrelated_wal "$IMU_TEST_WORK/wal-history/2.db-wal"

  run_recover

  [ "$status" -eq 0 ]
  [ "$(json_field vectors.wal.history_scanned)" = "2" ]
  [ "$(json_field recovered.text_b64)" = "null" ]
  [ "$(json_field recovered.failure_category)" = "attachment_only" ]
}

@test "a real-text candidate next to a U+FFFC one is recovered, not attachment_only" {
  local root
  root="$(imu_test_root)/mixed"
  setup_fixture_recover_env "$root"
  mkdir -p "$IMU_TEST_WORK/wal-history"
  write_synthetic_wal "$IMU_TEST_WORK/chat.db-wal" "$EXPECTED_GUID" '\uFFFC'
  write_synthetic_wal "$IMU_TEST_WORK/wal-history/1.db-wal" "$EXPECTED_GUID" "synthetic caption text"

  run_recover --wal-only --guid "$EXPECTED_GUID"

  [ "$status" -eq 0 ]
  [ "$(json_field recovered.source)" = "wal" ]
  [[ "$(printf '%s\n' "$output" | tail -n 1)" != *'"failure_category"'* ]]
}

# A ~5.8K-char synthetic row whose record spills onto SQLite overflow pages
# (tests/python/synthetic_overflow_wal.py builds it with lorem filler).
write_overflow_wal() {
  local dir="${1:?usage: write_overflow_wal <dir> <guid> [extra builder args...]}"
  local guid="${2:?}"
  shift 2
  python3 "$REPO_DIR/tests/python/synthetic_overflow_wal.py" --out "$dir" --guid "$guid" "$@"
}

@test "--wal-only: a row on a complete overflow chain is recovered in full" {
  local root expected text
  root="$(imu_test_root)/overflow-followed"
  setup_fixture_recover_env "$root"
  expected=$(write_overflow_wal "$IMU_TEST_WORK" "$EXPECTED_GUID")

  run_recover --wal-only --guid "$EXPECTED_GUID"

  [ "$status" -eq 0 ]
  text=$(json_field recovered.text_b64 | python3 -c 'import base64, sys; print(base64.b64decode(sys.stdin.read()).decode())')
  [ "$text" = "$expected" ]
  [ "${#text}" -eq 5800 ]
}

@test "--wal-only: overflow chain page missing from the WAL is overflow_unfollowed" {
  local root
  root="$(imu_test_root)/overflow-unfollowed"
  setup_fixture_recover_env "$root"
  write_overflow_wal "$IMU_TEST_WORK" "$EXPECTED_GUID" --drop-chain-page 1 >/dev/null

  run_recover --wal-only --guid "$EXPECTED_GUID"

  [ "$status" -eq 0 ]
  [ "$(json_field recovered.text_b64)" = "null" ]
  [ "$(json_field recovered.failure_category)" = "overflow_unfollowed" ]
  [[ "$output" == *"overflow chain no WAL copy could complete"* ]]
}

@test "overflow_unfollowed wins over wal_buffer_miss when history was scanned too" {
  local root
  root="$(imu_test_root)/overflow-unfollowed-history"
  setup_fixture_recover_env "$root"
  mkdir -p "$IMU_TEST_WORK/wal-history"
  write_overflow_wal "$IMU_TEST_WORK" "$EXPECTED_GUID" --drop-chain-page 0 >/dev/null
  write_unrelated_wal "$IMU_TEST_WORK/wal-history/1.db-wal"

  run_recover --wal-only --guid "$EXPECTED_GUID"

  [ "$status" -eq 0 ]
  [ "$(json_field vectors.wal.history_scanned)" = "1" ]
  [ "$(json_field recovered.failure_category)" = "overflow_unfollowed" ]
}
