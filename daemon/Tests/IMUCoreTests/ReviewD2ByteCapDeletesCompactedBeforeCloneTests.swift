import Foundation
import XCTest
@testable import IMUCore

/// Review D2 (PR #215): the byte cap deletes strictly oldest-first, so compacted
/// archives (tens of KB, the only durable copy of recovered text) that are older
/// than a full `chat.db` clone are deleted first even though they free nothing
/// meaningful, and then the clone is deleted anyway. Deleting the clone alone
/// meets the cap. docs/disk-usage.md promises "the cap removes full clones first
/// in practice".
///
/// Realistic path with default compaction settings and `archive_max_bytes`
/// lowered to 1 GiB: event A hits a script error/timeout, so its archive keeps
/// its full ~1.2 GB clone pending retry (`.willRetry`, no slim). Event B arrives
/// next; `archive()` prunes with B protected and A counted.
final class ReviewD2ByteCapDeletesCompactedBeforeCloneTests: XCTestCase {
  private var root: URL!
  private var archivesDir: URL!

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("imu-review-d2-\(UUID().uuidString)", isDirectory: true)
    archivesDir = root.appendingPathComponent("archives", isDirectory: true)
    try FileManager.default.createDirectory(at: archivesDir, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: root)
  }

  func testByteCapDoesNotDeleteCompactedArchivesWhenDeletingTheCloneSuffices() throws {
    let sizes: [String: Int64] = [
      "2026-05-01T000000Z-1": 40_000,          // compacted, recovered text
      "2026-05-02T000000Z-2": 40_000,          // compacted, recovered text
      "2026-05-03T000000Z-3": 1_200_000_000,   // event A: full clone, pending retry
      "2026-05-04T000000Z-4": 1_200_000_000,   // event B: just written
    ]
    for name in sizes.keys {
      try FileManager.default.createDirectory(
        at: archivesDir.appendingPathComponent(name, isDirectory: true),
        withIntermediateDirectories: true
      )
    }
    let pipeline = ArchivePipeline(
      liveMessagesDir: root.appendingPathComponent("Messages", isDirectory: true),
      archivesDir: archivesDir,
      recoverScriptURL: root.appendingPathComponent("recover.sh", isDirectory: false),
      retentionLimit: 25,
      maxArchiveBytes: 1_073_741_824,
      maxArchiveAgeDays: 0,
      allocatedSizeProbe: { sizes[$0.lastPathComponent] ?? 0 },
      freeSpaceProbe: { _ in nil }
    )

    try pipeline.pruneArchives(
      protecting: archivesDir.appendingPathComponent("2026-05-04T000000Z-4", isDirectory: true)
    )

    let left = try FileManager.default.contentsOfDirectory(atPath: archivesDir.path)
      .filter { !$0.hasPrefix(".") }.sorted()
    XCTAssertTrue(left.contains("2026-05-01T000000Z-1"), "compacted recovered archive deleted needlessly: \(left)")
    XCTAssertTrue(left.contains("2026-05-02T000000Z-2"), "compacted recovered archive deleted needlessly: \(left)")
  }
}
