#!/usr/bin/env bats

load helpers

# scripts/app_doctor.sh against an empty fake HOME — every daemon check should
# fail, but the script must exit 0 (it's a diagnostic, not a gate).
@test "app_doctor.sh exits 0 against empty fake HOME and reports failures" {
  HOME="$(imu_test_root)" run "$REPO_DIR/scripts/app_doctor.sh"

  [ "$status" -eq 0 ]
  [[ "$output" == *"imessage-unsent diagnostics"* ]]
  [[ "$output" == *"[FAIL] daemon.binary"* ]]
  [[ "$output" == *"[FAIL] daemon.plist"* ]]
  [[ "$output" == *"make daemon-install"* ]]
}

# Faked install tree: binary, plist, and recovery script all present →
# corresponding daemon checks must report PASS.
@test "app_doctor.sh reports PASS for binary/plist/scripts when faked install exists" {
  fake_home="$(imu_test_root)"
  app_support="$fake_home/Library/Application Support/imessage-unsent"
  mkdir -p "$app_support/bin" "$app_support/scripts" "$app_support/archives"
  mkdir -p "$fake_home/Library/LaunchAgents"
  printf '#!/bin/sh\nexit 0\n' > "$app_support/bin/imu-watcher"
  chmod +x "$app_support/bin/imu-watcher"
  printf '#!/bin/sh\nexit 0\n' > "$app_support/scripts/recover.sh"
  chmod +x "$app_support/scripts/recover.sh"
  : > "$fake_home/Library/LaunchAgents/com.imu.watcher.plist"

  HOME="$fake_home" run "$REPO_DIR/scripts/app_doctor.sh"

  [ "$status" -eq 0 ]
  [[ "$output" == *"[PASS] daemon.binary"* ]]
  [[ "$output" == *"[PASS] daemon.plist"* ]]
  [[ "$output" == *"[PASS] daemon.scripts"* ]]
  # archives dir is present and empty → INFO with "0 entries"
  [[ "$output" == *"[INFO] archive.dir"* ]]
  [[ "$output" == *"0 entries"* ]]
}

# The diagnostic must not include any chat.db content or config secrets, even
# when those files are present in the fake home. We check for a stable marker
# string we plant ourselves.
@test "app_doctor.sh never prints config or message content" {
  fake_home="$(imu_test_root)"
  mkdir -p "$fake_home/.config/imessage-unsent"
  echo 'webhook_url = "https://example.com/SECRET-MARKER-DO-NOT-LEAK"' > "$fake_home/.config/imessage-unsent/config.toml"

  HOME="$fake_home" run "$REPO_DIR/scripts/app_doctor.sh"

  [ "$status" -eq 0 ]
  [[ "$output" != *"SECRET-MARKER-DO-NOT-LEAK"* ]]
}

# --- daemon.version / archives.size / disk.free (parity with the GUI) ---

_fake_watcher() {
  # $1 = fake home, $2 = body of the --version branch
  local bin_dir="$1/Library/Application Support/imessage-unsent/bin"
  mkdir -p "$bin_dir"
  printf '#!/bin/sh\n# usage: imu-watcher [--version | --help | --self-test]\n%s\n' "$2" > "$bin_dir/imu-watcher"
  chmod +x "$bin_dir/imu-watcher"
}

@test "app_doctor.sh warns when the installed daemon is older than expected" {
  fake_home="$(imu_test_root)"
  _fake_watcher "$fake_home" 'echo 0.5.0'

  HOME="$fake_home" IMU_DOCTOR_EXPECTED_DAEMON_VERSION=0.6.2 run "$REPO_DIR/scripts/app_doctor.sh"

  [ "$status" -eq 0 ]
  [[ "$output" == *"[WARN] daemon.version"* ]]
  [[ "$output" == *"v0.5.0 is older than v0.6.2"* ]]
  [[ "$output" == *"make daemon-install"*"Full Disk Access"* ]]
}

@test "app_doctor.sh passes daemon.version for an equal daemon" {
  fake_home="$(imu_test_root)"
  _fake_watcher "$fake_home" 'echo 0.10.0'

  HOME="$fake_home" IMU_DOCTOR_EXPECTED_DAEMON_VERSION=v0.10 run "$REPO_DIR/scripts/app_doctor.sh"

  [ "$status" -eq 0 ]
  [[ "$output" == *"[PASS] daemon.version"* ]]
}

