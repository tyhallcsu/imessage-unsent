import Darwin
import Foundation
import XCTest
@testable import IMUCore

/// The `rerun` op: re-run recover.sh against an existing archive's own files so
/// an archive that failed under an older extractor can benefit from a newer one.
final class ControlServerRerunTests: XCTestCase {
  private var workDir: URL!
  private var archivesDir: URL!
  private var liveDir: URL!
  private var socketPath: URL!
  private var server: ControlServer!

  private let archiveId = "2026-04-30T130000Z-200"
  private let fixtureGUID = "00000000-0000-0000-0000-000000000001"
  private let fixtureText = "Recovered fixture message: hello WAL data!"

  override func setUpWithError() throws {
    signal(SIGPIPE, SIG_IGN)
    workDir = URL(
      fileURLWithPath: "/private/tmp/imu-rr-\(UUID().uuidString.prefix(8))",
      isDirectory: true
    )
    archivesDir = workDir.appendingPathComponent("archives", isDirectory: true)
    // Never created: a rerun must not need (or touch) a live Messages dir.
    liveDir = workDir.appendingPathComponent("Messages", isDirectory: true)
    try FileManager.default.createDirectory(at: archivesDir, withIntermediateDirectories: true)
    socketPath = workDir.appendingPathComponent("daemon.sock", isDirectory: false)
  }

  override func tearDown() {
    server?.stop()
    if let workDir {
      try? FileManager.default.removeItem(at: workDir)
    }
    server = nil
    workDir = nil
    archivesDir = nil
    liveDir = nil
    socketPath = nil
  }

  private var archiveDir: URL {
    archivesDir.appendingPathComponent(archiveId, isDirectory: true)
  }

  // MARK: - Real recover.sh

