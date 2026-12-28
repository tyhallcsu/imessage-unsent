import Foundation

/// One detect → archive → mark pass, lifted out of `imu-watcher`'s main.swift so
/// the retry/terminal/slim policy is testable end to end.
///
/// Policy per event:
/// - GUID already has a recovered archive → report it, re-mark recovered, and
///   archive nothing (a second clone would be ~1.1 GB of dead weight).
/// - recovered → `markRecovered`, then compact (drop the chat.db family and
///   wal-history, keep manifest/recovery.json/report.txt) unless
///   `auto_compact_recovered` is off. A compaction failure is logged only; it
///   never fails or retries the event.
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
  /// `auto_compact_recovered`: compact an archive once its text is recovered.
  public let autoCompactRecovered: Bool
  /// Compaction step for recovered archives; injectable so tests can force a
  /// failure. Defaults to `ArchiveCompactor.compact(archiveDir:force: false)`.
  public let compactRecovered: (URL) throws -> ArchiveCompactionResult
  public let log: (String) -> Void
  /// Detection time handed to `archive()`; injectable so tests can prove a
  /// retry reuses the first directory rather than coincidentally hitting it.
  public let clock: () -> Date

  public init(
    detector: RetractionDetector,
    archivePipeline: ArchivePipeline,
    keepFailedSnapshots: Bool = false,
    autoCompactRecovered: Bool = true,
    compactRecovered: @escaping (URL) throws -> ArchiveCompactionResult = {
      try ArchiveCompactor.compact(archiveDir: $0, force: false)
    },
    log: @escaping (String) -> Void = { _ in },
    clock: @escaping () -> Date = Date.init
  ) {
    self.detector = detector
    self.archivePipeline = archivePipeline
    self.keepFailedSnapshots = keepFailedSnapshots
    self.autoCompactRecovered = autoCompactRecovered
    self.compactRecovered = compactRecovered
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
    // Already recovered (dedup state lost, e.g. a failed state.json save before
    // a restart): re-archiving would mint a second full chat.db clone, since a
    // recovered archive is never reused. Report the one we have instead.
    if let recoveredDir = archivePipeline.recoveredArchive(forGUID: event.guid) {
      log("already recovered guid=\(event.guid) archive_dir=\(recoveredDir.lastPathComponent)")
      do {
        try detector.markRecovered(guid: event.guid)
      } catch {
        log("dedup state save failed guid=\(event.guid) error=\(error.localizedDescription)")
      }
      return .recovered(archiveDir: recoveredDir)
    }

    let complete: RecoveryComplete
    do {
      // ArchivePipeline copies the rolling WAL buffer into the archive itself,
      // before it runs recover.sh (#67 / #169).
      complete = try archivePipeline.archive(event: event, detectedAt: clock())
    } catch {
      log("archive error rowid=\(event.rowid) error=\(error.localizedDescription)")
      let isFinal = (try? detector.markFailed(guid: event.guid)) ?? false
      if isFinal, let existing = archivePipeline.existingArchive(forGUID: event.guid) {
        retire(existing.dir)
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
      compactIfAllowed(complete.archiveDir)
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
    retire(complete.archiveDir)
    return .terminal(archiveDir: complete.archiveDir, slimmed: slimIfAllowed(complete.archiveDir))
  }

  /// The text is safely in recovery.json/report.txt, so the ~1 GB clone and
  /// wal-history are dead weight. Best effort: errors are logged, not thrown.
  private func compactIfAllowed(_ archiveDir: URL) {
    guard autoCompactRecovered else {
      return
    }
    // Held for the whole compact, so a control-socket rerun cannot start on it.
    let ran: Void? = archivePipeline.recoveryLocks.withLockIfFree(archiveDir) {
      do {
        let result = try compactRecovered(archiveDir)
        log(
          "compacted archive dir=\(archiveDir.lastPathComponent) "
            + "bytes_reclaimed=\(result.bytesReclaimed) removed=\(result.removedFiles.count)"
        )
      } catch {
        log("compact skipped dir=\(archiveDir.lastPathComponent) error=\(error.localizedDescription)")
      }
    }
    if ran == nil {
      log("compact skipped dir=\(archiveDir.lastPathComponent) reason=rerun_in_progress")
    }
  }

  /// Nothing will retry this event, so the byte cap may delete its archive
  /// (`keep_failed_snapshots` or a failed slim leaves it looking like a pending
  /// retry otherwise). Best effort: errors are logged, not thrown.
  private func retire(_ archiveDir: URL) {
    do {
      try archivePipeline.markRetired(archiveDir)
    } catch {
      log("retire skipped dir=\(archiveDir.lastPathComponent) error=\(error.localizedDescription)")
    }
  }

  private func slimIfAllowed(_ archiveDir: URL) -> Bool {
    guard !keepFailedSnapshots else {
      return false
    }
    // Held for the whole slim: a control-socket rerun reads this archive's
    // chat.db, so neither may start while the other runs.
    let slimmed: Bool? = archivePipeline.recoveryLocks.withLockIfFree(archiveDir) {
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
    guard let slimmed else {
      log("slim skipped dir=\(archiveDir.lastPathComponent) reason=rerun_in_progress")
      return false
    }
    return slimmed
  }
}