@test "app_doctor.sh warns when the installed daemon is newer than expected" {
  fake_home="$(imu_test_root)"
  _fake_watcher "$fake_home" 'echo 0.10.0'

  HOME="$fake_home" IMU_DOCTOR_EXPECTED_DAEMON_VERSION=0.9.1 run "$REPO_DIR/scripts/app_doctor.sh"

  [ "$status" -eq 0 ]
  [[ "$output" == *"[WARN] daemon.version"* ]]
  [[ "$output" == *"v0.10.0 is newer than v0.9.1"* ]]
  [[ "$output" == *"latest release"* ]]
}

@test "app_doctor.sh defaults the expected version to the repo's imuDaemonVersion" {
  fake_home="$(imu_test_root)"
  expected="$(sed -n 's/^public let imuDaemonVersion = "\(.*\)"$/\1/p' "$REPO_DIR/daemon/Sources/IMUCore/Version.swift")"
  _fake_watcher "$fake_home" "echo $expected"

  HOME="$fake_home" run "$REPO_DIR/scripts/app_doctor.sh"

  [ "$status" -eq 0 ]
  [[ "$output" == *"[PASS] daemon.version"*"expected v$expected"* ]]
}

@test "app_doctor.sh never executes a pre-#141 daemon binary for its version" {
  fake_home="$(imu_test_root)"
  bin_dir="$fake_home/Library/Application Support/imessage-unsent/bin"
  mkdir -p "$bin_dir"
  printf '#!/bin/sh\ntouch "%s/executed"\necho 0.1.0\n' "$fake_home" > "$bin_dir/imu-watcher"
  chmod +x "$bin_dir/imu-watcher"

  HOME="$fake_home" IMU_DOCTOR_EXPECTED_DAEMON_VERSION=0.6.2 run "$REPO_DIR/scripts/app_doctor.sh"

  [ "$status" -eq 0 ]
  [[ "$output" == *"[WARN] daemon.version"*"predates --version"* ]]
  [ ! -e "$fake_home/executed" ]
}

@test "app_doctor.sh archives.size: pass under, warn over the threshold" {
  fake_home="$(imu_test_root)"
  archives="$fake_home/Library/Application Support/imessage-unsent/archives/a1"
  mkdir -p "$archives"
  dd if=/dev/zero of="$archives/blob" bs=1024 count=256 2>/dev/null

  HOME="$fake_home" run "$REPO_DIR/scripts/app_doctor.sh"
  [[ "$output" == *"[PASS] archives.size"* ]]

  HOME="$fake_home" IMU_DOCTOR_ARCHIVE_WARN_KB=64 run "$REPO_DIR/scripts/app_doctor.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"[WARN] archives.size"* ]]
  [[ "$output" == *"Open History and use Compact all"* ]]
}

@test "app_doctor.sh archives.size default threshold is 5 GiB" {
  grep -q 'IMU_DOCTOR_ARCHIVE_WARN_KB:-5242880}' "$REPO_DIR/scripts/app_doctor.sh"
}

@test "app_doctor.sh disk.free: pass, warn, fail" {
  fake_home="$(imu_test_root)"

  HOME="$fake_home" IMU_DOCTOR_FREE_WARN_KB=2 IMU_DOCTOR_FREE_FAIL_KB=1 run "$REPO_DIR/scripts/app_doctor.sh"
  [[ "$output" == *"[PASS] disk.free"* ]]

  HOME="$fake_home" IMU_DOCTOR_FREE_WARN_KB=999999999999 IMU_DOCTOR_FREE_FAIL_KB=1 run "$REPO_DIR/scripts/app_doctor.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"[WARN] disk.free"* ]]

  HOME="$fake_home" IMU_DOCTOR_FREE_WARN_KB=999999999999 IMU_DOCTOR_FREE_FAIL_KB=999999999998 run "$REPO_DIR/scripts/app_doctor.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"[FAIL] disk.free"* ]]
  [[ "$output" == *"Free up disk space."* ]]
}
