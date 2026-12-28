import Foundation
import XCTest
@testable import IMUCore

/// Review D3 (PR #215): D1's fix leaves only `protecting` out of the byte total,
/// but the newest archive is also protected and still counted. When a retry
/// re-archives an OLDER event (so `protecting` is not the newest) and the newest
/// archive is a newer event's full clone still pending retry, that protected
/// clone alone exceeds `archive_max_bytes`. The byte cap then deletes every
/// compacted archive — the only copy of recovered text — without ever meeting
/// the cap, the exact failure D1 was meant to rule out.
///
/// Path: `archive_max_bytes` lowered to 1 GiB (as docs suggest), ~1.2 GB
/// chat.db. Events A and B both time out in one scan (`.willRetry`, no slim);
/// the next scan retries A into its own older directory.
final class ReviewD3ByteCapWipesRecoveredOnRetryTests: XCTestCase {
  private var root: URL!
  private var archivesDir: URL!

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("imu-review-d3-\(UUID().uuidString)", isDirectory: true)
    archivesDir = root.appendingPathComponent("archives", isDirectory: true)
    try FileManager.default.createDirectory(at: archivesDir, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: root)
  }

  func testByteCapDoesNotWipeRecoveredArchivesWhenProtectedClonesAloneExceedCap() throws {
    let sizes: [String: Int64] = [
      "2026-05-01T000000Z-1": 40_000,          // compacted, recovered text
      "2026-05-02T000000Z-2": 40_000,          // compacted, recovered text
      "2026-05-03T000000Z-3": 1_200_000_000,   // event A: being retried now (protecting)
      "2026-05-04T000000Z-4": 1_200_000_000,   // event B: newest, pending retry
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
      sizes.keys.sorted(),
      "byte cap deleted recovered archives although removing them cannot satisfy the cap"
    )
  }
}
