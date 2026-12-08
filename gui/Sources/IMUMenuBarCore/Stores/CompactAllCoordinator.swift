import Foundation

/// What "Compact all" would touch, split by whether the archive recovered text.
public struct CompactAllPlan: Equatable {
  /// Archives with recovered text: compacting keeps that text (the existing,
  /// safe operation — the daemon refuses it otherwise).
  public let recoveredIds: [String]
  /// Archives that recovered nothing: compacting needs `force` and destroys
  /// the only remaining evidence, so it gets its own confirmation.
  public let failedIds: [String]
  /// Current on-disk size of the `failedIds` archives (what the second prompt
  /// offers to free). Approximate: manifest + recovery.json are kept.
  public let failedBytes: Int64

  public init(recoveredIds: [String], failedIds: [String], failedBytes: Int64) {
    self.recoveredIds = recoveredIds
    self.failedIds = failedIds
    self.failedBytes = failedBytes
  }

  /// Compacted and slimmed archives have nothing left to drop and are skipped;
  /// "partial" ones are retried.
  public init(entries: [ArchiveHistoryEntryDTO], bytesForArchiveId: (String) -> Int64) {
    let candidates = entries.filter(\.isCompactable)
    let failed = candidates.filter { !$0.recovered }.map(\.id)
    self.init(
      recoveredIds: candidates.filter(\.recovered).map(\.id),
      failedIds: failed,
      failedBytes: failed.reduce(0) { $0 + bytesForArchiveId($1) }
    )
  }

  public var isEmpty: Bool { recoveredIds.isEmpty && failedIds.isEmpty }
}

public struct CompactBatchResult: Equatable {
  public var ok: Int
  public var failed: Int
  public var bytesReclaimed: Int64

  public init(ok: Int = 0, failed: Int = 0, bytesReclaimed: Int64 = 0) {
    self.ok = ok
    self.failed = failed
    self.bytesReclaimed = bytesReclaimed
  }
}

/// Drives the History window's two-step "Compact all": first the archives with
/// recovered text (as before), then — only after a second, explicit
/// confirmation — the archives that recovered nothing, with `force: true`.
/// Lives in the core target so the gating is unit-testable without SwiftUI.
@MainActor
public final class CompactAllCoordinator: ObservableObject {
  public enum Prompt: Equatable {
    /// "Compact N archives?" — keeps recovered text.
    case recovered(count: Int)
    /// "N archives recovered nothing. Delete their database snapshots to free X?"
    case failed(count: Int, bytes: Int64)
  }

  public typealias Runner = (_ ids: [String], _ force: Bool) async -> CompactBatchResult

  @Published public private(set) var prompt: Prompt?
  @Published public private(set) var isRunning = false
  /// Totals of the last finished run, across both steps.
  @Published public private(set) var lastResult: CompactBatchResult?

  private let run: Runner
  private var plan: CompactAllPlan?
  private var totals = CompactBatchResult()

  public init(run: @escaping Runner) {
    self.run = run
  }

  /// Opens the first applicable prompt. With no recovered-text archives the
  /// flow starts directly at the destructive prompt — the user still has to
  /// confirm it explicitly.
  public func start(plan: CompactAllPlan) {
    guard !isRunning, prompt == nil, !plan.isEmpty else { return }
    self.plan = plan
    totals = CompactBatchResult()
    lastResult = nil
    if !plan.recoveredIds.isEmpty {
      prompt = .recovered(count: plan.recoveredIds.count)
    } else {
      prompt = .failed(count: plan.failedIds.count, bytes: plan.failedBytes)
    }
  }

  /// Confirms the open prompt. The prompt is cleared synchronously (before
  /// any await) so a dismissal racing the button action sees it resolved.
  @discardableResult
  public func confirm() -> Task<Void, Never>? {
    guard let current = prompt, let plan else { return nil }
    prompt = nil
    isRunning = true
    return Task { @MainActor in
      switch current {
      case .recovered:
        accumulate(await run(plan.recoveredIds, false))
        isRunning = false
        if plan.failedIds.isEmpty {
          finish()
        } else {
          prompt = .failed(count: plan.failedIds.count, bytes: plan.failedBytes)
        }
      case .failed:
        accumulate(await run(plan.failedIds, true))
        isRunning = false
        finish()
      }
    }
  }

  /// Declines the open prompt. Declining the second (destructive) prompt keeps
  /// whatever the first step already reclaimed as the reported result.
  public func cancel() {
    guard let current = prompt else { return }
    prompt = nil
    if case .failed = current, totals != CompactBatchResult() {
      finish()
    } else {
      plan = nil
    }
  }

  private func accumulate(_ result: CompactBatchResult) {
    totals.ok += result.ok
    totals.failed += result.failed
    totals.bytesReclaimed += result.bytesReclaimed
  }

  private func finish() {
    lastResult = totals
    plan = nil
  }
}
