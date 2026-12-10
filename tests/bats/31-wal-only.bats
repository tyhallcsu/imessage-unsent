#!/usr/bin/env bats

# recover.sh --wal-only: the daemon's low-disk mode. The archive holds no
# chat.db, and recover.sh must NOT fall back to snapshotting the live database
# itself (a full, non-clone copy) — it scans the WAL copies by GUID instead.

load helpers

@test "--wal-only recovers from the WAL copy without snapshotting chat.db" {
  local root
  root="$(imu_test_root)/wal-only"
  setup_fixture_recover_env "$root"
  mkdir -p "$IMU_TEST_WORK"
  cp "$FIXTURE_DIR/chat.db-wal" "$IMU_TEST_WORK/"

  run env \
    PATH="$IMU_TEST_BIN:$PATH" \
    HOME="$IMU_TEST_HOME" \
    "$REPO_DIR/scripts/recover.sh" \
    --handle '+15551234567' \
    --work "$IMU_TEST_WORK" \
    --wal-only --guid "$EXPECTED_GUID" \
    --json

  [ "$status" -eq 0 ]
  [ ! -e "$IMU_TEST_WORK/chat.db" ]
  local text
  text=$(printf '%s\n' "$output" | tail -n 1 | python3 -c '
import base64, json, sys
print(base64.b64decode(json.load(sys.stdin)["recovered"]["text_b64"]).decode())')
  [ "$text" = "$EXPECTED_TEXT" ]
}

@test "--wal-only with no WAL copy reports wal_checkpointed and exits 0" {
  local root
  root="$(imu_test_root)/wal-only-empty"
  setup_fixture_recover_env "$root"
  mkdir -p "$IMU_TEST_WORK"

  run env \
    PATH="$IMU_TEST_BIN:$PATH" \
    HOME="$IMU_TEST_HOME" \
    "$REPO_DIR/scripts/recover.sh" \
    --handle '+15551234567' \
    --work "$IMU_TEST_WORK" \
    --wal-only --guid "$EXPECTED_GUID" \
    --json

  [ "$status" -eq 0 ]
  [ ! -e "$IMU_TEST_WORK/chat.db" ]
  [[ "$output" == *'"failure_category": "wal_checkpointed"'* ]]
}

@test "--wal-only without --guid is rejected" {
  run "$REPO_DIR/scripts/recover.sh" --handle '+15551234567' --work "$(imu_test_root)/w" --wal-only
  [ "$status" -eq 1 ]
  [[ "$output" == *"--wal-only needs --handle, --guid and --work"* ]]
}