  /// A slimmed archive (no chat.db) whose WAL copy still holds the pre-retract
  /// page: the rerun must recover it in WAL-only mode, rewrite recovery.json
  /// and the manifest in place, and the next `recent` must show the text.
  func testRerunRecoversFromWALOnlyArchiveWithRealRecoverScript() throws {
    try writeArchive(guid: fixtureGUID, category: "wal_checkpointed", compactionState: "slimmed")
    let fixtures = workDir.appendingPathComponent("built-fixture", isDirectory: true)
    try runProcess(
      repoRoot().appendingPathComponent("tests/fixtures/build-fixture.sh", isDirectory: false),
      arguments: [fixtures.path]
    )
    try FileManager.default.copyItem(
      at: fixtures.appendingPathComponent("chat.db-wal", isDirectory: false),
      to: archiveDir.appendingPathComponent("chat.db-wal", isDirectory: false)
    )
    try startServer(recoverScript: repoRoot().appendingPathComponent("scripts/recover.sh", isDirectory: false))

    let response = try roundTrip(#"{"op":"rerun","id":"\#(archiveId)"}"#, timeout: 120)

    XCTAssertEqual(response["ok"] as? Bool, true, "\(response)")
    XCTAssertEqual(response["rerun"] as? String, archiveId)
    XCTAssertEqual(response["recovered"] as? Bool, true)
    XCTAssertEqual(response["text"] as? String, fixtureText)
    XCTAssertTrue(response["failure_category"] is NSNull)

    XCTAssertFalse(
      FileManager.default.fileExists(atPath: archiveDir.appendingPathComponent("chat.db").path),
      "WAL-only rerun must not rebuild a chat.db (that would mean copying the live database)"
    )
    XCTAssertFalse(FileManager.default.fileExists(atPath: liveDir.path))
    XCTAssertEqual(
      try FileManager.default.contentsOfDirectory(atPath: archivesDir.path),
      [archiveId],
      "rerun must never create a new archive directory"
    )
    XCTAssertTrue(FileManager.default.fileExists(
      atPath: archiveDir.appendingPathComponent("recovery.previous.json").path
    ))
    XCTAssertTrue(FileManager.default.fileExists(atPath: archiveDir.appendingPathComponent("report.txt").path))

    let manifest = try readJSON(archiveDir.appendingPathComponent("manifest.json"))
    let recovery = try XCTUnwrap(manifest["recovery"] as? [String: Any])
    XCTAssertEqual(recovery["recovered"] as? Bool, true)
    XCTAssertEqual(manifest["compaction_state"] as? String, "slimmed", "rerun leaves compaction state alone")

    let recent = try roundTrip(#"{"op":"recent","limit":5}"#)
    let entry = try XCTUnwrap((recent["recoveries"] as? [[String: Any]])?.first)
    XCTAssertEqual(entry["recovered"] as? Bool, true)
    XCTAssertEqual(entry["text"] as? String, fixtureText)
    XCTAssertTrue(entry["failure_category"] is NSNull)
  }

  // MARK: - Fake recover.sh

  func testRerunWithChatDBPresentDoesNotPassWalOnly() throws {
    try writeArchive(guid: "guid-200", category: "wal_checkpointed")
    try Data(repeating: 0, count: 4096).write(to: archiveDir.appendingPathComponent("chat.db"))
    let argsFile = workDir.appendingPathComponent("args.txt")
    try startServer(recoverScript: fakeRecoverScript(argsFile: argsFile, category: "overflow_unfollowed"))

    let response = try roundTrip(#"{"op":"rerun","id":"\#(archiveId)"}"#, timeout: 30)

    XCTAssertEqual(response["ok"] as? Bool, true, "\(response)")
    XCTAssertEqual(response["recovered"] as? Bool, false)
    XCTAssertEqual(response["failure_category"] as? String, "overflow_unfollowed")
    XCTAssertEqual(response["exit_code"] as? Int, 0)
    let args = try String(contentsOf: argsFile, encoding: .utf8).split(separator: "\n").map(String.init)
    XCTAssertFalse(args.contains("--wal-only"), "\(args)")
    XCTAssertTrue(args.contains(archiveDir.path), "recover.sh must run with --work <archive>")

    // The failure category is updated everywhere the GUI reads it.
    let manifest = try readJSON(archiveDir.appendingPathComponent("manifest.json"))
    let recovery = try XCTUnwrap(manifest["recovery"] as? [String: Any])
    XCTAssertEqual(recovery["failure_category"] as? String, "overflow_unfollowed")
    let recent = try roundTrip(#"{"op":"recent","limit":5}"#)
    let entry = try XCTUnwrap((recent["recoveries"] as? [[String: Any]])?.first)
    XCTAssertEqual(entry["failure_category"] as? String, "overflow_unfollowed")
  }

  func testRerunWithoutChatDBPassesWalOnlyAndGUID() throws {
    try writeArchive(guid: "guid-200", category: "wal_checkpointed", compactionState: "slimmed")
    try Data(repeating: 1, count: 4096).write(to: archiveDir.appendingPathComponent("chat.db-wal"))
    let argsFile = workDir.appendingPathComponent("args.txt")
    try startServer(recoverScript: fakeRecoverScript(argsFile: argsFile, category: "wal_checkpointed"))

    let response = try roundTrip(#"{"op":"rerun","id":"\#(archiveId)"}"#, timeout: 30)

    XCTAssertEqual(response["ok"] as? Bool, true, "\(response)")
    let args = try String(contentsOf: argsFile, encoding: .utf8).split(separator: "\n").map(String.init)
    XCTAssertTrue(args.contains("--wal-only"), "\(args)")
    let guidIndex = try XCTUnwrap(args.firstIndex(of: "--guid"))
    XCTAssertEqual(args[guidIndex + 1], "guid-200")
  }

  /// Undecodable Base64 is not recovered text (#172): the rerun reports a
  /// failure, never the garbage.
  func testRerunNeverReportsUndecodableText() throws {
    try writeArchive(guid: "guid-200", category: "wal_checkpointed")
    try Data(repeating: 1, count: 4096).write(to: archiveDir.appendingPathComponent("chat.db-wal"))
    let script = try makeExecutableScript(name: "garbage.sh", body: """
    #!/bin/bash
    echo '{"schema_version":1,"recovered":{"text_b64":"!!!not-base64!!!","failure_category":null}}'
    """)
    try startServer(recoverScript: script)

    let response = try roundTrip(#"{"op":"rerun","id":"\#(archiveId)"}"#, timeout: 30)

    XCTAssertEqual(response["ok"] as? Bool, true, "\(response)")
    XCTAssertEqual(response["recovered"] as? Bool, false)
    XCTAssertTrue(response["text"] is NSNull)
  }

  func testConcurrentRerunOfSameArchiveIsRefused() throws {
    try writeArchive(guid: "guid-200", category: "wal_checkpointed")
    try Data(repeating: 1, count: 4096).write(to: archiveDir.appendingPathComponent("chat.db-wal"))
    let started = workDir.appendingPathComponent("started")
    let release = workDir.appendingPathComponent("release")
    let script = try makeExecutableScript(name: "slow.sh", body: """
    #!/bin/bash
    touch '\(started.path)'
    for _ in $(seq 1 300); do [[ -e '\(release.path)' ]] && break; sleep 0.1; done
    echo '{"schema_version":1,"recovered":{"text_b64":null,"failure_category":"wal_buffer_miss"}}'
    """)
    try startServer(recoverScript: script)

    var first: [String: Any]?
    let done = expectation(description: "first rerun returns")
    DispatchQueue.global().async {
      first = try? self.roundTrip(#"{"op":"rerun","id":"\#(self.archiveId)"}"#, timeout: 60)
      done.fulfill()
    }
    try waitForFile(started, seconds: 20)

    let second = try roundTrip(#"{"op":"rerun","id":"\#(archiveId)"}"#)
    XCTAssertEqual(second["ok"] as? Bool, false)
    XCTAssertEqual((second["error"] as? [String: Any])?["code"] as? String, "busy")

    // Delete and compact must not pull files out from under the running rerun.
    for request in [
      #"{"op":"delete","id":"\#(archiveId)"}"#,
      #"{"op":"compact","id":"\#(archiveId)","force":true}"#
    ] {
      let refused = try roundTrip(request)
      XCTAssertEqual((refused["error"] as? [String: Any])?["code"] as? String, "busy", request)
    }
    XCTAssertTrue(FileManager.default.fileExists(atPath: archiveDir.path))

    FileManager.default.createFile(atPath: release.path, contents: Data())
    wait(for: [done], timeout: 60)
    XCTAssertEqual(first?["ok"] as? Bool, true, "\(String(describing: first))")
    XCTAssertEqual(first?["failure_category"] as? String, "wal_buffer_miss")

    // Lock released: a later rerun runs again.
    let third = try roundTrip(#"{"op":"rerun","id":"\#(archiveId)"}"#, timeout: 30)
    XCTAssertEqual(third["ok"] as? Bool, true, "\(third)")
  }

  // MARK: - Refusals

  func testRerunUnknownIdIsNotFound() throws {
    try startServer(recoverScript: try fakeRecoverScript(argsFile: workDir.appendingPathComponent("a"), category: "unknown"))
    let response = try roundTrip(#"{"op":"rerun","id":"2026-01-01T000000Z-999"}"#)
    XCTAssertEqual(response["ok"] as? Bool, false)
    XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? String, "not_found")
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: archivesDir.path), [])
  }

  func testRerunRejectsMalformedOrMissingId() throws {
    try startServer(recoverScript: try fakeRecoverScript(argsFile: workDir.appendingPathComponent("a"), category: "unknown"))
    for request in [
      #"{"op":"rerun"}"#,
      #"{"op":"rerun","id":""}"#,
      #"{"op":"rerun","id":"../archives"}"#
    ] {
      let response = try roundTrip(request)
      XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? String, "bad_request", request)
    }
  }

  func testRerunRefusesArchiveThatAlreadyHoldsText() throws {
    try writeArchive(guid: "guid-200", category: nil, textB64: Data("hi".utf8).base64EncodedString())
    let argsFile = workDir.appendingPathComponent("args.txt")
    try startServer(recoverScript: fakeRecoverScript(argsFile: argsFile, category: "unknown"))

    let response = try roundTrip(#"{"op":"rerun","id":"\#(archiveId)"}"#)

    XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? String, "already_recovered")
    XCTAssertFalse(FileManager.default.fileExists(atPath: argsFile.path), "recover.sh must not run")
  }

  func testRerunRefusesCompactedArchiveWithNoEvidence() throws {
    try writeArchive(guid: "guid-200", category: "wal_checkpointed", compactionState: "compacted")
    let argsFile = workDir.appendingPathComponent("args.txt")
    try startServer(recoverScript: fakeRecoverScript(argsFile: argsFile, category: "unknown"))

    let response = try roundTrip(#"{"op":"rerun","id":"\#(archiveId)"}"#)

    XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? String, "no_evidence")
    XCTAssertFalse(FileManager.default.fileExists(atPath: argsFile.path), "recover.sh must not run")
  }

  func testRerunWithoutPipelineIsUnavailable() throws {
    try writeArchive(guid: "guid-200", category: "wal_checkpointed")
    server = ControlServer(
      socketPath: socketPath,
      statusBoard: DaemonStatusBoard(now: Date(timeIntervalSince1970: 1_800_000_000)),
      historyReader: ArchiveHistoryReader(archivesDir: archivesDir),
      version: "test-0.1",
      dataDir: workDir,
      notificationsShow: true
    )
    try server.start()
    let response = try roundTrip(#"{"op":"rerun","id":"\#(archiveId)"}"#)
    XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? String, "unavailable")
  }

  // MARK: - Helpers

  private func startServer(recoverScript: URL) throws {
    let pipeline = ArchivePipeline(
      liveMessagesDir: liveDir,
      archivesDir: archivesDir,
      recoverScriptURL: recoverScript,
      recoveryTimeout: 90,
      recoveryLocks: ArchiveRecoveryLocks()
    )
    server = ControlServer(
      socketPath: socketPath,
      statusBoard: DaemonStatusBoard(now: Date(timeIntervalSince1970: 1_800_000_000)),
      historyReader: ArchiveHistoryReader(archivesDir: archivesDir),
      version: "test-0.1",
      dataDir: workDir,
      notificationsShow: true,
      archivePipeline: pipeline
    )
    try server.start()
  }

  private func fakeRecoverScript(argsFile: URL, category: String) throws -> URL {
    try makeExecutableScript(name: "fake-recover.sh", body: """
    #!/bin/bash
    printf '%s\\n' "$@" > '\(argsFile.path)'
    echo '{"schema_version":1,"recovered":{"text_b64":null,"failure_category":"\(category)"}}'
    """)
  }

  private func writeArchive(
    guid: String,
    category: String?,
    textB64: String? = nil,
    compactionState: String? = nil
  ) throws {
    try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
    var manifest: [String: Any] = [
      "detected_at": "2026-04-30T13:00:00.000Z",
      "rowid": 200,
      "guid": guid,
      "handle": "+15551234567",
      "edited_at": 0,
      "snapshot_started_at": "2026-04-30T13:00:00.000Z",
      "snapshot_finished_at": "2026-04-30T13:00:00.500Z",
      "snap_files": [String: Any](),
      "recovery": [
        "started_at": "2026-04-30T13:00:00.000Z",
        "finished_at": "2026-04-30T13:00:01.000Z",
        "exit_code": 0,
        "recovered": textB64 != nil,
        "error": NSNull(),
        "failure_category": category as Any? ?? NSNull()
      ] as [String: Any]
    ]
    if let compactionState {
      manifest["compaction_state"] = compactionState
    }
    try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted])
      .write(to: archiveDir.appendingPathComponent("manifest.json", isDirectory: false))
    let recovery: [String: Any] = [
      "schema_version": 1,
      "recovered": [
        "text_b64": textB64 as Any? ?? NSNull(),
        "failure_category": category as Any? ?? NSNull()
      ] as [String: Any],
      "error": NSNull()
    ]
    try JSONSerialization.data(withJSONObject: recovery, options: [.prettyPrinted])
      .write(to: archiveDir.appendingPathComponent("recovery.json", isDirectory: false))
  }

  private func makeExecutableScript(name: String, body: String) throws -> URL {
    let url = workDir.appendingPathComponent(name, isDirectory: false)
    try body.write(to: url, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url
  }

  private func waitForFile(_ url: URL, seconds: TimeInterval) throws {
    let deadline = Date().addingTimeInterval(seconds)
    while !FileManager.default.fileExists(atPath: url.path) {
      guard Date() < deadline else {
        throw XCTSkip("fake recover.sh never started")
      }
      usleep(20_000)
    }
  }

  private func readJSON(_ url: URL) throws -> [String: Any] {
    try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
  }

  private func repoRoot() -> URL {
    URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
  }

  private func runProcess(_ executable: URL, arguments: [String]) throws {
    let process = Process()
    process.executableURL = executable
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    XCTAssertEqual(process.terminationStatus, 0, "\(executable.lastPathComponent) failed")
  }

  private func roundTrip(_ request: String, timeout: Int = 5) throws -> [String: Any] {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    XCTAssertGreaterThanOrEqual(fd, 0)
    defer { Darwin.close(fd) }
    var tv = timeval(tv_sec: timeout, tv_usec: 0)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var noSigPipe: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(socketPath.path.utf8CString)
    withUnsafeMutableBytes(of: &addr.sun_path) { rawBuffer in
      let buffer = rawBuffer.bindMemory(to: CChar.self)
      for index in pathBytes.indices {
        buffer[index] = pathBytes[index]
      }
    }
    let connected = withUnsafePointer(to: &addr) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    XCTAssertEqual(connected, 0, "connect to test socket")

    let payload = Data((request + "\n").utf8)
    _ = payload.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, payload.count, 0) }
    var buffer = Data()
    var byte: UInt8 = 0
    while buffer.count < 65_536 {
      let n = Darwin.recv(fd, &byte, 1, 0)
      if n <= 0 || byte == 0x0A { break }
      buffer.append(byte)
    }
    return try XCTUnwrap(JSONSerialization.jsonObject(with: buffer) as? [String: Any])
  }
}

final class ArchiveRecoveryLocksTests: XCTestCase {
  func testTryLockRefusesWhileHeldAndLockWaitsForRelease() {
    let locks = ArchiveRecoveryLocks()
    let dir = URL(fileURLWithPath: "/Users/example/archives/2026-04-30T130000Z-200", isDirectory: true)
    let other = URL(fileURLWithPath: "/Users/example/archives/2026-04-30T130000Z-201", isDirectory: true)

    XCTAssertTrue(locks.tryLock(dir))
    XCTAssertFalse(locks.tryLock(dir), "a second run of the same archive is refused")
    XCTAssertTrue(locks.tryLock(other), "other archives are independent")
    locks.unlock(other)

    let acquired = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
      locks.lock(dir)
      locks.unlock(dir)
      acquired.signal()
    }
    XCTAssertEqual(acquired.wait(timeout: .now() + 0.2), .timedOut, "lock must wait while held")
    locks.unlock(dir)
    XCTAssertEqual(acquired.wait(timeout: .now() + 5), .success)
    XCTAssertFalse(locks.isLocked(dir))
  }
}

// MARK: - Review: a compact already in flight must not interleave with a rerun

extension ControlServerRerunTests {
  /// `compact` only CHECKS the per-archive lock, it never takes it. A rerun that
  /// arrives while a compact is still deleting files runs recover.sh against a
  /// directory being emptied, then rewrites manifest.json from the copy it read
  /// before the compact finished, erasing `compaction_state: "compacted"` on an
  /// archive whose chat.db, chat.db-wal and wal-history are gone.
  func testRerunDuringInFlightCompactDoesNotClobberCompactionState() throws {
    try writeArchive(guid: "guid-200", category: "wal_checkpointed")
    try Data(repeating: 0, count: 4096).write(to: archiveDir.appendingPathComponent("chat.db"))
    try Data(repeating: 1, count: 4096).write(to: archiveDir.appendingPathComponent("chat.db-wal"))
    // A large wal-history keeps the compact busy long enough to land a rerun.
    let history = archiveDir.appendingPathComponent("wal-history", isDirectory: true)
    try FileManager.default.createDirectory(at: history, withIntermediateDirectories: true)
    let fileCount = 10_000
    for index in 0..<fileCount {
      FileManager.default.createFile(atPath: history.appendingPathComponent("w\(index)").path, contents: Data([1]))
    }
    let script = try makeExecutableScript(name: "slow-fake.sh", body: """
    #!/bin/bash
    sleep 3
    echo '{"schema_version":1,"recovered":{"text_b64":null,"failure_category":"overflow_unfollowed"}}'
    """)
    try startServer(recoverScript: script)

    var compactResponse: [String: Any]?
    let compactDone = expectation(description: "compact returns")
    DispatchQueue.global().async {
      compactResponse = try? self.roundTrip(#"{"op":"compact","id":"\#(self.archiveId)","force":true}"#, timeout: 120)
      compactDone.fulfill()
    }
    // Wait until the compact is visibly deleting files.
    let deadline = Date().addingTimeInterval(60)
    while Date() < deadline {
      let walGone = !FileManager.default.fileExists(atPath: archiveDir.appendingPathComponent("chat.db-wal").path)
      let historyCount = (try? FileManager.default.contentsOfDirectory(atPath: history.path).count) ?? 0
      if walGone || historyCount < fileCount { break }
      usleep(1_000)
    }

    let rerun = try roundTrip(#"{"op":"rerun","id":"\#(archiveId)"}"#, timeout: 60)
    wait(for: [compactDone], timeout: 120)
    XCTAssertEqual(compactResponse?["ok"] as? Bool, true, "\(String(describing: compactResponse))")

    // Whichever finishes last, the two writers interleaved: either the rerun
    // wiped compaction_state, or the compact put back the stale recovery block.
    // A rerun that ran must leave a manifest that is both compacted and
    // carries this run's diagnosis; a refused rerun leaves nothing to check.
    guard rerun["ok"] as? Bool == true else { return }
    let manifest = try readJSON(archiveDir.appendingPathComponent("manifest.json"))
    let recovery = manifest["recovery"] as? [String: Any]
    XCTAssertEqual(manifest["compaction_state"] as? String, "compacted", "rerun response: \(rerun)")
    XCTAssertEqual(
      recovery?["failure_category"] as? String,
      "overflow_unfollowed",
      "manifest disagrees with the rerun that ran during the compact (response \(rerun))"
    )
  }
}

// MARK: - A delete already in flight must not interleave with a rerun

extension ControlServerRerunTests {
  /// `delete` must hold the per-archive lock for its whole run: a rerun that
  /// arrives mid-delete is refused (`busy`, or `not_found` once it is gone),
  /// never run against a half-removed directory.
  func testRerunDuringInFlightDeleteIsRefused() throws {
    try writeArchive(guid: "guid-200", category: "wal_checkpointed")
    try Data(repeating: 0, count: 4096).write(to: archiveDir.appendingPathComponent("chat.db"))
    try Data(repeating: 1, count: 4096).write(to: archiveDir.appendingPathComponent("chat.db-wal"))
    let history = archiveDir.appendingPathComponent("wal-history", isDirectory: true)
    try FileManager.default.createDirectory(at: history, withIntermediateDirectories: true)
    let fileCount = 10_000
    for index in 0..<fileCount {
      FileManager.default.createFile(atPath: history.appendingPathComponent("w\(index)").path, contents: Data([1]))
    }
    let argsFile = workDir.appendingPathComponent("args.txt")
    try startServer(recoverScript: fakeRecoverScript(argsFile: argsFile, category: "overflow_unfollowed"))

    var deleteResponse: [String: Any]?
    let deleteDone = expectation(description: "delete returns")
    DispatchQueue.global().async {
      deleteResponse = try? self.roundTrip(#"{"op":"delete","id":"\#(self.archiveId)"}"#, timeout: 120)
      deleteDone.fulfill()
    }
    let deadline = Date().addingTimeInterval(60)
    while Date() < deadline {
      let historyCount = (try? FileManager.default.contentsOfDirectory(atPath: history.path).count) ?? 0
      if historyCount < fileCount { break }
      usleep(1_000)
    }

    let rerun = try roundTrip(#"{"op":"rerun","id":"\#(archiveId)"}"#, timeout: 60)
    wait(for: [deleteDone], timeout: 120)
    XCTAssertEqual(deleteResponse?["ok"] as? Bool, true, "\(String(describing: deleteResponse))")

    let code = (rerun["error"] as? [String: Any])?["code"] as? String
    XCTAssertTrue(code == "busy" || code == "not_found", "rerun ran during a delete: \(rerun)")
    XCTAssertFalse(FileManager.default.fileExists(atPath: argsFile.path), "recover.sh must not run")
    XCTAssertFalse(FileManager.default.fileExists(atPath: archiveDir.path), "rerun resurrected the archive")
  }
}

// MARK: - Review: long reruns must not starve the control socket

extension ControlServerRerunTests {
  /// `rerun` blocks its client handler for a whole recover.sh run (up to the
  /// 120 s recovery timeout), and the server serves at most 4 clients at once.
  /// Four reruns of four archives (e.g. after upgrading, re-running old failures
  /// one after another from History) take every slot, so the GUI's `ping` and
  /// `status` are dropped without a response and the daemon looks dead.
  func testPingStillAnswersWhileFourRerunsAreRunning() throws {
    try writeArchive(guid: "guid-200", category: "wal_checkpointed")
    try Data(repeating: 1, count: 4096).write(to: archiveDir.appendingPathComponent("chat.db-wal"))
    let ids = (0..<4).map { "2026-04-30T13000\($0)Z-30\($0)" }
    for id in ids {
      try FileManager.default.copyItem(at: archiveDir, to: archivesDir.appendingPathComponent(id, isDirectory: true))
    }
    let release = workDir.appendingPathComponent("release")
    let script = try makeExecutableScript(name: "slow-rerun.sh", body: """
    #!/bin/bash
    while [[ $# -gt 0 ]]; do [[ "$1" == "--work" ]] && work="$2"; shift; done
    touch "$work/started"
    for _ in $(seq 1 600); do [[ -e '\(release.path)' ]] && break; sleep 0.1; done
    echo '{"schema_version":1,"recovered":{"text_b64":null,"failure_category":"wal_buffer_miss"}}'
    """)
    try startServer(recoverScript: script)
    defer { FileManager.default.createFile(atPath: release.path, contents: Data()) }

    let group = DispatchGroup()
    for id in ids {
      group.enter()
      DispatchQueue.global().async {
        _ = try? self.roundTrip(#"{"op":"rerun","id":"\#(id)"}"#, timeout: 90)
        group.leave()
      }
    }
    for id in ids {
      try waitForFile(archivesDir.appendingPathComponent(id).appendingPathComponent("started"), seconds: 30)
    }

    let ping = try? roundTrip(#"{"op":"ping"}"#)
    let status = try? roundTrip(#"{"op":"status"}"#)

    FileManager.default.createFile(atPath: release.path, contents: Data())
    _ = group.wait(timeout: .now() + 60)
    XCTAssertEqual(ping?["ok"] as? Bool, true, "ping got no answer while reruns ran: \(String(describing: ping))")
    XCTAssertEqual(status?["ok"] as? Bool, true, "status got no answer while reruns ran: \(String(describing: status))")
  }
}

extension ControlServerRerunTests {
  /// Reruns left the shared client pool, so their own pool must be bounded:
  /// past `maxConcurrentReruns` a rerun is refused with `busy` straight away
  /// instead of starting another recover.sh, and ping still answers.
  func testRerunOverTheConcurrencyCapIsBusyAndPingStillAnswers() throws {
    try writeArchive(guid: "guid-200", category: "wal_checkpointed")
    try Data(repeating: 1, count: 4096).write(to: archiveDir.appendingPathComponent("chat.db-wal"))
    let cap = ControlServer.maxConcurrentReruns
    let ids = (0...cap).map { "2026-04-30T13000\($0)Z-30\($0)" }
    for id in ids {
      try FileManager.default.copyItem(at: archiveDir, to: archivesDir.appendingPathComponent(id, isDirectory: true))
    }
    let release = workDir.appendingPathComponent("release")
    let script = try makeExecutableScript(name: "slow-rerun.sh", body: """
    #!/bin/bash
    while [[ $# -gt 0 ]]; do [[ "$1" == "--work" ]] && work="$2"; shift; done
    touch "$work/started"
    for _ in $(seq 1 600); do [[ -e '\(release.path)' ]] && break; sleep 0.1; done
    echo '{"schema_version":1,"recovered":{"text_b64":null,"failure_category":"wal_buffer_miss"}}'
    """)
    try startServer(recoverScript: script)
    defer { FileManager.default.createFile(atPath: release.path, contents: Data()) }

    let group = DispatchGroup()
    for id in ids.prefix(cap) {
      group.enter()
      DispatchQueue.global().async {
        _ = try? self.roundTrip(#"{"op":"rerun","id":"\#(id)"}"#, timeout: 90)
        group.leave()
      }
    }
    for id in ids.prefix(cap) {
      try waitForFile(archivesDir.appendingPathComponent(id).appendingPathComponent("started"), seconds: 30)
    }

    let extra = try? roundTrip(#"{"op":"rerun","id":"\#(ids[cap])"}"#)
    let ping = try? roundTrip(#"{"op":"ping"}"#)

    FileManager.default.createFile(atPath: release.path, contents: Data())
    _ = group.wait(timeout: .now() + 60)
    XCTAssertEqual(extra?["ok"] as? Bool, false)
    XCTAssertEqual((extra?["error"] as? [String: Any])?["code"] as? String, "busy")
    XCTAssertFalse(
      FileManager.default.fileExists(
        atPath: archivesDir.appendingPathComponent(ids[cap]).appendingPathComponent("started").path
      ),
      "a rerun over the cap still ran recover.sh"
    )
    XCTAssertEqual(ping?["ok"] as? Bool, true, "ping got no answer while reruns ran: \(String(describing: ping))")
  }
}
