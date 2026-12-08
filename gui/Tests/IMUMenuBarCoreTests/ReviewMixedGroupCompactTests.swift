import Foundation
import XCTest
@testable import IMUMenuBarCore

/// Review proof (PR #202, D1): the History detail sheet's Compact button runs
///   model.compact(ids: group.entries.filter(\.isCompactable).map(\.id),
///                 force: !entry.recovered)     // entry == group.primary
/// (gui/Sources/IMUMenuBar/Views/RecoveryDetailView.swift). Retries only exist
/// because earlier attempts failed, so a multi-attempt group whose primary
/// recovered always also holds failed archives. Those are sent force=false and
/// the daemon refuses them with no_recovered_text, so the user-confirmed
/// "Compact" reports failure and leaves the failed retries' snapshots behind.
final class ReviewMixedGroupCompactTests: XCTestCase {
  /// Mirrors ArchiveCompactor: no force + no recovered text → refused.
  private final class DaemonLikeCompactor: ArchiveCompacting {
    let recoveredIds: Set<String>
    init(recoveredIds: Set<String>) { self.recoveredIds = recoveredIds }
    func compactArchive(id: String, force: Bool) -> CompactResult {
      if !force, !recoveredIds.contains(id) {
        return CompactResult(ok: false, errorMessage: "no_recovered_text")
      }
      return CompactResult(ok: true, bytesReclaimed: 1_000)
    }
  }

  private struct Pinger: DaemonPinging { func ping() -> Bool { true } }

  private func entry(_ id: String, recovered: Bool) -> ArchiveHistoryEntryDTO {
    ArchiveHistoryEntryDTO(
      id: id, detectedAt: "2026-05-01T00:00:00.000Z", handle: "+15550001111",
      rowid: 3, recovered: recovered, text: recovered ? "hi" : nil, error: nil,
      archivePath: "/Users/example/archives/\(id)",
      failureCategory: recovered ? nil : .walCheckpointed, guid: "G"
    )
  }

  @MainActor
  func testDetailCompactOfRecoveredGroupWithFailedRetriesSucceeds() {
    let groups = HistoryGroup.group([
      entry("2026-05-01T000002Z-3", recovered: true),
      entry("2026-05-01T000001Z-3", recovered: false),
      entry("2026-05-01T000000Z-3", recovered: false)
    ])
    let group = groups[0]
    XCTAssertTrue(group.recovered)
    let model = MenuBarModel(
      pinger: Pinger(),
      archiveCompactor: DaemonLikeCompactor(recoveredIds: ["2026-05-01T000002Z-3"])
    )

    // Exactly what RecoveryDetailView's "Compact" alert button does.
    let entry = group.primary
    let compactableIds = group.entries.filter(\.isCompactable).map(\.id)
    let result = model.compact(ids: compactableIds, force: !entry.recovered)

    XCTAssertTrue(result.ok, "confirmed Compact on a recovered row fails: \(result.errorMessage ?? "")")
    XCTAssertNil(model.lastActionError)
  }
}
