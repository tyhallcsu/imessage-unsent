import Foundation
import XCTest
@testable import IMUMenuBarCore

@MainActor
final class ArchiveRerunModelTests: XCTestCase {
  private let archiveURL = URL(fileURLWithPath: "/Users/example/archives/archive-1", isDirectory: true)

  func testRerunIsRunningWhileInFlightThenReloadsRecoveredDetail() async {
    let gate = RerunGate()
    let detail = makeDetail(recoveredText: "hello again")
    let rerunner = StubRerunner(result: RerunResult(ok: true, recovered: true, text: "hello again"), gate: gate)
    let model = ArchiveRerunModel(rerunner: rerunner, detailLoader: StubDetailLoader(detail: detail))

    let task = Task { await model.rerun(id: "archive-1", archiveDir: archiveURL) }
    await Task.yield()
    await Task.yield()

    XCTAssertTrue(model.isRunning)
    XCTAssertEqual(model.statusMessage, "Re-running recovery...")
    // A second tap while running is ignored, not queued.
    let ignored = await model.rerun(id: "archive-1", archiveDir: archiveURL)
    XCTAssertNil(ignored)

    gate.open()
    let reloaded = await task.value

    XCTAssertEqual(reloaded, detail)
    XCTAssertEqual(model.state, .recovered)
    XCTAssertFalse(model.isRunning)
    XCTAssertEqual(rerunner.calls, ["archive-1"])
  }

  func testRerunWithoutTextReportsCategoryAndStillReloads() async {
    let detail = makeDetail(recoveredText: nil)
    let model = ArchiveRerunModel(
      rerunner: StubRerunner(result: RerunResult(ok: true, failureCategory: .overflowUnfollowed)),
      detailLoader: StubDetailLoader(detail: detail)
    )

    let reloaded = await model.rerun(id: "archive-1", archiveDir: archiveURL)

    XCTAssertEqual(reloaded, detail)
    XCTAssertEqual(model.state, .notRecovered(.overflowUnfollowed))
    XCTAssertEqual(model.statusMessage, "Re-run found nothing — overflow_unfollowed")
  }

  func testDaemonRefusalSetsFailedStateWithoutReload() async {
    let loader = StubDetailLoader(detail: makeDetail(recoveredText: nil))
    let model = ArchiveRerunModel(
      rerunner: StubRerunner(result: RerunResult(ok: false, errorCode: "busy", errorMessage: "busy")),
      detailLoader: loader
    )

    let reloaded = await model.rerun(id: "archive-1", archiveDir: archiveURL)

    XCTAssertNil(reloaded)
    XCTAssertEqual(model.state, .failed(reason: "a recovery is already running for this archive"))
    XCTAssertEqual(loader.loads, 0)
  }

  func testOlderDaemonWithoutRerunGetsUpdateHint() async {
    let model = ArchiveRerunModel(
      rerunner: StubRerunner(result: RerunResult(ok: false, errorCode: "read_only", errorMessage: "op rerun is not permitted")),
      detailLoader: StubDetailLoader(detail: makeDetail(recoveredText: nil))
    )

    _ = await model.rerun(id: "archive-1", archiveDir: archiveURL)

    XCTAssertEqual(model.state, .failed(reason: "the running daemon does not support re-run; update it"))
  }

  private func makeDetail(recoveredText: String?) -> RecoveryDetail {
    RecoveryDetail(
      id: "archive-1",
      handle: "+15550001234",
      rowid: 42,
      guid: "guid-42",
      detectedAt: "2026-05-05T00:00:00.000Z",
      editedAt: 1_700_000_000,
      recovered: recoveredText != nil,
      recoveredText: recoveredText,
      recoveryError: nil,
      archivePath: archiveURL.path,
      snapshotFiles: ["chat.db-wal"],
      failureCategory: recoveredText == nil ? .overflowUnfollowed : nil
    )
  }
}

private final class StubRerunner: ArchiveRerunning {
  let result: RerunResult
  let gate: RerunGate?
  private(set) var calls: [String] = []

  init(result: RerunResult, gate: RerunGate? = nil) {
    self.result = result
    self.gate = gate
  }

  func rerunArchive(id: String) async -> RerunResult {
    calls.append(id)
    await gate?.wait()
    return result
  }
}

private final class StubDetailLoader: RecoveryDetailLoading {
  let detail: RecoveryDetail
  private(set) var loads = 0

  init(detail: RecoveryDetail) {
    self.detail = detail
  }

  func load(archiveDir _: URL) throws -> RecoveryDetail {
    loads += 1
    return detail
  }
}

private final class RerunGate {
  private var continuation: CheckedContinuation<Void, Never>?
  private var isOpen = false
  private let lock = NSLock()

  func wait() async {
    await withCheckedContinuation { continuation in
      lock.lock()
      if isOpen {
        lock.unlock()
        continuation.resume()
      } else {
        self.continuation = continuation
        lock.unlock()
      }
    }
  }

  func open() {
    lock.lock()
    isOpen = true
    let pending = continuation
    continuation = nil
    lock.unlock()
    pending?.resume()
  }
}
