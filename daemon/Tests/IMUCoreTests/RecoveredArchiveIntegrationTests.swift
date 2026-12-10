import Foundation
import XCTest
@testable import IMUCore

/// End to end through detector → RetractionEventProcessor → ArchivePipeline
/// (real chat.db clone, real wal-history copy from a WALSnapshotter) →
/// ArchiveCompactor, with a recover.sh stand-in that recovers synthetic text.
///
/// Pins the disk-usage promise of #207: one recovered unsend leaves exactly ONE
/// archive directory, and with `auto_compact_recovered` on it ends small —
/// recovery.json + report.txt kept, the chat.db family and wal-history gone —
/// and no retry of the same GUID mints a second directory.
final class RecoveredArchiveIntegrationTests: XCTestCase {
  private static let guid = "synthetic-guid-one-archive"
  /// Big enough that an uncompacted archive can't pass the size bound.
  private static let liveChatDBBytes = 2 * 1024 * 1024
  /// Generous ceiling for manifest.json + recovery.json + report.txt + stderr.
  private static let compactedArchiveMaxBytes: Int64 = 64 * 1024

  private var root: URL!

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("imu-one-archive-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }

  override func tearDown() {
    if let root {
      try? FileManager.default.removeItem(at: root)
    }
    root = nil
  }

  func testOneRecoveredUnsendLeavesExactlyOneCompactedArchive() throws {
    let stateURL = root.appendingPathComponent("state.json", isDirectory: false)
    let detector = try makeDetector(stateURL: stateURL)
    var tick: TimeInterval = 1_800_000_000
    let processor = try makeProcessor(detector: detector) {
      tick += 60 // a fresh directory per attempt would get a new name
      return Date(timeIntervalSince1970: tick)
    }

    let outcomes = try runDetectCycle(detector: detector, processor: processor)

    guard outcomes.count == 1, case let .recovered(archiveDir) = outcomes[0] else {
      return XCTFail("expected one recovered outcome, got \(outcomes)")
    }
    XCTAssertEqual(try archiveNames(), [archiveDir.lastPathComponent])
    assertCompacted(archiveDir)

    // Later detect cycles (the watcher fires on every WAL write) must not
    // re-archive a recovered GUID.
    for _ in 0..<3 {
      XCTAssertEqual(try runDetectCycle(detector: detector, processor: processor), [])
    }
    // Nor must a daemon restart that reloads state.json.
    let restarted = try makeDetector(stateURL: stateURL)
    let restartedProcessor = try makeProcessor(detector: restarted) {
      tick += 60
      return Date(timeIntervalSince1970: tick)
    }
    XCTAssertEqual(try runDetectCycle(detector: restarted, processor: restartedProcessor), [])

    XCTAssertEqual(try archiveNames(), [archiveDir.lastPathComponent])
    assertCompacted(archiveDir)
  }

  /// The detector's dedup is the first guard; this is the second. If the GUID
  /// reaches `process` again anyway (state.json save failed before a restart),
  /// the recovered archive must be reported, not duplicated or re-cloned.
  func testReprocessingARecoveredGUIDDoesNotCreateASecondArchive() throws {
    let detector = try makeDetector(stateURL: root.appendingPathComponent("state.json"))
    var tick: TimeInterval = 1_800_000_000
    let processor = try makeProcessor(detector: detector) {
      tick += 60
      return Date(timeIntervalSince1970: tick)
    }
    let event = RetractionDetected(rowid: 1, guid: Self.guid, handle: "+15550001000", editedAt: 1000)

    let first = try processor.process(event)
    let second = try processor.process(event)

    guard case let .recovered(archiveDir) = first, case let .recovered(secondDir) = second else {
      return XCTFail("expected recovered twice, got \(first) then \(second)")
    }
    // Compared by name: the temp dir resolves as /var or /private/var.
    XCTAssertEqual(secondDir.lastPathComponent, archiveDir.lastPathComponent)
    XCTAssertEqual(try archiveNames(), [archiveDir.lastPathComponent])
    assertCompacted(archiveDir)
  }

  // MARK: - Helpers

  private var archivesDir: URL {
    root.appendingPathComponent("archives", isDirectory: true)
  }

  private var liveDir: URL {
    root.appendingPathComponent("live", isDirectory: true)
  }

  private func assertCompacted(_ dir: URL, file: StaticString = #filePath, line: UInt = #line) {
    let fm = FileManager.default
    for name in ["chat.db", "chat.db-shm", "chat.db-wal", "wal-history", "wal-hits.txt"] {
      XCTAssertFalse(
        fm.fileExists(atPath: dir.appendingPathComponent(name).path),
        "\(name) must be compacted away", file: file, line: line
      )
    }
    for name in ["manifest.json", "recovery.json", "report.txt"] {
      XCTAssertTrue(
        fm.fileExists(atPath: dir.appendingPathComponent(name).path),
        "\(name) must be kept", file: file, line: line
      )
    }
    let recovery = (try? Data(contentsOf: dir.appendingPathComponent("recovery.json"))) ?? Data()
    XCTAssertTrue(RecoveredText.isPresent(inRecoveryJSON: recovery), file: file, line: line)
    let manifestData = (try? Data(contentsOf: dir.appendingPathComponent("manifest.json"))) ?? Data()
    let manifest = try? JSONDecoder().decode(ArchiveManifest.self, from: manifestData)
    XCTAssertEqual(manifest?.compactionState, "compacted", file: file, line: line)
    XCTAssertEqual(manifest?.recovery?.recovered, true, file: file, line: line)
    let bytes = directoryBytes(dir)
    XCTAssertLessThan(
      bytes, Self.compactedArchiveMaxBytes,
      "compacted archive is \(bytes) bytes", file: file, line: line
    )
  }

  private func makeProcessor(
    detector: RetractionDetector,
    clock: @escaping () -> Date
  ) throws -> RetractionEventProcessor {
    try makeLiveDir()
    let bufferDir = root.appendingPathComponent("wal-buffer", isDirectory: true)
    let snapshotter = WALSnapshotter(
      walURL: liveDir.appendingPathComponent("chat.db-wal", isDirectory: false),
      storeDir: bufferDir
    )
    _ = try snapshotter.snapshot()
    let pipeline = ArchivePipeline(
      liveMessagesDir: liveDir,
      archivesDir: archivesDir,
      recoverScriptURL: try makeRecoveredScript(),
      walSnapshotter: snapshotter,
      freeSpaceProbe: { _ in nil }
    )
    return RetractionEventProcessor(
      detector: detector,
      archivePipeline: pipeline,
      autoCompactRecovered: true,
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
  private func makeLiveDir() throws {
    guard !FileManager.default.fileExists(atPath: liveDir.path) else {
      return
    }
    try FileManager.default.createDirectory(at: liveDir, withIntermediateDirectories: true)
    try Data(repeating: 0x11, count: Self.liveChatDBBytes).write(to: liveDir.appendingPathComponent("chat.db"))
    try Data(repeating: 0x22, count: 64 * 1024).write(to: liveDir.appendingPathComponent("chat.db-wal"))
    try Data(repeating: 0x33, count: 32 * 1024).write(to: liveDir.appendingPathComponent("chat.db-shm"))
  }

  /// A recover.sh stand-in: asserts the wal-history copy is in place (#169),
  /// leaves a scan intermediate, writes report.txt and prints recovered text.
  private func makeRecoveredScript() throws -> URL {
    let text = Data("synthetic recovered text".utf8).base64EncodedString()
    let url = root.appendingPathComponent("recover-recovered.sh", isDirectory: false)
    let body = """
    #!/usr/bin/env bash
    while [[ $# -gt 0 ]]; do [[ $1 == --work ]] && WORK=$2; shift; done
    ls "$WORK"/wal-history/*.db-wal >/dev/null 2>&1 || { echo 'no wal-history' >&2; exit 4; }
    echo synthetic > "$WORK/report.txt"
    echo synthetic > "$WORK/wal-hits.txt"
    echo '{"schema_version":1,"recovered":{"text_b64":"\(text)","source":"wal"}}'
    """
    try body.write(to: url, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url
  }

  private func archiveNames() throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: archivesDir.path)
      .filter { !$0.hasPrefix(".") }
      .sorted()
  }

  private func directoryBytes(_ dir: URL) -> Int64 {
    var total: Int64 = 0
    let enumerator = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey])
    while let item = enumerator?.nextObject() as? URL {
      total += Int64((try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }
    return total
  }

  private func makeDetector(stateURL: URL) throws -> RetractionDetector {
    let chatDBURL = root.appendingPathComponent("db/chat.db", isDirectory: false)
    if !FileManager.default.fileExists(atPath: chatDBURL.path) {
      try FileManager.default.createDirectory(
        at: chatDBURL.deletingLastPathComponent(), withIntermediateDirectories: true
      )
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
        VALUES (1, '\(Self.guid)', 1, 1000, 1, 0);
        """
      )
    }
    return try RetractionDetector(
      chatDBURL: chatDBURL,
      stateStore: DetectorStateStore(url: stateURL),
      maxAttempts: RetractionDetector.defaultMaxAttempts,
      now: { Date(timeIntervalSince1970: 978_307_200) }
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
