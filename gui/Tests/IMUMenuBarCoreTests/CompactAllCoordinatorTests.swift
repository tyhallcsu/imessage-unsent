import Foundation
import XCTest
@testable import IMUMenuBarCore

@MainActor
final class CompactAllCoordinatorTests: XCTestCase {
  private final class Recorder {
    var calls: [(ids: [String], force: Bool)] = []
  }

  private func makeCoordinator(_ recorder: Recorder) -> CompactAllCoordinator {
    CompactAllCoordinator { ids, force in
      recorder.calls.append((ids, force))
      return CompactBatchResult(ok: ids.count, failed: 0, bytesReclaimed: Int64(ids.count) * 100)
    }
  }

  private let plan = CompactAllPlan(
    recoveredIds: ["r1", "r2"],
    failedIds: ["f1"],
    failedBytes: 1_100_000_000
  )

  func testPlanSkipsCompactedAndSlimmedAndSplitsByRecovery() {
    func dto(_ id: String, recovered: Bool, state: String?) -> ArchiveHistoryEntryDTO {
      ArchiveHistoryEntryDTO(
        id: id, detectedAt: "2026-05-01T00:00:00.000Z", handle: "+15550001111",
        rowid: 1, recovered: recovered, text: recovered ? "x" : nil, error: nil,
        archivePath: "/Users/test/\(id)", compactionState: state
      )
    }
    let plan = CompactAllPlan(
      entries: [
        dto("r-new", recovered: true, state: nil),
        dto("r-done", recovered: true, state: "compacted"),
        dto("f-new", recovered: false, state: nil),
        dto("f-partial", recovered: false, state: "partial"),
        dto("f-slim", recovered: false, state: "slimmed")
      ],
      bytesForArchiveId: { $0.hasPrefix("f-") ? 10 : 1 }
    )
    XCTAssertEqual(plan.recoveredIds, ["r-new"])
    XCTAssertEqual(plan.failedIds, ["f-new", "f-partial"])
    XCTAssertEqual(plan.failedBytes, 20)
  }

  func testForceIsOnlySentAfterTheSecondConfirmation() async {
    let recorder = Recorder()
    let coordinator = makeCoordinator(recorder)

    coordinator.start(plan: plan)
    XCTAssertEqual(coordinator.prompt, .recovered(count: 2))
    XCTAssertTrue(recorder.calls.isEmpty, "nothing runs before the first confirmation")

    await coordinator.confirm()?.value
    XCTAssertEqual(recorder.calls.count, 1)
    XCTAssertEqual(recorder.calls[0].ids, ["r1", "r2"])
    XCTAssertFalse(recorder.calls[0].force)
    XCTAssertEqual(coordinator.prompt, .failed(count: 1, bytes: 1_100_000_000))
    XCTAssertNil(coordinator.lastResult, "not finished while the second prompt is open")

    await coordinator.confirm()?.value
    XCTAssertEqual(recorder.calls.count, 2)
    XCTAssertEqual(recorder.calls[1].ids, ["f1"])
    XCTAssertTrue(recorder.calls[1].force)
    XCTAssertNil(coordinator.prompt)
    XCTAssertEqual(coordinator.lastResult, CompactBatchResult(ok: 3, failed: 0, bytesReclaimed: 300))
  }

  func testDecliningTheSecondPromptNeverForces() async {
    let recorder = Recorder()
    let coordinator = makeCoordinator(recorder)

    coordinator.start(plan: plan)
    await coordinator.confirm()?.value
    coordinator.cancel()

    XCTAssertEqual(recorder.calls.count, 1)
    XCTAssertFalse(recorder.calls.contains { $0.force })
    XCTAssertNil(coordinator.prompt)
    XCTAssertEqual(coordinator.lastResult, CompactBatchResult(ok: 2, failed: 0, bytesReclaimed: 200))
    XCTAssertNil(coordinator.confirm(), "a stale confirm after cancel does nothing")
  }

  func testCancellingTheFirstPromptRunsNothing() {
    let recorder = Recorder()
    let coordinator = makeCoordinator(recorder)

    coordinator.start(plan: plan)
    coordinator.cancel()

    XCTAssertNil(coordinator.prompt)
    XCTAssertNil(coordinator.lastResult)
    XCTAssertTrue(recorder.calls.isEmpty)
  }

  func testOnlyFailedArchivesStillRequireExplicitConfirmation() async {
    let recorder = Recorder()
    let coordinator = makeCoordinator(recorder)

    coordinator.start(plan: CompactAllPlan(recoveredIds: [], failedIds: ["f1", "f2"], failedBytes: 42))
    XCTAssertEqual(coordinator.prompt, .failed(count: 2, bytes: 42))
    XCTAssertTrue(recorder.calls.isEmpty)

    await coordinator.confirm()?.value
    XCTAssertEqual(recorder.calls.count, 1)
    XCTAssertTrue(recorder.calls[0].force)
  }

  func testNoFailedArchivesFinishesAfterTheFirstStep() async {
    let recorder = Recorder()
    let coordinator = makeCoordinator(recorder)

    coordinator.start(plan: CompactAllPlan(recoveredIds: ["r1"], failedIds: [], failedBytes: 0))
    await coordinator.confirm()?.value

    XCTAssertNil(coordinator.prompt)
    XCTAssertEqual(coordinator.lastResult?.ok, 1)
    XCTAssertFalse(recorder.calls.contains { $0.force })
  }
}
