import Foundation
import XCTest
@testable import IMUCore

/// Two unsends with a checkpointed WAL once produced SIX archive directories,
/// each a full chat.db clone: recover.sh exited 0 with `wal_checkpointed`, the
/// daemon treated that as retryable, and every retry minted a new timestamped
/// directory. These tests pin the fix: terminal on a clean diagnosis, one
/// directory per event, slim once the outcome is final, low-disk guard.
final class FailedArchiveSlimmingTests: XCTestCase {
  private let detectorTestNow: () -> Date = { Date(timeIntervalSince1970: 978_307_200) }
  private var root: URL!

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("imu-slim-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }

  override func tearDown() {
    if let root {
      try? FileManager.default.removeItem(at: root)
    }
    root = nil
  }

  // MARK: - RetractionDetector.markTerminal

  func testMarkTerminalRetiresGUIDAndDropsAttemptCount() throws {
    let fixture = try makeDetectorFixture(guid: "synthetic-guid-terminal")
    let detector = try fixture.makeDetector()

    try detector.markFailed(guid: "synthetic-guid-terminal")
    XCTAssertEqual(detector.currentState().attemptCounts, ["synthetic-guid-terminal": 1])

    try detector.markTerminal(guid: "synthetic-guid-terminal")

    XCTAssertEqual(try detector.detect(), [])
    let persisted = try DetectorStateStore(url: fixture.stateURL).load()
    XCTAssertEqual(persisted.processedGUIDs, ["synthetic-guid-terminal"])
    XCTAssertNil(persisted.attemptCounts["synthetic-guid-terminal"])
  }

  func testMarkFailedReportsTheFinalAttempt() throws {
    let fixture = try makeDetectorFixture(guid: "synthetic-guid-final")
    let detector = try fixture.makeDetector()

    XCTAssertFalse(try detector.markFailed(guid: "synthetic-guid-final"))
    XCTAssertFalse(try detector.markFailed(guid: "synthetic-guid-final"))
    XCTAssertTrue(try detector.markFailed(guid: "synthetic-guid-final"))
  }

  func testTerminalDiagnosisClassification() {
    let dir = URL(fileURLWithPath: "/Users/test/archive", isDirectory: true)
    for category in RecoveryComplete.terminalFailureCategories {
      XCTAssertTrue(
        RecoveryComplete(archiveDir: dir, recovered: false, exitCode: 0, failureCategory: category)
          .isTerminalDiagnosis,
        "\(category) with exit 0 must be terminal"
      )
    }
    // Buffer-checked misses and attachment-only bodies are final like
    // wal_checkpointed: a retry cannot bring back text that was never captured.
    for category in [RecoveryFailureCategory.walBufferMiss, .attachmentOnly, .walCheckpointed] {
      XCTAssertTrue(RecoveryComplete(
        archiveDir: dir, recovered: false, exitCode: 0, failureCategory: category
      ).isTerminalDiagnosis, "\(category) must be terminal")
    }
    XCTAssertFalse(RecoveryComplete(
      archiveDir: dir, recovered: false, exitCode: 1, failureCategory: .walBufferMiss
    ).isTerminalDiagnosis, "a non-zero exit is not a clean diagnosis")
    XCTAssertFalse(RecoveryComplete(
      archiveDir: dir, recovered: false, exitCode: 0, failureCategory: .scriptError
    ).isTerminalDiagnosis)
    XCTAssertFalse(RecoveryComplete(
      archiveDir: dir, recovered: false, exitCode: 0, failureCategory: .unknown
    ).isTerminalDiagnosis)
    XCTAssertFalse(RecoveryComplete(
      archiveDir: dir, recovered: false, exitCode: 1, failureCategory: .walCheckpointed
    ).isTerminalDiagnosis, "a non-zero exit is not a clean diagnosis")
    XCTAssertFalse(RecoveryComplete(
      archiveDir: dir, recovered: false, exitCode: nil, failureCategory: .walCheckpointed
    ).isTerminalDiagnosis, "timeout / launch failure stays retryable")
  }

  // MARK: - End to end through RetractionEventProcessor

  func testCleanWALCheckpointedResultLeavesExactlyOneSlimArchive() throws {
    let fixture = try makeDetectorFixture(guid: "synthetic-guid-checkpointed")
    let detector = try fixture.makeDetector()
    let script = try makeScript(
      "recover-checkpointed.sh",
      body: """
      #!/usr/bin/env bash
      echo '{"schema_version":1,"recovered":{"text_b64":null,"failure_category":"wal_checkpointed"}}'
      exit 0
      """
    )
    let processor = makeProcessor(detector: detector, script: script)

    var outcomes: [RetractionEventProcessor.Outcome] = []
    for _ in 0..<4 {
      outcomes += try runDetectCycle(detector: detector, processor: processor)
    }

    XCTAssertEqual(outcomes.count, 1, "a clean diagnosis must not be re-archived")
    let archives = try archiveDirectories()
    XCTAssertEqual(archives.count, 1)
    guard case let .terminal(archiveDir, slimmed) = outcomes.first else {
      return XCTFail("expected terminal outcome, got \(outcomes)")
    }
    XCTAssertTrue(slimmed)
    XCTAssertEqual(archiveDir.lastPathComponent, archives.first?.lastPathComponent)
    assertSlimmed(archiveDir)
  }

  func testScriptErrorRetriesReuseOneDirectoryThenSlim() throws {
    let fixture = try makeDetectorFixture(guid: "synthetic-guid-flaky")
    let detector = try fixture.makeDetector()
    let script = try makeScript(
      "recover-crash.sh",
      body: """
      #!/usr/bin/env bash
      echo 'boom' >&2
      exit 3
      """
    )
    var tick: TimeInterval = 1_800_000_000
    let processor = makeProcessor(detector: detector, script: script) {
      tick += 60 // a minute apart: a fresh dir per attempt would get a new name
      return Date(timeIntervalSince1970: tick)
    }

    var outcomes: [RetractionEventProcessor.Outcome] = []
    for _ in 0..<5 {
      outcomes += try runDetectCycle(detector: detector, processor: processor)
    }

    XCTAssertEqual(outcomes.count, RetractionDetector.defaultMaxAttempts)
    let archives = try archiveDirectories()
    XCTAssertEqual(archives.count, 1, "retries must reuse the first attempt's directory")
    let dir = try XCTUnwrap(archives.first)
    // Compared by name: the temp dir resolves as /var or /private/var.
    let summary = outcomes.map { outcome -> String in
      switch outcome {
      case let .willRetry(archiveDir): return "retry:\(archiveDir?.lastPathComponent ?? "-")"
      case let .terminal(archiveDir, slimmed): return "terminal:\(archiveDir.lastPathComponent):\(slimmed)"
      case let .recovered(archiveDir): return "recovered:\(archiveDir.lastPathComponent)"
      }
    }
    let name = dir.lastPathComponent
    XCTAssertEqual(summary, ["retry:\(name)", "retry:\(name)", "terminal:\(name):true"])
    // The directory keeps the FIRST attempt's name and detected_at.
    XCTAssertEqual(
      dir.lastPathComponent,
      ArchivePipeline.archiveDirectoryName(date: Date(timeIntervalSince1970: 1_800_000_060), rowid: 1)
    )
    let manifest = try readJSON(dir.appendingPathComponent("manifest.json"))
    XCTAssertEqual(manifest["detected_at"] as? String, "2027-01-15T08:01:00.000Z")
    assertSlimmed(dir)
  }

  func testRetryKeepsChatDBUntilTheFinalAttempt() throws {
    let fixture = try makeDetectorFixture(guid: "synthetic-guid-pending")
    let detector = try fixture.makeDetector()
    let script = try makeScript("recover-crash.sh", body: "#!/usr/bin/env bash\nexit 3\n")
    let processor = makeProcessor(detector: detector, script: script)

    let outcomes = try runDetectCycle(detector: detector, processor: processor)

    guard case let .willRetry(archiveDir?) = outcomes.first else {
      return XCTFail("expected a retry, got \(outcomes)")
    }
    XCTAssertTrue(FileManager.default.fileExists(atPath: archiveDir.appendingPathComponent("chat.db").path))
    XCTAssertNil(try readJSON(archiveDir.appendingPathComponent("manifest.json"))["compaction_state"])
  }

  func testKeepFailedSnapshotsLeavesChatDBInPlace() throws {
    let fixture = try makeDetectorFixture(guid: "synthetic-guid-keep")
    let detector = try fixture.makeDetector()
    let script = try makeScript(
      "recover-checkpointed.sh",
      body: """
      #!/usr/bin/env bash
      echo '{"schema_version":1,"recovered":{"text_b64":null,"failure_category":"wal_checkpointed"}}'
      """
    )
    let processor = makeProcessor(detector: detector, script: script, keepFailedSnapshots: true)

    let outcomes = try runDetectCycle(detector: detector, processor: processor)

    guard case let .terminal(archiveDir, slimmed) = outcomes.first else {
      return XCTFail("expected terminal outcome, got \(outcomes)")
    }
    XCTAssertFalse(slimmed)
    XCTAssertTrue(FileManager.default.fileExists(atPath: archiveDir.appendingPathComponent("chat.db").path))
  }

  func testRecoveredArchiveIsNeverSlimmed() throws {
    let fixture = try makeDetectorFixture(guid: "synthetic-guid-recovered")
    let detector = try fixture.makeDetector()
    let text = Data("synthetic recovered text".utf8).base64EncodedString()
    let script = try makeScript(
      "recover-ok.sh",
      body: """
      #!/usr/bin/env bash
      echo '{"schema_version":1,"recovered":{"text_b64":"\(text)","source":"wal"}}'
      """
    )
    let processor = makeProcessor(detector: detector, script: script)

    let outcomes = try runDetectCycle(detector: detector, processor: processor)

    guard case let .recovered(archiveDir) = outcomes.first else {
      return XCTFail("expected recovered, got \(outcomes)")
    }
    XCTAssertTrue(FileManager.default.fileExists(atPath: archiveDir.appendingPathComponent("chat.db").path))
    XCTAssertThrowsError(try ArchiveCompactor.slim(archiveDir: archiveDir)) { error in
      guard case ArchiveCompactionError.recoveredArchive = error else {
        return XCTFail("expected recoveredArchive, got \(error)")
      }
    }
    XCTAssertTrue(FileManager.default.fileExists(atPath: archiveDir.appendingPathComponent("chat.db").path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: archiveDir.appendingPathComponent("chat.db-shm").path))
  }

  func testRecoveredArchiveIsNotReusedByALaterAttempt() throws {
    let pipeline = ArchivePipeline(
      liveMessagesDir: try makeLiveDir(),
      archivesDir: archivesDir,
      recoverScriptURL: try makeScript("unused.sh", body: "#!/usr/bin/env bash\n")
    )
    let dir = archivesDir.appendingPathComponent("2026-04-30T120000Z-7", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try writeManifest(guid: "guid-7", recovered: true, in: dir)

    XCTAssertNil(pipeline.existingArchive(forGUID: "guid-7"))
  }

  // MARK: - ArchiveCompactor.slim

  func testSlimRemovesChatDBAndShmButKeepsEverythingElse() throws {
    let dir = archivesDir.appendingPathComponent("2026-04-30T120000Z-9", isDirectory: true)
    try FileManager.default.createDirectory(
      at: dir.appendingPathComponent("wal-history"), withIntermediateDirectories: true
    )
    try writeManifest(guid: "guid-9", recovered: false, in: dir)
    let kept = ["chat.db-wal", "recovery.json", "recovery.stderr.txt", "report.txt", "wal-history/1.db-wal"]
    for name in kept + ["chat.db", "chat.db-shm"] {
      try Data(repeating: 0x5A, count: 1024).write(to: dir.appendingPathComponent(name))
    }

    let result = try ArchiveCompactor.slim(archiveDir: dir, now: Date(timeIntervalSince1970: 1_800_000_000))

    XCTAssertEqual(result.removedFiles.sorted(), ["chat.db", "chat.db-shm"])
    XCTAssertEqual(result.bytesReclaimed, 2048)
    for name in kept + ["manifest.json"] {
      XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path), name)
    }
    let manifest = try readJSON(dir.appendingPathComponent("manifest.json"))
    XCTAssertEqual(manifest["compaction_state"] as? String, "slimmed")
    XCTAssertEqual(manifest["compacted_at"] as? String, "2027-01-15T08:00:00.000Z")

    // The history list must still load a slimmed archive.
    let entries = ArchiveHistoryReader(archivesDir: archivesDir).recent(limit: 10)
    XCTAssertEqual(entries.map(\.compactionState), ["slimmed"])
  }

