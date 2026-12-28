import Foundation

/// One recover.sh run per archive directory at a time.
///
/// Two writers can target the same archive: the pipeline (a retry reuses the
/// first attempt's directory) and the control socket's `rerun` op. Both rewrite
/// recovery.json, report.txt and manifest.json, so overlapping runs would leave
/// a mix of both. `rerun` refuses when the lock is held; the pipeline waits for
/// it, since dropping a live retraction is worse than a short delay.
///
/// Keyed on the standardized path, so two archives with the same directory name
/// under different roots (tests) never collide.
public final class ArchiveRecoveryLocks {
  /// Process-wide instance. Every `ArchivePipeline` defaults to it, so the
  /// daemon's pipeline and the control server's rerun share one set of locks
  /// without having to be wired together.
  public static let shared = ArchiveRecoveryLocks()

  private let condition = NSCondition()
  private var held: Set<String> = []

  public init() {}

  /// Takes the lock if it is free. Returns false, without waiting, if not.
  public func tryLock(_ archiveDir: URL) -> Bool {
    let key = Self.key(archiveDir)
    condition.lock()
    defer { condition.unlock() }
    guard !held.contains(key) else {
      return false
    }
    held.insert(key)
    return true
  }

  /// Takes the lock, waiting for the current holder to release it.
  public func lock(_ archiveDir: URL) {
    let key = Self.key(archiveDir)
    condition.lock()
    defer { condition.unlock() }
    while held.contains(key) {
      condition.wait()
    }
    held.insert(key)
  }

  public func unlock(_ archiveDir: URL) {
    let key = Self.key(archiveDir)
    condition.lock()
    held.remove(key)
    condition.broadcast()
    condition.unlock()
  }

  public func isLocked(_ archiveDir: URL) -> Bool {
    let key = Self.key(archiveDir)
    condition.lock()
    defer { condition.unlock() }
    return held.contains(key)
  }

  private static func key(_ url: URL) -> String {
    url.standardizedFileURL.path
  }
}
