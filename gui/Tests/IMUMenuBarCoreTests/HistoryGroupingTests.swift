import Foundation
import XCTest
@testable import IMUMenuBarCore

final class HistoryGroupingTests: XCTestCase {
  private func entry(
    _ id: String,
    guid: String?,
    recovered: Bool = false,
    text: String? = nil,
    category: RecoveryFailureCategory? = nil,
    state: String? = nil
  ) -> ArchiveHistoryEntryDTO {
    ArchiveHistoryEntryDTO(
      id: id,
      detectedAt: "2026-05-01T00:00:00.000Z",
      handle: "+15550001111",
      rowid: 1,
      recovered: recovered,
      text: text,
      error: nil,
      archivePath: "/Users/example/archives/\(id)",
      failureCategory: category,
      compactionState: state,
      guid: guid
    )
  }

  func testRetriesOfOneGuidCollapseToNewestRow() {
    let groups = HistoryGroup.group([
      entry("2026-05-01T000003Z-7", guid: "G-A"),
      entry("2026-05-01T000002Z-7", guid: "G-A"),
      entry("2026-05-01T000001Z-9", guid: "G-B"),
      entry("2026-05-01T000000Z-7", guid: "G-A")
    ])

    XCTAssertEqual(groups.count, 2)
    XCTAssertEqual(groups[0].id, "2026-05-01T000003Z-7")
    XCTAssertEqual(groups[0].attemptCount, 3)
    XCTAssertEqual(
      groups[0].archiveIds,
      ["2026-05-01T000003Z-7", "2026-05-01T000002Z-7", "2026-05-01T000000Z-7"]
    )
    XCTAssertEqual(groups[1].attemptCount, 1)
  }

  func testEntriesWithoutGuidAreNeverMerged() {
    let groups = HistoryGroup.group([
      entry("2026-05-01T000002Z-1", guid: nil),
      entry("2026-05-01T000001Z-1", guid: ""),
      entry("2026-05-01T000000Z-1", guid: nil)
    ])
    XCTAssertEqual(groups.map(\.attemptCount), [1, 1, 1])
  }

  func testRecoveredAttemptIsPreferredOverANewerFailedOne() {
    let groups = HistoryGroup.group([
      entry("2026-05-01T000002Z-3", guid: "G", category: .walCheckpointed),
      entry("2026-05-01T000001Z-3", guid: "G", recovered: true, text: "hi")
    ])
    XCTAssertEqual(groups.count, 1)
    XCTAssertTrue(groups[0].recovered)
    XCTAssertEqual(groups[0].primary.id, "2026-05-01T000001Z-3")
  }

  func testFullyCompactedTreatsSlimmedAsDoneAndPartialAsRetryable() {
    let done = HistoryGroup.group([
      entry("2026-05-01T000002Z-3", guid: "G", state: "compacted"),
      entry("2026-05-01T000001Z-3", guid: "G", state: "slimmed")
    ])
    XCTAssertTrue(done[0].isFullyCompacted)

    let partial = HistoryGroup.group([
      entry("2026-05-01T000002Z-3", guid: "G", state: "compacted"),
      entry("2026-05-01T000001Z-3", guid: "G", state: "partial")
    ])
    XCTAssertFalse(partial[0].isFullyCompacted)
  }

  @MainActor
  func testMenuBarModelCountsUniqueEvents() {
    let model = MenuBarModel(pinger: AlwaysUpPinger(), entryProvider: FixedEntryProvider(entries: [
      entry("2026-05-01T000003Z-7", guid: "G-A"),
      entry("2026-05-01T000002Z-7", guid: "G-A"),
      entry("2026-05-01T000001Z-7", guid: "G-A"),
      entry("2026-05-01T000000Z-9", guid: "G-B", recovered: true, text: "ok")
    ]))
    model.refresh()

    XCTAssertEqual(model.recentEntries.count, 4, "Disk still sums every archive")
    XCTAssertEqual(model.recentGroups.count, 2)
    XCTAssertEqual(model.recentGroups.filter { !$0.recovered }.count, 1)
    XCTAssertEqual(model.filteredGroups.count, 2)
  }

  // MARK: - Row reason text

  func testRowTitleUsesShortReasonForEachCategory() {
    let expected: [RecoveryFailureCategory: String] = [
      .walCheckpointed: "Not recoverable — erased before capture",
      .walBufferMiss: "Not recoverable — erased before capture (buffer checked)",
      .unknownHandle: "Not recoverable — sender not found",
      .notInLocalWAL: "Not recoverable — never reached this Mac",
      .attachmentOnly: "Not recoverable — attachment only, no text",
      .overflowUnfollowed: "Not recoverable — too long, overflow pages gone",
      .predatesMonitoring: "Not recoverable — sent before monitoring started",
      .scriptError: "Not recoverable — recovery script failed",
      .unknown: "Not recoverable — cause unknown"
    ]
    XCTAssertEqual(Set(expected.keys), Set(RecoveryFailureCategory.allCases), "every category needs a reason")
    for (category, title) in expected {
      XCTAssertEqual(entry("2026-05-01T000000Z-1", guid: nil, category: category).historyTitle, title)
    }
  }

  func testRowTitlePrefersRecoveredTextAndNeverShowsBarePlaceholder() {
    XCTAssertEqual(
      entry("2026-05-01T000000Z-1", guid: nil, recovered: true, text: "hello").historyTitle,
      "hello"
    )
    let bare = entry("2026-05-01T000000Z-1", guid: nil).historyTitle
    XCTAssertEqual(bare, "Not recoverable — cause unknown")
    XCTAssertFalse(bare.contains("(text not recoverable)"))
  }
}

private struct AlwaysUpPinger: DaemonPinging {
  func ping() -> Bool { true }
}

private struct FixedEntryProvider: RecoveryEntryProviding {
  let entries: [ArchiveHistoryEntryDTO]
  func recentEntries(limit _: Int) -> [ArchiveHistoryEntryDTO] { entries }
}
