import Foundation
import XCTest
@testable import IMUCore

/// #189: archives are bounded by allocated bytes and age, not only by count.
final class ArchivePruneCapsTests: XCTestCase {
  private var root: URL!
  private var archivesDir: URL!

  /// 2026-05-31T00:00:00Z — the archives below are named relative to this.
  private let now = Date(timeIntervalSince1970: 1_780_185_600)

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("imu-prune-\(UUID().uuidString)", isDirectory: true)
    archivesDir = root.appendingPathComponent("archives", isDirectory: true)
    try FileManager.default.createDirectory(at: archivesDir, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: root)
  }

  func testByteCapDeletesOldestUntilTotalFits() throws {
    let names = ["2026-05-01T000000Z-1", "2026-05-02T000000Z-2", "2026-05-03T000000Z-3", "2026-05-04T000000Z-4"]
    try names.forEach(makeArchive)
    let pipeline = makePipeline(maxBytes: 250, sizes: Dictionary(uniqueKeysWithValues: names.map { ($0, 100) }))

    try pipeline.pruneArchives()

    XCTAssertEqual(remaining(), ["2026-05-03T000000Z-3", "2026-05-04T000000Z-4"])
  }

  func testByteCapCountsCompactedArchivesByTheirRealSize() throws {
    let sizes: [String: Int64] = [
      "2026-05-01T000000Z-1": 1_000,  // full clone
      "2026-05-02T000000Z-2": 10,     // compacted
      "2026-05-03T000000Z-3": 10,     // compacted
      "2026-05-04T000000Z-4": 1_000,  // newest, full clone
    ]
    try sizes.keys.forEach(makeArchive)
    let pipeline = makePipeline(maxBytes: 1_500, sizes: sizes)

    try pipeline.pruneArchives()

    // Only the oldest full clone has to go; the small compacted ones fit.
    XCTAssertEqual(remaining(), ["2026-05-02T000000Z-2", "2026-05-03T000000Z-3", "2026-05-04T000000Z-4"])
  }

  func testByteCapNeverDeletesTheNewestArchive() throws {
    // The older archive is a full clone, so the cap removes it even though the
    // newest alone stays over the cap (a compacted one would be kept; see D3).
    let sizes: [String: Int64] = [
      "2026-05-01T000000Z-1": ArchivePipeline.fullCloneMinBytes,
      "2026-05-04T000000Z-4": 100,
    ]
    try sizes.keys.forEach(makeArchive)
    let pipeline = makePipeline(maxBytes: 10, sizes: sizes)

    try pipeline.pruneArchives()

    XCTAssertEqual(remaining(), ["2026-05-04T000000Z-4"])
  }

  func testAgeCapDeletesArchivesOlderThanMaxAge() throws {
    // 40, 20 and 1 days before `now`.
    let names = ["2026-04-21T000000Z-1", "2026-05-11T000000Z-2", "2026-05-30T000000Z-3"]
    try names.forEach(makeArchive)
    let pipeline = makePipeline(maxAgeDays: 30)

    try pipeline.pruneArchives()

    XCTAssertEqual(remaining(), ["2026-05-11T000000Z-2", "2026-05-30T000000Z-3"])
  }

  func testAgeCapNeverDeletesTheNewestArchive() throws {
    let names = ["2026-01-01T000000Z-1", "2026-01-02T000000Z-2"]
    try names.forEach(makeArchive)
    let pipeline = makePipeline(maxAgeDays: 30)

    try pipeline.pruneArchives()

    XCTAssertEqual(remaining(), ["2026-01-02T000000Z-2"])
  }

  func testProtectedArchiveSurvivesAgeAndByteCaps() throws {
    // A retry reuses an older directory; the archive this run just wrote must
    // not be pruned out from under the caller.
    let names = ["2026-01-01T000000Z-1", "2026-05-30T000000Z-2"]
    try names.forEach(makeArchive)
    let pipeline = makePipeline(
      maxBytes: 10,
      maxAgeDays: 30,
      sizes: Dictionary(uniqueKeysWithValues: names.map { ($0, 100) })
    )

    try pipeline.pruneArchives(protecting: archivesDir.appendingPathComponent(names[0], isDirectory: true))

    XCTAssertEqual(remaining(), names)
  }

  func testZeroDisablesByteAndAgeCaps() throws {
    let names = ["2020-01-01T000000Z-1", "2020-01-02T000000Z-2", "2020-01-03T000000Z-3"]
    try names.forEach(makeArchive)
    let pipeline = makePipeline(maxBytes: 0, maxAgeDays: 0, sizes: Dictionary(uniqueKeysWithValues: names.map { ($0, Int64.max / 4) }))

    try pipeline.pruneArchives()

    XCTAssertEqual(remaining(), names)
  }

  func testCountCapStillAppliesBeforeByteAndAgeCaps() throws {
    let names = ["2026-05-27T000000Z-1", "2026-05-28T000000Z-2", "2026-05-29T000000Z-3", "2026-05-30T000000Z-4"]
    try names.forEach(makeArchive)
    let pipeline = makePipeline(retention: 3, maxBytes: 150, maxAgeDays: 30, sizes: Dictionary(uniqueKeysWithValues: names.map { ($0, 50) }))

    try pipeline.pruneArchives()

    XCTAssertEqual(remaining(), ["2026-05-28T000000Z-2", "2026-05-29T000000Z-3", "2026-05-30T000000Z-4"])
  }

  func testCountCapNeverDeletesTheProtectedArchive() throws {
    let names = ["2026-05-01T000000Z-1", "2026-05-02T000000Z-2", "2026-05-03T000000Z-3"]
    try names.forEach(makeArchive)
    let pipeline = makePipeline(retention: 1)

    // A retry reused the oldest directory; the count cap must not delete it.
    try pipeline.pruneArchives(protecting: archivesDir.appendingPathComponent(names[0], isDirectory: true))

    XCTAssertEqual(remaining(), ["2026-05-01T000000Z-1", "2026-05-03T000000Z-3"])
  }

  func testAllocatedSizeCountsBlocksNotLogicalLength() throws {
    let dir = archivesDir.appendingPathComponent("2026-05-01T000000Z-1", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try Data(repeating: 0x41, count: 10).write(to: dir.appendingPathComponent("manifest.json"))
    let nested = dir.appendingPathComponent("wal-history", isDirectory: true)
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    try Data(repeating: 0x42, count: 10_000).write(to: nested.appendingPathComponent("a.chat.db-wal"))

    let allocated = ArchivePipeline.allocatedSize(of: dir)

    // Both files are counted, and each occupies at least one whole block.
    XCTAssertGreaterThanOrEqual(allocated, 10_000)
    XCTAssertEqual(allocated % 512, 0, "allocated size is a whole number of blocks")
  }

  /// Every cap removes an archive while holding its recovery lock, so a rerun
  /// cannot start on it mid-removal, and leaves one a rerun already holds.
  func testEveryCapRemovesArchivesUnderTheirRecoveryLock() throws {
    let cases: [(label: String, retention: Int, maxBytes: Int64, maxAgeDays: Int)] = [
      ("count", 1, 0, 0),
      ("age", 100, 0, 30),
      ("bytes", 100, 150, 0),
    ]
    for testCase in cases {
      try? FileManager.default.removeItem(at: archivesDir)
      try FileManager.default.createDirectory(at: archivesDir, withIntermediateDirectories: true)
      // 40, 39 and 1 days before `now`; the middle one is held by a "rerun".
      let names = ["2026-04-21T000000Z-1", "2026-04-22T000000Z-2", "2026-05-30T000000Z-3"]
      try names.forEach(makeArchive)
      let locks = ArchiveRecoveryLocks()
      let recorder = LockRecordingFileManager()
      let pipeline = makePipeline(
        retention: testCase.retention,
        maxBytes: testCase.maxBytes,
        maxAgeDays: testCase.maxAgeDays,
        sizes: Dictionary(uniqueKeysWithValues: names.map { ($0, ArchivePipeline.fullCloneMinBytes) }),
        locks: locks,
        fileManager: recorder
      )
      recorder.isLocked = { locks.isLocked($0) }
      let held = archivesDir.appendingPathComponent(names[1], isDirectory: true)
      XCTAssertTrue(locks.tryLock(held))

      try pipeline.pruneArchives()

      XCTAssertEqual(recorder.removals.map(\.name), [names[0]], testCase.label)
      XCTAssertEqual(recorder.removals.map(\.locked), [true], "\(testCase.label): removed without the lock")
      XCTAssertEqual(remaining(), [names[1], names[2]], testCase.label)
      XCTAssertFalse(locks.isLocked(archivesDir.appendingPathComponent(names[0])), testCase.label)
      locks.unlock(held)
    }
  }

  // MARK: - Helpers

  private func makePipeline(
    retention: Int = 100,
    maxBytes: Int64 = 0,
    maxAgeDays: Int = 0,
    sizes: [String: Int64] = [:],
    locks: ArchiveRecoveryLocks = ArchiveRecoveryLocks(),
    fileManager: FileManager = .default
  ) -> ArchivePipeline {
    ArchivePipeline(
      liveMessagesDir: root.appendingPathComponent("Messages", isDirectory: true),
      archivesDir: archivesDir,
      recoverScriptURL: root.appendingPathComponent("recover.sh", isDirectory: false),
      retentionLimit: retention,
      maxArchiveBytes: maxBytes,
      maxArchiveAgeDays: maxAgeDays,
      allocatedSizeProbe: { sizes[$0.lastPathComponent] ?? 0 },
      now: { [now] in now },
      freeSpaceProbe: { _ in nil },
      recoveryLocks: locks,
      fileManager: fileManager
    )
  }

  private func makeArchive(_ name: String) throws {
    try FileManager.default.createDirectory(
      at: archivesDir.appendingPathComponent(name, isDirectory: true),
      withIntermediateDirectories: true
    )
  }

  private func remaining() -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: archivesDir.path)) ?? [])
      .filter { !$0.hasPrefix(".") }
      .sorted()
  }
}

/// Records, for each archive removed, whether its recovery lock was held.
private final class LockRecordingFileManager: FileManager {
  var isLocked: (URL) -> Bool = { _ in false }
  private(set) var removals: [(name: String, locked: Bool)] = []

  override func removeItem(at url: URL) throws {
    removals.append((url.lastPathComponent, isLocked(url)))
    try super.removeItem(at: url)
  }
}
