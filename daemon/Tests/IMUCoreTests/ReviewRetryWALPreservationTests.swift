import Foundation
import XCTest
@testable import IMUCore

/// Review proof (PR #200, D1): a retry reuses the first attempt's archive
/// directory and re-clones the live chat.db-wal over the first attempt's copy.
/// The first copy — taken seconds after the unsend, before any checkpoint — is
/// the evidence most likely to still hold the frame; once the live WAL has been
/// checkpointed, the retry destroys it. Before the PR each attempt had its own
/// directory, so the first WAL copy survived.
final class ReviewRetryWALPreservationTests: XCTestCase {
  private var root: URL!

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("imu-review-d1-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }

  override func tearDown() {
    if let root {
      try? FileManager.default.removeItem(at: root)
    }
    root = nil
  }

  func testRetryDoesNotDestroyFirstAttemptWALCopy() throws {
    let live = root.appendingPathComponent("live", isDirectory: true)
    try FileManager.default.createDirectory(at: live, withIntermediateDirectories: true)
    try Data(repeating: 0x11, count: 4096).write(to: live.appendingPathComponent("chat.db"))
    let firstWAL = Data(repeating: 0xA1, count: 2048) // pre-checkpoint WAL, holds the frame
    try firstWAL.write(to: live.appendingPathComponent("chat.db-wal"))
    try Data(repeating: 0x33, count: 512).write(to: live.appendingPathComponent("chat.db-shm"))

    let script = root.appendingPathComponent("recover-crash.sh")
    try "#!/usr/bin/env bash\nexit 3\n".write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

    let archivesDir = root.appendingPathComponent("archives", isDirectory: true)
    let pipeline = ArchivePipeline(
      liveMessagesDir: live,
      archivesDir: archivesDir,
      recoverScriptURL: script,
      freeSpaceProbe: { _ in nil }
    )
    let event = RetractionDetected(rowid: 1, guid: "guid-d1", handle: "+15550001000", editedAt: 1)

    // Attempt 1: script error → retryable.
    let first = try pipeline.archive(event: event, detectedAt: Date(timeIntervalSince1970: 1_800_000_000))
    XCTAssertFalse(first.isTerminalDiagnosis)

    // Messages checkpoints the WAL before the retry.
    try Data(repeating: 0x00, count: 32).write(to: live.appendingPathComponent("chat.db-wal"))

    // Attempt 2.
    _ = try pipeline.archive(event: event, detectedAt: Date(timeIntervalSince1970: 1_800_000_060))

    let fm = FileManager.default
    var found = false
    if let walker = fm.enumerator(at: archivesDir, includingPropertiesForKeys: nil) {
      for case let url as URL in walker where (try? Data(contentsOf: url)) == firstWAL {
        found = true
      }
    }
    XCTAssertTrue(found, "the first attempt's chat.db-wal copy was overwritten by the retry")
  }
}
