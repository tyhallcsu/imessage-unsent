import Foundation

/// Menu-bar state for the new-release check. Automatic checks are silent on
/// failure; only `checkNow` (the "Check for Updates…" item) reports back.
@MainActor
public final class UpdateCheckModel: ObservableObject {
  /// Set when the cached release is newer than the app.
  @Published public private(set) var availableUpdate: ReleaseInfo?
  @Published public private(set) var isChecking = false

  public let checker: UpdateChecker

  public init(checker: UpdateChecker) {
    self.checker = checker
    refreshFromCache()
  }

  public var automaticEnabled: Bool {
    get { checker.store.automaticEnabled }
    set {
      objectWillChange.send()
      checker.store.automaticEnabled = newValue
    }
  }

  /// Launch / periodic hook. A no-op unless enabled and the backoff for
  /// the last outcome has passed (24 h after success, ~1 h after failure).
  public func checkIfDue() async {
    guard !isChecking, checker.isDue() else { return }
    isChecking = true
    await checker.checkIfDue()
    isChecking = false
    refreshFromCache()
  }

  /// Manual check. Returns the one-line message for the result dialog.
  @discardableResult
  public func checkNow() async -> ManualCheckResult {
    isChecking = true
    let record = await checker.checkNow()
    isChecking = false
    refreshFromCache()
    return Self.manualResult(record: record, appVersion: checker.appVersion)
  }

  public static func manualResult(record: UpdateCheckRecord, appVersion: String) -> ManualCheckResult {
    // A failed check falls back to the last known release only to say so;
    // it never claims "up to date" on stale data.
    guard record.outcome == .ok, let release = record.release else {
      switch record.outcome {
      case .rateLimited:
        return ManualCheckResult(message: "Couldn't check for updates — GitHub's rate limit was reached. Try again later.", release: nil)
      case .noRelease:
        return ManualCheckResult(message: "No published release was found.", release: nil)
      case .failed, .ok:
        guard let reason = record.trimmedFailureReason else {
          return ManualCheckResult(message: "Couldn't reach GitHub to check for updates.", release: nil)
        }
        return ManualCheckResult(
          message: "Couldn't reach GitHub to check for updates: \(reason).",
          release: nil,
          hint: record.connectionHint
        )
      }
    }
    let status = UpdateStatus.evaluate(appVersion: appVersion, latest: release)
    if case .updateAvailable = status {
      return ManualCheckResult(message: status.message, release: release)
    }
    return ManualCheckResult(message: status.message, release: nil)
  }

  private func refreshFromCache() {
    if case let .updateAvailable(_, latest)? = checker.cachedStatus() {
      availableUpdate = latest
    } else {
      availableUpdate = nil
    }
  }
}

/// Outcome of "Check for Updates…": a message, plus the release to open
/// when one is newer than the app, plus an optional one-line hint (the
/// firewall hint for connection-level failures).
public struct ManualCheckResult: Equatable, Sendable {
  public let message: String
  public let release: ReleaseInfo?
  public let hint: String?

  public init(message: String, release: ReleaseInfo?, hint: String? = nil) {
    self.message = message
    self.release = release
    self.hint = hint
  }
}
