import Foundation

/// One detect → archive → mark pass, lifted out of `imu-watcher`'s main.swift so
/// the retry/terminal/slim policy is testable end to end.
///
/// Policy per event:
/// - recovered → `markRecovered`; the archive is left untouched.
/// - clean diagnosis (`RecoveryComplete.isTerminalDiagnosis`) → `markTerminal`,
///   then slim. Retrying `wal_checkpointed` cannot bring the frame back, and
///   each retry used to cost a new 1.1 GB archive.
/// - anything else (script error, timeout, unknown, `archive()` throwing) →
///   `markFailed`, which retries up to `maxAttempts`; slim after the last one.
public struct RetractionEventProcessor {
  public enum Outcome: Equatable {
    case recovered(archiveDir: URL)
    /// Retired without text. `slimmed` reports whether chat.db was dropped.
    case terminal(archiveDir: URL, slimmed: Bool)
    case willRetry(archiveDir: URL?)
  }

  public let detector: RetractionDetector
  public let archivePipeline: ArchivePipeline
  /// `keep_failed_snapshots`: skip slimming and keep the full chat.db clone.
  public let keepFailedSnapshots: Bool
  public let log: (String) -> Void
  /// Detection time handed to `archive()`; injectable so tests can prove a
  /// retry reuses the first directory rather than coincidentally hitting it.
  public let clock: () -> Date

  public init(
    detector: RetractionDetector,
    archivePipeline: ArchivePipeline,
    keepFailedSnapshots: Bool = false,
    log: @escaping (String) -> Void = { _ in },
    clock: @escaping () -> Date = Date.init
  ) {
    self.detector = detector
    self.archivePipeline = archivePipeline
    self.keepFailedSnapshots = keepFailedSnapshots
    self.log = log
    self.clock = clock
  }

  /// Archive one event and record its outcome. `onComplete` fires for every
  /// archive() that returned (notifications, status board) — including the
  /// ones that will retry, matching the daemon's behaviour before this split.
  public func process(
    _ event: RetractionDetected,
    onComplete: (RecoveryComplete) -> Void = { _ in }
  ) throws -> Outcome {
    let complete: RecoveryComplete
    do {
      // ArchivePipeline copies the rolling WAL buffer into the archive itself,
      // before it runs recover.sh (#67 / #169).
      complete = try archivePipeline.archive(event: event, detectedAt: clock())
    } catch {
      log("archive error rowid=\(event.rowid) error=\(error.localizedDescription)")
      let isFinal = (try? detector.markFailed(guid: event.guid)) ?? false
      if isFinal, let existing = archivePipeline.existingArchive(forGUID: event.guid) {
        _ = slimIfAllowed(existing.dir)
      }
      throw error
    }

    log(
      "recovery complete archive_dir=\(complete.archiveDir.path) recovered=\(complete.recovered) "
        + "exit=\(complete.exitCode.map(String.init) ?? "none") "
        + "category=\(complete.failureCategory?.rawValue ?? "none")"
    )
    onComplete(complete)

    if complete.recovered {
      do {
        try detector.markRecovered(guid: event.guid)
      } catch {
        log("dedup state save failed guid=\(event.guid) error=\(error.localizedDescription)")
      }
      return .recovered(archiveDir: complete.archiveDir)
    }

    let isFinal: Bool
    do {
      if complete.isTerminalDiagnosis {
        try detector.markTerminal(guid: event.guid)
        isFinal = true
      } else {
        isFinal = try detector.markFailed(guid: event.guid)
      }
    } catch {
      log("dedup state save failed guid=\(event.guid) error=\(error.localizedDescription)")
      return .willRetry(archiveDir: complete.archiveDir)
    }

    guard isFinal else {
      return .willRetry(archiveDir: complete.archiveDir)
    }
    return .terminal(archiveDir: complete.archiveDir, slimmed: slimIfAllowed(complete.archiveDir))
  }

  private func slimIfAllowed(_ archiveDir: URL) -> Bool {
    guard !keepFailedSnapshots else {
      return false
    }
    do {
      let result = try ArchiveCompactor.slim(archiveDir: archiveDir)
      log(
        "slimmed archive dir=\(archiveDir.lastPathComponent) "
          + "bytes_reclaimed=\(result.bytesReclaimed) removed=\(result.removedFiles.count)"
      )
      return true
    } catch {
      log("slim skipped dir=\(archiveDir.lastPathComponent) error=\(error.localizedDescription)")
      return false
    }
  }
}
