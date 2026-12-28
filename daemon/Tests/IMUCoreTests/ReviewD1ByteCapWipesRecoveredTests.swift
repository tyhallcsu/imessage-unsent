import Foundation
import XCTest
@testable import IMUCore

/// Review D1 (PR #215): `archive()` prunes BEFORE the new archive is compacted,
/// so a fresh full `chat.db` clone that alone exceeds `archive_max_bytes`
/// makes the byte cap delete every older archive — including compacted ones
/// that hold the only durable copy of recovered text — even though deleting
/// them cannot bring the total under the cap.
final class ReviewD1ByteCapWipesRecoveredTests: XCTestCase {
  private var root: URL!
  private var archivesDir: URL!

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("imu-review-d1-\(UUID().uuidString)", isDirectory: true)
    archivesDir = root.appendingPathComponent("archives", isDirectory: true)
    try FileManager.default.createDirectory(at: archivesDir, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: root)
  }

  func testByteCapDoesNotWipeRecoveredArchivesWhenNewCloneAloneExceedsCap() throws {
    // e.g. archive_max_bytes lowered to 1 GiB (as docs suggest) with a ~1.1 GB chat.db.
    let sizes: [String: Int64] = [
      "2026-05-01T000000Z-1": 40_000,          // compacted, recovered text
      "2026-05-02T000000Z-2": 40_000,          // compacted, recovered text
      "2026-05-03T000000Z-3": 1_200_000_000,   // just written, not yet compacted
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
      protecting: archivesDir.appendingPathComponent("2026-05-03T000000Z-3", isDirectory: true)
    )

    let left = try FileManager.default.contentsOfDirectory(atPath: archivesDir.path)
      .filter { !$0.hasPrefix(".") }.sorted()
    XCTAssertEqual(
      left,
      ["2026-05-01T000000Z-1", "2026-05-02T000000Z-2", "2026-05-03T000000Z-3"],
      "byte cap deleted recovered archives although removing them cannot satisfy the cap"
    )
  }
}