  func testSlimRefusesAnArchiveWhoseRecoveryJSONHoldsText() throws {
    let dir = archivesDir.appendingPathComponent("2026-04-30T120000Z-10", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    // Manifest says not recovered, but recovery.json has decodable text.
    try writeManifest(guid: "guid-10", recovered: false, in: dir)
    let recovery = #"{"schema_version":1,"recovered":{"text_b64":"\#(Data("hi there".utf8).base64EncodedString())"}}"#
    try Data(recovery.utf8).write(to: dir.appendingPathComponent("recovery.json"))
    try Data("db".utf8).write(to: dir.appendingPathComponent("chat.db"))

    XCTAssertThrowsError(try ArchiveCompactor.slim(archiveDir: dir))
    XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("chat.db").path))
  }

  // MARK: - Low-disk guard

  func testLowDiskSkipsChatDBCloneAndRunsWALOnly() throws {
    let argsFile = root.appendingPathComponent("args.txt")
    let script = try makeScript(
      "recover-args.sh",
      body: """
      #!/usr/bin/env bash
      printf '%s\\n' "$@" > '\(argsFile.path)'
      echo '{"schema_version":1,"recovered":{"text_b64":null,"failure_category":"wal_checkpointed"}}'
      """
    )
    let pipeline = ArchivePipeline(
      liveMessagesDir: try makeLiveDir(),
      archivesDir: archivesDir,
      recoverScriptURL: script,
      minFreeDiskBytes: 5_000_000_000,
      freeSpaceProbe: { _ in 1_000_000_000 }
    )

    let complete = try pipeline.archive(
      event: RetractionDetected(rowid: 11, guid: "guid-11", handle: "+15550001000", editedAt: 11)
    )

    let dir = complete.archiveDir
    XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("chat.db").path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("chat.db-wal").path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("chat.db-shm").path))
    let manifest = try readJSON(dir.appendingPathComponent("manifest.json"))
    XCTAssertEqual(manifest["snapshot_skipped_reason"] as? String, "low_disk")
    let args = try String(contentsOf: argsFile, encoding: .utf8).split(separator: "\n").map(String.init)
    XCTAssertTrue(args.contains("--wal-only"))
    XCTAssertEqual(args.firstIndex(of: "--guid").map { args[$0 + 1] }, "guid-11")
    XCTAssertTrue(complete.isTerminalDiagnosis)
  }

  func testEnoughOrUnknownFreeSpaceStillClonesChatDB() throws {
    let script = try makeScript("recover-noop.sh", body: "#!/usr/bin/env bash\nexit 3\n")
    let probes: [(URL) -> Int64?] = [{ _ in 50_000_000_000 }, { _ in nil }]
    for (index, probe) in probes.enumerated() {
      let pipeline = ArchivePipeline(
        liveMessagesDir: try makeLiveDir(),
        archivesDir: archivesDir,
        recoverScriptURL: script,
        minFreeDiskBytes: 5_000_000_000,
        freeSpaceProbe: probe
      )
      let complete = try pipeline.archive(
        event: RetractionDetected(rowid: Int64(20 + index), guid: "guid-2\(index)", handle: "+15550001000", editedAt: 1)
      )
      XCTAssertTrue(FileManager.default.fileExists(atPath: complete.archiveDir.appendingPathComponent("chat.db").path))
      XCTAssertNil(try readJSON(complete.archiveDir.appendingPathComponent("manifest.json"))["snapshot_skipped_reason"])
    }
  }

  // MARK: - Config

  func testConfigParsesNewKeysAndDefaults() {
    let defaults = DaemonConfig()
    XCTAssertEqual(defaults.archiveRetention, 25)
    XCTAssertFalse(defaults.keepFailedSnapshots)
    XCTAssertEqual(defaults.minFreeDiskGB, 5)

    let parsed = ConfigStore.parse(
      """
      keep_failed_snapshots = true
      min_free_disk_gb = 12
      """
    )
    XCTAssertTrue(parsed.keepFailedSnapshots)
    XCTAssertEqual(parsed.minFreeDiskGB, 12)

    let invalid = ConfigStore.parse(
      """
      keep_failed_snapshots = "maybe"
      min_free_disk_gb = -3
      """
    )
    XCTAssertFalse(invalid.keepFailedSnapshots)
    XCTAssertEqual(invalid.minFreeDiskGB, 5)

    let roundTrip = DaemonConfig(keepFailedSnapshots: true, minFreeDiskGB: 0)
    XCTAssertEqual(ConfigStore.parse(ConfigStore.serialize(roundTrip)), roundTrip)
  }

  // MARK: - Helpers

  private var archivesDir: URL {
    root.appendingPathComponent("archives", isDirectory: true)
  }

  private func makeProcessor(
    detector: RetractionDetector,
    script: URL,
    keepFailedSnapshots: Bool = false,
    clock: @escaping () -> Date = Date.init
  ) -> RetractionEventProcessor {
    let pipeline: ArchivePipeline
    do {
      pipeline = ArchivePipeline(
        liveMessagesDir: try makeLiveDir(),
        archivesDir: archivesDir,
        recoverScriptURL: script,
        freeSpaceProbe: { _ in nil }
      )
    } catch {
      fatalError("live dir: \(error)")
    }
    return RetractionEventProcessor(
      detector: detector,
      archivePipeline: pipeline,
      keepFailedSnapshots: keepFailedSnapshots,
      clock: clock
    )
  }

  /// Mirrors main.swift's runDetectionPipeline: detect, process, markProcessed.
  private func runDetectCycle(
    detector: RetractionDetector,
    processor: RetractionEventProcessor
  ) throws -> [RetractionEventProcessor.Outcome] {
    let events = try detector.detect()
    var outcomes: [RetractionEventProcessor.Outcome] = []
    for event in events {
      if let outcome = try? processor.process(event) {
        outcomes.append(outcome)
      }
    }
    try detector.markProcessed(events)
    return outcomes
  }

  /// A fake "live" Messages dir — the pipeline only copies bytes.
  private func makeLiveDir() throws -> URL {
    let dir = root.appendingPathComponent("live-\(UUID().uuidString.prefix(6))", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try Data(repeating: 0x11, count: 4096).write(to: dir.appendingPathComponent("chat.db"))
    try Data(repeating: 0x22, count: 1024).write(to: dir.appendingPathComponent("chat.db-wal"))
    try Data(repeating: 0x33, count: 512).write(to: dir.appendingPathComponent("chat.db-shm"))
    return dir
  }

  private func assertSlimmed(_ dir: URL, file: StaticString = #filePath, line: UInt = #line) {
    let fm = FileManager.default
    XCTAssertFalse(fm.fileExists(atPath: dir.appendingPathComponent("chat.db").path), file: file, line: line)
    XCTAssertFalse(fm.fileExists(atPath: dir.appendingPathComponent("chat.db-shm").path), file: file, line: line)
    for name in ["chat.db-wal", "manifest.json", "recovery.json"] {
      XCTAssertTrue(fm.fileExists(atPath: dir.appendingPathComponent(name).path), name, file: file, line: line)
    }
    let manifest = try? readJSON(dir.appendingPathComponent("manifest.json"))
    XCTAssertEqual(manifest?["compaction_state"] as? String, "slimmed", file: file, line: line)
  }

  private func archiveDirectories() throws -> [URL] {
    try FileManager.default.contentsOfDirectory(
      at: archivesDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
    )
  }

  private func writeManifest(guid: String, recovered: Bool, in dir: URL) throws {
    let manifest = ArchiveManifest(
      detectedAt: "2026-04-30T12:00:00.000Z",
      rowid: 1,
      guid: guid,
      handle: "+15550001000",
      editedAt: 0,
      snapshotStartedAt: "2026-04-30T12:00:00.000Z",
      snapshotFinishedAt: "2026-04-30T12:00:00.500Z",
      snapFiles: [:],
      recovery: ArchiveRecovery(
        startedAt: "2026-04-30T12:00:00.000Z",
        finishedAt: "2026-04-30T12:00:01.000Z",
        exitCode: 0,
        recovered: recovered,
        error: nil,
        failureCategory: recovered ? nil : .walCheckpointed
      )
    )
    try JSONEncoder().encode(manifest).write(to: dir.appendingPathComponent("manifest.json"))
  }

  private func makeScript(_ name: String, body: String) throws -> URL {
    let url = root.appendingPathComponent(name, isDirectory: false)
    try body.write(to: url, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url
  }

  private func readJSON(_ url: URL) throws -> [String: Any] {
    let data = try Data(contentsOf: url)
    return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  private struct DetectorFixture {
    let chatDBURL: URL
    let stateURL: URL
    let now: () -> Date

    func makeDetector() throws -> RetractionDetector {
      try RetractionDetector(
        chatDBURL: chatDBURL,
        stateStore: DetectorStateStore(url: stateURL),
        maxAttempts: RetractionDetector.defaultMaxAttempts,
        now: now
      )
    }
  }

  private func makeDetectorFixture(guid: String) throws -> DetectorFixture {
    let dir = root.appendingPathComponent("db", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let chatDBURL = dir.appendingPathComponent("chat.db", isDirectory: false)
    try runSQLite(
      chatDBURL,
      sql: """
      PRAGMA journal_mode=WAL;
      CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT NOT NULL, service TEXT);
      CREATE TABLE message (
        ROWID INTEGER PRIMARY KEY,
        guid TEXT NOT NULL,
        handle_id INTEGER,
        date_edited INTEGER,
        is_empty INTEGER,
        is_from_me INTEGER
      );
      INSERT INTO handle (ROWID, id, service) VALUES (1, '+15550001000', 'iMessage');
      INSERT INTO message (ROWID, guid, handle_id, date_edited, is_empty, is_from_me)
      VALUES (1, '\(guid)', 1, 1000, 1, 0);
      """
    )
    return DetectorFixture(
      chatDBURL: chatDBURL,
      stateURL: dir.appendingPathComponent("state.json", isDirectory: false),
      now: detectorTestNow
    )
  }

  private func runSQLite(_ databaseURL: URL, sql: String) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
    process.arguments = [databaseURL.path, sql]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    XCTAssertEqual(process.terminationStatus, 0, "sqlite3 fixture setup failed")
  }
}
