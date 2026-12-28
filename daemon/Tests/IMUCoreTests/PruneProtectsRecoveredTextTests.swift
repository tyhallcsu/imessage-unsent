import Foundation
import XCTest
@testable import IMUCore

/// Audit of `pruneArchives` after v0.6.4 (#215). The count/age/byte caps must
/// never delete the only copy of recovered text, must not fail a recovered
/// `archive()` because a removal failed, and must not throw away the first
/// attempt's WAL copy of an event that is still due a retry.
///
/// Sizes come from a probe that reports a full clone while `chat.db` is on disk
/// and a few KB once it is gone, so slimming really lowers the byte total.
final class PruneProtectsRecoveredTextTests: XCTestCase {
  private var root: URL!
  private var archivesDir: URL!

  /// 2026-05-31T00:00:00Z — the archives below are named relative to this.
  private let now = Date(timeIntervalSince1970: 1_780_185_600)
  private static let cloneBytes: Int64 = 100 * 1_048_576
  private static let smallBytes: Int64 = 10_000

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("imu-prune-recovered-\(UUID().uuidString)", isDirectory: true)
    archivesDir = root.appendingPathComponent("archives", isDirectory: true)
    try FileManager.default.createDirectory(at: archivesDir, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: root)
  }

  // MARK: - 1. Byte cap, full-clone pass

  func testByteCapSlimsRecoveredCloneInsteadOfDeletingIt() throws {
    // auto_compact_recovered = false (or compaction failed): recovered text and
    // a full clone. The clone pass used to delete the whole directory.
    let old = try makeArchive("2026-05-01T000000Z-1", kind: .recovered, clone: true)
    try makeArchive("2026-05-30T000000Z-2", kind: .plain, clone: false)

    try makePipeline(maxBytes: 50 * 1_048_576).pruneArchives()

    XCTAssertEqual(remaining(), ["2026-05-01T000000Z-1", "2026-05-30T000000Z-2"])
    assertSlimmed(old)
    XCTAssertTrue(exists(old, "recovery.json"))
  }

  func testByteCapSlimsCloneWhoseTextIsOnlyInRecoveryJSON() throws {
    // archive() threw after recover.sh wrote recovery.json, so the manifest
    // never recorded `recovered = true`.
    let old = try makeArchive("2026-05-01T000000Z-1", kind: .recoveryJSONOnly, clone: true)
    try makeArchive("2026-05-30T000000Z-2", kind: .plain, clone: false)

    try makePipeline(maxBytes: 50 * 1_048_576).pruneArchives()

    XCTAssertEqual(remaining(), ["2026-05-01T000000Z-1", "2026-05-30T000000Z-2"])
    assertSlimmed(old)
  }

  func testByteCapStillDeletesCloneWithoutRecoveredText() throws {
    // A finished, terminal failure kept by keep_failed_snapshots: deletable as before.
    try makeArchive("2026-05-01T000000Z-1", kind: .terminalFailure, clone: true)
    try makeArchive("2026-05-30T000000Z-2", kind: .plain, clone: false)

    try makePipeline(maxBytes: 50 * 1_048_576).pruneArchives()

    XCTAssertEqual(remaining(), ["2026-05-30T000000Z-2"])
  }

  // MARK: - 1b. Byte cap, small-archive pass

  func testByteCapSmallPassNeverDeletesCompactedRecoveredArchive() throws {
    try makeArchive("2026-05-01T000000Z-1", kind: .recovered, clone: false)  // compacted
    try makeArchive("2026-05-02T000000Z-2", kind: .plain, clone: false)
    try makeArchive("2026-05-30T000000Z-3", kind: .plain, clone: false)      // newest

    try makePipeline(maxBytes: 15_000).pruneArchives()

    // Only the plain archive could go, and that alone cannot meet the cap.
    XCTAssertEqual(remaining(), ["2026-05-01T000000Z-1", "2026-05-02T000000Z-2", "2026-05-30T000000Z-3"])
  }

  // MARK: - 2. Age cap

  func testAgeCapKeepsRecoveredArchivesAndSlimsTheirClone() throws {
    // 40 days before `now`; the default archive_max_age_days is 30.
    let compacted = try makeArchive("2026-04-21T000000Z-1", kind: .recovered, clone: false)
    let withClone = try makeArchive("2026-04-21T000001Z-2", kind: .recovered, clone: true)
    try makeArchive("2026-04-21T000002Z-3", kind: .terminalFailure, clone: true)
    try makeArchive("2026-05-30T000000Z-4", kind: .plain, clone: false)

    try makePipeline(maxAgeDays: 30).pruneArchives()

    XCTAssertEqual(remaining(), ["2026-04-21T000000Z-1", "2026-04-21T000001Z-2", "2026-05-30T000000Z-4"])
    XCTAssertTrue(exists(compacted, "recovery.json"))
    assertSlimmed(withClone)
  }

  // MARK: - 3. Pruning is best effort

  func testPruneContinuesPastARemovalThatFails() throws {
    // The GUI deleted the oldest archive between listing and removal.
    try makeArchive("2026-05-01T000000Z-1", kind: .plain, clone: false)
    try makeArchive("2026-05-02T000000Z-2", kind: .plain, clone: false)
    try makeArchive("2026-05-30T000000Z-3", kind: .plain, clone: false)
    var logged: [String] = []
    let pipeline = makePipeline(
      retention: 1,
      fileManager: ConcurrentDeleteFileManager(vanishing: "2026-05-01T000000Z-1"),
      log: { logged.append($0) }
    )

    XCTAssertNoThrow(try pipeline.pruneArchives())

    XCTAssertEqual(remaining(), ["2026-05-30T000000Z-3"])
    XCTAssertEqual(logged.count, 1, "\(logged)")
    XCTAssertTrue(logged.first?.contains("2026-05-01T000000Z-1") == true, "\(logged)")
  }

  func testArchiveReportsRecoveredWhenPruningFails() throws {
    try makeArchive("2026-05-01T000000Z-1", kind: .plain, clone: false)
    let live = root.appendingPathComponent("live", isDirectory: true)
    try FileManager.default.createDirectory(at: live, withIntermediateDirectories: true)
    for name in ["chat.db", "chat.db-wal", "chat.db-shm"] {
      try Data(repeating: 0x11, count: 4096).write(to: live.appendingPathComponent(name))
    }
    var logged: [String] = []
    let pipeline = ArchivePipeline(
      liveMessagesDir: live,
      archivesDir: archivesDir,
      recoverScriptURL: try makeRecoveredScript(),
      retentionLimit: 1,
      freeSpaceProbe: { _ in nil },
      fileManager: ConcurrentDeleteFileManager(vanishing: "2026-05-01T000000Z-1"),
      log: { logged.append($0) }
    )
    let event = RetractionDetected(
      rowid: 7, guid: "synthetic-guid-prune", handle: "synthetic-handle", editedAt: 1000
    )

    let complete = try pipeline.archive(event: event, detectedAt: now)

    XCTAssertTrue(complete.recovered)
    XCTAssertFalse(logged.isEmpty)
    for line in logged {
      XCTAssertFalse(line.contains("synthetic-handle"), line)
      XCTAssertFalse(line.contains("synthetic recovered text"), line)
    }
  }

  // MARK: - 4. Failed archive still due a retry

  func testByteCapSlimsArchiveDueARetryAndKeepsItsWALCopies() throws {
    let pending = try makeArchive("2026-05-01T000000Z-1", kind: .retryPending, clone: true)
    let threw = try makeArchive("2026-05-02T000000Z-2", kind: .noRecoveryYet, clone: true)
    try makeArchive("2026-05-30T000000Z-3", kind: .plain, clone: false)

    try makePipeline(maxBytes: 50 * 1_048_576).pruneArchives()

    XCTAssertEqual(remaining(), ["2026-05-01T000000Z-1", "2026-05-02T000000Z-2", "2026-05-30T000000Z-3"])
    for dir in [pending, threw] {
      assertSlimmed(dir)
      XCTAssertTrue(exists(dir, "wal-history/attempt-1.chat.db-wal"))
    }
  }

  /// Review of #228: a retryable-looking manifest whose event the detector no
  /// longer owes a retry (retries exhausted before the `retired` marker
  /// existed, attempt count evicted, state reset) is final, so the clone pass
  /// deletes it as before #228.
  func testByteCapDeletesFailedCloneWhoseEventIsNoLongerPending() throws {
    try makeArchive("2026-05-01T000000Z-1", kind: .retryPending, clone: true)
    try makeArchive("2026-05-02T000000Z-2", kind: .noRecoveryYet, clone: true)
    try makeArchive("2026-05-30T000000Z-3", kind: .plain, clone: false)
    var asked: [String] = []

    try makePipeline(maxBytes: 50 * 1_048_576, retryPending: { asked.append($0); return false })
      .pruneArchives()

    XCTAssertEqual(remaining(), ["2026-05-30T000000Z-3"])
    XCTAssertTrue(asked.contains("synthetic-guid-2026-05-01T000000Z-1"), "\(asked)")
  }

  /// The same oracle answering "pending" still keeps (and slims) both.
  func testByteCapKeepsFailedCloneTheDetectorStillOwesARetry() throws {
    let pending = try makeArchive("2026-05-01T000000Z-1", kind: .retryPending, clone: true)
    try makeArchive("2026-05-30T000000Z-2", kind: .plain, clone: false)

    try makePipeline(maxBytes: 50 * 1_048_576, retryPending: { _ in true }).pruneArchives()

    XCTAssertEqual(remaining(), ["2026-05-01T000000Z-1", "2026-05-30T000000Z-2"])
    assertSlimmed(pending)
  }

  /// Small-archive pass: a retired failure (no clone left) is deletable and
  /// goes before newer archives; one still due a retry stays.
  func testByteCapSmallPassDeletesRetiredFailure() throws {
    try makeArchive("2026-05-01T000000Z-1", kind: .retryPending, clone: false, retired: true)
    try makeArchive("2026-05-02T000000Z-2", kind: .retryPending, clone: false)
    try makeArchive("2026-05-30T000000Z-3", kind: .plain, clone: false)

    try makePipeline(maxBytes: Self.smallBytes * 2 + Self.smallBytes / 2).pruneArchives()

    XCTAssertEqual(remaining(), ["2026-05-02T000000Z-2", "2026-05-30T000000Z-3"])
  }

  /// Small-archive pass via the detector oracle.
  func testByteCapSmallPassDeletesFailureWhoseEventIsNoLongerPending() throws {
    try makeArchive("2026-05-01T000000Z-1", kind: .retryPending, clone: false)
    try makeArchive("2026-05-02T000000Z-2", kind: .retryPending, clone: false)
    try makeArchive("2026-05-30T000000Z-3", kind: .plain, clone: false)

    try makePipeline(
      maxBytes: Self.smallBytes * 2 + Self.smallBytes / 2,
      retryPending: { $0 == "synthetic-guid-2026-05-02T000000Z-2" }
    ).pruneArchives()

    XCTAssertEqual(remaining(), ["2026-05-02T000000Z-2", "2026-05-30T000000Z-3"])
  }

  // MARK: - 5. Archive with a rerun in progress

  /// Merge of #225 with #228: an archive whose recovery lock a control-socket
  /// `rerun` holds is neither deleted nor slimmed by any cap, while the caps
  /// still delete and slim the archives that are free.
  func testBusyArchivesSurviveEveryCapUntouched() throws {
    let busyDeletable = try makeArchive("2026-05-01T000000Z-1", kind: .terminalFailure, clone: true)
    let busyRecovered = try makeArchive("2026-05-02T000000Z-2", kind: .recovered, clone: true)
    let freeRecovered = try makeArchive("2026-05-03T000000Z-3", kind: .recovered, clone: true)
    try makeArchive("2026-05-04T000000Z-4", kind: .terminalFailure, clone: true)
    try makeArchive("2026-05-30T000000Z-5", kind: .plain, clone: false)
    let locks = ArchiveRecoveryLocks()
    XCTAssertTrue(locks.tryLock(busyDeletable))
    XCTAssertTrue(locks.tryLock(busyRecovered))
    defer {
      locks.unlock(busyDeletable)
      locks.unlock(busyRecovered)
    }

    // Age and byte caps: the free failure is deleted and the free recovered
    // clone slimmed; the busy ones are left exactly as they were.
    try makePipeline(maxBytes: 1, maxAgeDays: 7, locks: locks).pruneArchives()
    XCTAssertEqual(remaining(), [
      "2026-05-01T000000Z-1", "2026-05-02T000000Z-2", "2026-05-03T000000Z-3", "2026-05-30T000000Z-5",
    ])
    assertSlimmed(freeRecovered)
    for dir in [busyDeletable, busyRecovered] {
      XCTAssertTrue(exists(dir, "chat.db"), "a busy archive is never slimmed: \(dir.lastPathComponent)")
      XCTAssertTrue(exists(dir, "chat.db-shm"), dir.lastPathComponent)
    }

    // Count cap: retention 1 removes every free archive but the newest.
    try makePipeline(retention: 1, locks: locks).pruneArchives()
    XCTAssertEqual(remaining(), ["2026-05-01T000000Z-1", "2026-05-02T000000Z-2", "2026-05-30T000000Z-5"])
    XCTAssertTrue(locks.isLocked(busyDeletable))
    XCTAssertTrue(locks.isLocked(busyRecovered))
  }

  // MARK: - Helpers

  private enum Kind {
    /// No manifest at all.
    case plain
    /// manifest `recovery.recovered = true` plus decodable recovery.json.
    case recovered
    /// manifest without a recovered flag; text only in recovery.json.
    case recoveryJSONOnly
    /// recover.sh finished with a clean `wal_checkpointed` diagnosis.
    case terminalFailure
    /// recover.sh timed out: retryable.
    case retryPending
    /// archive() wrote the first manifest and then threw.
    case noRecoveryYet
  }

  @discardableResult
  private func makeArchive(_ name: String, kind: Kind, clone: Bool, retired: Bool? = nil) throws -> URL {
    let dir = archivesDir.appendingPathComponent(name, isDirectory: true)
    let fm = FileManager.default
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    if clone {
      for file in ["chat.db", "chat.db-shm", "chat.db-wal"] {
        try Data(repeating: 0x11, count: 16).write(to: dir.appendingPathComponent(file))
      }
      let history = dir.appendingPathComponent("wal-history", isDirectory: true)
      try fm.createDirectory(at: history, withIntermediateDirectories: true)
      try Data(repeating: 0x22, count: 16).write(to: history.appendingPathComponent("attempt-1.chat.db-wal"))
    }
    let text = Data("synthetic recovered text".utf8).base64EncodedString()
    let recoveryJSON = Data("{\"schema_version\":1,\"recovered\":{\"text_b64\":\"\(text)\",\"source\":\"wal\"}}".utf8)
    let recovery: ArchiveRecovery?
    switch kind {
    case .plain:
      return dir
    case .recovered:
      recovery = ArchiveRecovery(startedAt: "s", finishedAt: "f", exitCode: 0, recovered: true, error: nil)
      try recoveryJSON.write(to: dir.appendingPathComponent("recovery.json"))
    case .recoveryJSONOnly:
      recovery = nil
      try recoveryJSON.write(to: dir.appendingPathComponent("recovery.json"))
    case .terminalFailure:
      recovery = ArchiveRecovery(
        startedAt: "s", finishedAt: "f", exitCode: 0, recovered: false, error: nil,
        failureCategory: .walCheckpointed
      )
    case .retryPending:
      recovery = ArchiveRecovery(
        startedAt: "s", finishedAt: "f", exitCode: nil, recovered: false, error: "timeout",
        failureCategory: .scriptError
      )
    case .noRecoveryYet:
      recovery = nil
    }
    let manifest = ArchiveManifest(
      detectedAt: "2026-05-01T00:00:00Z",
      rowid: 1,
      guid: "synthetic-guid-\(name)",
      handle: "synthetic-handle",
      editedAt: 1,
      snapshotStartedAt: "s",
      snapshotFinishedAt: "f",
      snapFiles: [:],
      recovery: recovery,
      retired: retired
    )
    try JSONEncoder().encode(manifest).write(to: dir.appendingPathComponent("manifest.json"))
    return dir
  }

  private func makePipeline(
    retention: Int = 100,
    maxBytes: Int64 = 0,
    maxAgeDays: Int = 0,
    locks: ArchiveRecoveryLocks = ArchiveRecoveryLocks(),
    fileManager: FileManager = .default,
    log: @escaping (String) -> Void = { _ in },
    retryPending: ((String) -> Bool)? = nil
  ) -> ArchivePipeline {
    ArchivePipeline(
      liveMessagesDir: root.appendingPathComponent("Messages", isDirectory: true),
      archivesDir: archivesDir,
      recoverScriptURL: root.appendingPathComponent("recover.sh", isDirectory: false),
      retentionLimit: retention,
      maxArchiveBytes: maxBytes,
      maxArchiveAgeDays: maxAgeDays,
      allocatedSizeProbe: { url in
        FileManager.default.fileExists(atPath: url.appendingPathComponent("chat.db").path)
          ? Self.cloneBytes : Self.smallBytes
      },
      now: { [now] in now },
      freeSpaceProbe: { _ in nil },
      recoveryLocks: locks,
      fileManager: fileManager,
      log: log,
      retryPending: retryPending
    )
  }

  private func makeRecoveredScript() throws -> URL {
    let text = Data("synthetic recovered text".utf8).base64EncodedString()
    let url = root.appendingPathComponent("recover-recovered.sh", isDirectory: false)
    let body = """
    #!/usr/bin/env bash
    echo '{"schema_version":1,"recovered":{"text_b64":"\(text)","source":"wal"}}'
    """
    try body.write(to: url, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url
  }

  private func assertSlimmed(_ dir: URL, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertFalse(exists(dir, "chat.db"), "chat.db must be dropped", file: file, line: line)
    XCTAssertFalse(exists(dir, "chat.db-shm"), "chat.db-shm must be dropped", file: file, line: line)
    XCTAssertTrue(exists(dir, "chat.db-wal"), "chat.db-wal must be kept", file: file, line: line)
  }

  private func exists(_ dir: URL, _ relative: String) -> Bool {
    FileManager.default.fileExists(atPath: dir.appendingPathComponent(relative).path)
  }

  private func remaining() -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: archivesDir.path)) ?? [])
      .filter { !$0.hasPrefix(".") }
      .sorted()
  }
}

/// Removes `vanishing` itself just before the pipeline's own removal, the way a
/// GUI delete racing the daemon would, so that removal fails with "no such file".
private final class ConcurrentDeleteFileManager: FileManager {
  private let vanishing: String

  init(vanishing: String) {
    self.vanishing = vanishing
    super.init()
  }

  override func removeItem(at url: URL) throws {
    if url.lastPathComponent == vanishing {
      try? super.removeItem(at: url)
    }
    try super.removeItem(at: url)
  }
}
