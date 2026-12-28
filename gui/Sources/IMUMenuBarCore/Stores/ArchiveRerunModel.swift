import Foundation
import SwiftUI

/// Runs the daemon's `rerun` op for an archive. Async so the blocking socket
/// call (up to a full recover.sh run) never sits on the main thread.
public protocol ArchiveRerunning {
  func rerunArchive(id: String) async -> RerunResult
}

public struct DaemonArchiveRerunner: ArchiveRerunning {
  private let client: DaemonControlClienting

  public init(client: DaemonControlClienting = DaemonControlClient()) {
    self.client = client
  }

  public func rerunArchive(id: String) async -> RerunResult {
    let client = client
    return await Task.detached(priority: .userInitiated) {
      client.rerun(id: id)
    }.value
  }
}

/// State behind the detail view's "Re-run recovery" button.
@MainActor
public final class ArchiveRerunModel: ObservableObject {
  public enum State: Equatable {
    case idle
    case running
    case recovered
    case notRecovered(RecoveryFailureCategory?)
    case failed(reason: String)
  }

  @Published public private(set) var state: State = .idle

  private let rerunner: ArchiveRerunning
  private let detailLoader: RecoveryDetailLoading

  public init(
    rerunner: ArchiveRerunning,
    detailLoader: RecoveryDetailLoading = FileSystemRecoveryDetailLoader()
  ) {
    self.rerunner = rerunner
    self.detailLoader = detailLoader
  }

  public var isRunning: Bool {
    state == .running
  }

  public var statusMessage: String? {
    switch state {
    case .idle:
      return nil
    case .running:
      return "Re-running recovery..."
    case .recovered:
      return "Re-run recovered the message"
    case let .notRecovered(category):
      if let category {
        return "Re-run found nothing — \(category.rawValue)"
      }
      return "Re-run found nothing"
    case let .failed(reason):
      return "Re-run failed: \(reason)"
    }
  }

  public var statusSystemImage: String? {
    switch state {
    case .idle:
      return nil
    case .running:
      return "arrow.clockwise"
    case .recovered:
      return "checkmark.circle"
    case .notRecovered:
      return "xmark.circle"
    case .failed:
      return "exclamationmark.triangle"
    }
  }

  /// Re-runs recovery for `id` and returns the archive's reloaded detail, or
  /// `nil` when the daemon refused or the detail could not be reloaded. A
  /// second call while one is running is ignored (the daemon would refuse it
  /// as `busy` anyway).
  public func rerun(id: String, archiveDir: URL) async -> RecoveryDetail? {
    guard !isRunning else { return nil }
    state = .running
    let result = await rerunner.rerunArchive(id: id)
    guard result.ok else {
      state = .failed(reason: Self.reason(for: result))
      return nil
    }
    state = result.recovered ? .recovered : .notRecovered(result.failureCategory)
    return try? detailLoader.load(archiveDir: archiveDir)
  }

  private static func reason(for result: RerunResult) -> String {
    switch result.errorCode {
    case "busy":
      return "a recovery is already running for this archive"
    case "no_evidence":
      return "this archive has no WAL or database snapshot left to scan"
    case "already_recovered":
      return "this archive already holds recovered text"
    case "unavailable", "read_only", "unsupported":
      return "the running daemon does not support re-run; update it"
    default:
      return result.errorMessage ?? "unknown error"
    }
  }
}
