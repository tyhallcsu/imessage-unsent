import Foundation

public struct RecoveryComplete: Equatable {
  public let archiveDir: URL
  public let recovered: Bool
  /// recover.sh's exit status; `nil` when it timed out or could not be launched.
  public let exitCode: Int?
  /// The final (post-reclassification) diagnosis; `nil` when recovered.
  public let failureCategory: RecoveryFailureCategory?

  public init(
    archiveDir: URL,
    recovered: Bool,
    exitCode: Int? = nil,
    failureCategory: RecoveryFailureCategory? = nil
  ) {
    self.archiveDir = archiveDir
    self.recovered = recovered
    self.exitCode = exitCode
    self.failureCategory = failureCategory
  }

  /// Diagnoses that describe the WAL itself, not a fault in the run. Retrying
  /// them cannot change the answer — the frame is already gone or never came —
  /// so a clean exit with one of these retires the event (see `markTerminal`).
  public static let terminalFailureCategories: Set<RecoveryFailureCategory> = [
    .walCheckpointed, .walBufferMiss, .notInLocalWAL, .predatesMonitoring, .attachmentOnly,
    .unknownHandle, .overflowUnfollowed,
  ]

  /// True when recover.sh exited 0 without text but with a specific diagnosis.
  /// `script_error`, `unknown`, a timeout, a launch failure or a non-zero exit
  /// stay retryable.
  public var isTerminalDiagnosis: Bool {
    guard !recovered, exitCode == 0, let failureCategory else {
      return false
    }
    return Self.terminalFailureCategories.contains(failureCategory)
  }
}

public enum ArchiveRerunError: Error, LocalizedError, Equatable {
  case archiveNotFound(String)
  case manifestUnreadable(String)
  /// recovery.json already holds decodable text; a rerun could only lose it.
  case alreadyRecovered(String)
  /// Compacted: no chat.db, chat.db-wal or wal-history left to scan.
  case noEvidence(String)
  /// Another recover.sh run (pipeline retry or rerun) holds this archive.
  case busy(String)
  case writeFailed(String)

  public var errorDescription: String? {
    switch self {
    case let .archiveNotFound(name):
      return "archive \(name) not found"
    case let .manifestUnreadable(name):
      return "archive \(name) has no readable manifest.json"
    case let .alreadyRecovered(name):
      return "archive \(name) already holds recovered text"
    case let .noEvidence(name):
      return "archive \(name) has no chat.db, chat.db-wal or wal-history left to scan"
    case let .busy(name):
      return "a recovery is already running for archive \(name)"
    case let .writeFailed(reason):
      return "rerun could not update manifest.json: \(reason)"
    }
  }
}

public struct ArchivePipeline {
  public let liveMessagesDir: URL
  public let archivesDir: URL
  public let recoverScriptURL: URL
  public let retentionLimit: Int
  /// Cap on the archives directory's ALLOCATED bytes (#189). Once the count cap
  /// has run, the oldest archives are deleted until the total fits. `0` disables.
  public let maxArchiveBytes: Int64
  /// Archives detected longer ago than this many days are deleted (#189). `0`
  /// disables.
  public let maxArchiveAgeDays: Int
  /// Allocated bytes under an archive directory. Injectable for tests.
  public let allocatedSizeProbe: (URL) -> Int64
  /// The clock age pruning measures against. Injectable for tests.
  public let now: () -> Date
  /// Wall-clock budget for a single `recover.sh` run before it is terminated.
  public let recoveryTimeout: TimeInterval
  /// Grace period after SIGTERM (and after SIGKILL) before we stop waiting.
  public let terminationGrace: TimeInterval
  /// Per-stream cap on captured subprocess output, in bytes.
  public let outputByteCap: Int

  /// Rolling WAL buffer, copied into each archive BEFORE recover.sh runs.
  ///
  /// This lives here rather than at the call site because that is exactly how
  /// #169 happened: the daemon copied the buffer in after `archive()` returned,
  /// so `recover.sh`'s `[[ -d "$WORK/wal-history" ]]` guard had already failed
  /// and the whole #67/#68 fallback silently never ran. Owning the ordering
  /// makes it un-gettable-wrong.
  public let walSnapshotter: WALSnapshotter?

  /// Below this much free space on the archives volume the chat.db clone is
  /// skipped (`snapshot_skipped_reason = "low_disk"`) and recover.sh runs in
  /// `--wal-only` mode against the WAL + wal-history copies. `0` disables.
  public let minFreeDiskBytes: Int64
  /// Free bytes on the volume holding the given URL; `nil` when unknown (an
  /// unknown answer never skips the snapshot). Injectable for tests.
  public let freeSpaceProbe: (URL) -> Int64?

  /// Serialises recover.sh runs per archive between this pipeline and the
  /// control socket's `rerun` op. Shared process-wide by default.
  public let recoveryLocks: ArchiveRecoveryLocks

  /// Pruning diagnostics (best-effort removal failures). Never given handles or
  /// message text, only archive directory names and error codes.
  public let log: (String) -> Void

  /// Whether the detector still owes `guid` a retry (a live attempt count).
  /// `nil` when unknown: then only the manifest (`retired`, a terminal
  /// diagnosis) can show that an unrecovered archive is final.
  public let retryPending: ((String) -> Bool)?

  private let fileManager: FileManager

  public static let defaultMinFreeDiskBytes: Int64 = 5 * 1_000_000_000

  public init(
    liveMessagesDir: URL = defaultMessagesDirURL(),
    archivesDir: URL,
    recoverScriptURL: URL = defaultRecoverScriptURL(),
    retentionLimit: Int = 100,
    maxArchiveBytes: Int64 = 0,
    maxArchiveAgeDays: Int = 0,
    allocatedSizeProbe: @escaping (URL) -> Int64 = ArchivePipeline.allocatedSize(of:),
    now: @escaping () -> Date = Date.init,
    recoveryTimeout: TimeInterval = 120,
    terminationGrace: TimeInterval = 5,
    outputByteCap: Int = 4 * 1024 * 1024,
    walSnapshotter: WALSnapshotter? = nil,
    minFreeDiskBytes: Int64 = ArchivePipeline.defaultMinFreeDiskBytes,
    freeSpaceProbe: @escaping (URL) -> Int64? = ArchivePipeline.volumeAvailableCapacity,
    recoveryLocks: ArchiveRecoveryLocks = .shared,
    fileManager: FileManager = .default,
    log: @escaping (String) -> Void = { _ in },
    retryPending: ((String) -> Bool)? = nil
  ) {
    self.liveMessagesDir = liveMessagesDir
    self.archivesDir = archivesDir
    self.recoverScriptURL = recoverScriptURL
    self.retentionLimit = retentionLimit
    self.maxArchiveBytes = maxArchiveBytes
    self.maxArchiveAgeDays = maxArchiveAgeDays
    self.allocatedSizeProbe = allocatedSizeProbe
    self.now = now
    self.recoveryTimeout = recoveryTimeout
    self.terminationGrace = terminationGrace
    self.outputByteCap = outputByteCap
    self.walSnapshotter = walSnapshotter
    self.minFreeDiskBytes = minFreeDiskBytes
    self.freeSpaceProbe = freeSpaceProbe
    self.recoveryLocks = recoveryLocks
    self.fileManager = fileManager
    self.log = log
    self.retryPending = retryPending
  }

  public static func volumeAvailableCapacity(for url: URL) -> Int64? {
    let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
    return values?.volumeAvailableCapacityForImportantUsage
  }

  public func archive(event: RetractionDetected, detectedAt: Date = Date()) throws -> RecoveryComplete {
    try ensurePrivateDirectory(archivesDir)

    // A retry for the same guid reuses the first attempt's directory. Each
    // attempt used to mint a new timestamped dir with its own full chat.db
    // clone: two unsends with a checkpointed WAL left six 1.1 GB archives.
    let candidate = existingArchive(forGUID: event.guid)?.dir ?? archivesDir
      .appendingPathComponent(Self.archiveDirectoryName(date: detectedAt, rowid: event.rowid), isDirectory: true)
    // A control-socket `rerun` may be working on the archive this retry would
    // reuse. Wait for it rather than interleave two recover.sh runs in one dir.
    recoveryLocks.lock(candidate)
    defer { recoveryLocks.unlock(candidate) }
    // That rerun may have recovered the text while we waited. A recovered
    // archive is never re-archived into: report it as it stands.
    if let recoveredDir = recoveredArchive(forGUID: event.guid),
       recoveredDir.standardizedFileURL == candidate.standardizedFileURL {
      return RecoveryComplete(archiveDir: recoveredDir, recovered: true, exitCode: 0)
    }
    let existing = existingArchive(forGUID: event.guid)
      .flatMap { $0.dir.standardizedFileURL == candidate.standardizedFileURL ? $0 : nil }
    let archiveDir = candidate
    try ensurePrivateDirectory(archiveDir)
    if existing != nil {
      try preservePriorWALCopy(in: archiveDir)
    }

    let lowDisk = isLowOnDisk()
    let snapshotStartedAt = Date()
    let snapFiles = try snapshotChatDBFamily(to: archiveDir, skipChatDB: lowDisk)
    let snapshotFinishedAt = Date()
    var manifest = ArchiveManifest(
      // The first attempt's detection time, so the manifest keeps agreeing
      // with the directory name the GUI and ArchiveHistoryReader parse.
      detectedAt: existing?.manifest.detectedAt ?? isoString(detectedAt),
      rowid: event.rowid,
      guid: event.guid,
      handle: event.handle,
      editedAt: event.editedAt,
      snapshotStartedAt: isoString(snapshotStartedAt),
      snapshotFinishedAt: isoString(snapshotFinishedAt),
      snapFiles: snapFiles,
      readReceipt: event.readContext,
      recovery: nil,
      snapshotSkippedReason: lowDisk ? ArchiveManifest.snapshotSkippedLowDisk : nil
    )
    try writeManifest(manifest, to: archiveDir)

    // BEFORE runRecovery, not after: recover.sh scans `$WORK/wal-history` during
    // its run, so a copy that lands afterwards is invisible to it (#169). Best
    // effort — a failure here must not cost us the archive or the live-WAL
    // recovery attempt, which is the path that worked even while this was broken.
    copyWALHistory(into: archiveDir)

    let recovery = runRecovery(
      target: RecoveryTarget(event: event),
      archiveDir: archiveDir,
      walOnly: lowDisk
    )
    manifest.recovery = recovery.manifest
    try writeManifest(manifest, to: archiveDir)
    // Best effort: recovery has run and its result is on disk, so a pruning
    // failure (e.g. the GUI deleted an archive mid-prune) must not turn a
    // recovered message into a failed one.
    do {
      try pruneArchives(protecting: archiveDir)
    } catch {
      log("prune failed error=\(Self.describe(error))")
    }

    return RecoveryComplete(
      archiveDir: archiveDir,
      recovered: recovery.manifest.recovered,
      exitCode: recovery.manifest.exitCode,
      failureCategory: recovery.manifest.failureCategory
    )
  }

  /// Re-run recover.sh against an EXISTING archive's own files, so an archive
  /// that failed under an older extractor can benefit from a newer one.
  ///
  /// Reads only what the archive already holds: its `chat.db` clone when one is
  /// left, else (slimmed or low-disk archives) `chat.db-wal` + `wal-history/` in
  /// `--wal-only` mode. Without `--wal-only`, recover.sh would find no chat.db in
  /// the work dir and snapshot the live `~/Library/Messages` database instead,
  /// so that flag is not optional here. Never mints a new archive directory and
  /// never touches the live Messages directory.
  ///
  /// On return recovery.json, report.txt, recovery.stderr.txt and the manifest's
  /// `recovery` block describe this run; the previous recovery.json is kept as
  /// `recovery.previous.json`. Refuses an archive that already holds decodable
  /// text (#172: only decodable text counts), one with no evidence left, and one
  /// another recovery is running against.
  public func rerun(archiveDir: URL) throws -> RecoveryComplete {
    let name = archiveDir.lastPathComponent
    var isDir: ObjCBool = false
    guard fileManager.fileExists(atPath: archiveDir.path, isDirectory: &isDir), isDir.boolValue else {
      throw ArchiveRerunError.archiveNotFound(name)
    }
    guard recoveryLocks.tryLock(archiveDir) else {
      throw ArchiveRerunError.busy(name)
    }
    defer { recoveryLocks.unlock(archiveDir) }

    let manifestURL = archiveDir.appendingPathComponent("manifest.json", isDirectory: false)
    guard
      let manifestData = try? Data(contentsOf: manifestURL),
      var manifest = try? JSONDecoder().decode(ArchiveManifest.self, from: manifestData)
    else {
      throw ArchiveRerunError.manifestUnreadable(name)
    }

    // The manifest's `recovered` flag alone is not trusted: older daemons set it
    // for undecodable Base64 (#172). Only text that decodes blocks a rerun.
    let recoveryURL = archiveDir.appendingPathComponent("recovery.json", isDirectory: false)
    let previousRecovery = try? Data(contentsOf: recoveryURL)
    if let previousRecovery, RecoveredText.isPresent(inRecoveryJSON: previousRecovery) {
      throw ArchiveRerunError.alreadyRecovered(name)
    }

    let hasChatDB = fileManager.fileExists(
      atPath: archiveDir.appendingPathComponent("chat.db", isDirectory: false).path
    )
    let hasWAL = (fileSize(archiveDir.appendingPathComponent("chat.db-wal", isDirectory: false)) ?? 0) > 0
    let historyDir = archiveDir.appendingPathComponent("wal-history", isDirectory: true)
    let hasHistory = !((try? fileManager.contentsOfDirectory(atPath: historyDir.path)) ?? [])
      .filter { !$0.hasPrefix(".") }
      .isEmpty
    guard hasChatDB || hasWAL || hasHistory else {
      throw ArchiveRerunError.noEvidence(name)
    }

    if let previousRecovery {
      let previousURL = archiveDir.appendingPathComponent("recovery.previous.json", isDirectory: false)
      try? previousRecovery.write(to: previousURL, options: .atomic)
    }

    // Keep an earlier `predates_monitoring` diagnosis: a rerun cannot learn more
    // about when monitoring started than the original run knew (#160).
    let previousRaw = previousRecovery.flatMap(recoveryJSONRawFailureCategory)
    let precedesMonitoring = manifest.recovery?.failureCategory == .predatesMonitoring
      || previousRaw == RecoveryFailureCategory.predatesMonitoring.rawValue

    let recovery = runRecovery(
      target: RecoveryTarget(
        handle: manifest.handle,
        rowid: manifest.rowid,
        guid: manifest.guid,
        precedesMonitoring: precedesMonitoring
      ),
      archiveDir: archiveDir,
      walOnly: !hasChatDB
    )
    manifest.recovery = recovery.manifest
    do {
      try writeManifest(manifest, to: archiveDir)
    } catch {
      throw ArchiveRerunError.writeFailed(error.localizedDescription)
    }

    return RecoveryComplete(
      archiveDir: archiveDir,
      recovered: recovery.manifest.recovered,
      exitCode: recovery.manifest.exitCode,
      failureCategory: recovery.manifest.failureCategory
    )
  }

  /// The archive an earlier, unrecovered attempt for `guid` left behind. A
  /// recovered archive is never reused: re-archiving into it would overwrite
  /// recovery.json, the only durable copy of the text once the WAL moves on.
  func existingArchive(forGUID guid: String) -> (dir: URL, manifest: ArchiveManifest)? {
    guard let match = newestArchive(forGUID: guid), !match.holdsRecoveredText else {
      return nil
    }
    return (match.dir, match.manifest)
  }

  /// The archive that already holds recovered text for `guid`, if any. Lets a
  /// re-delivered event (dedup state lost before a restart) report it instead
  /// of minting a second full archive next to it.
  public func recoveredArchive(forGUID guid: String) -> URL? {
    guard let match = newestArchive(forGUID: guid), match.holdsRecoveredText else {
      return nil
    }
    return match.dir
  }

  private func newestArchive(
    forGUID guid: String
  ) -> (dir: URL, manifest: ArchiveManifest, holdsRecoveredText: Bool)? {
    guard let urls = try? fileManager.contentsOfDirectory(
      at: archivesDir,
      includingPropertiesForKeys: [.isDirectoryKey],
      options: [.skipsHiddenFiles]
    ) else {
      return nil
    }
    let decoder = JSONDecoder()
    for url in urls.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
      let manifestURL = url.appendingPathComponent("manifest.json", isDirectory: false)
      guard
        let data = try? Data(contentsOf: manifestURL),
        let manifest = try? decoder.decode(ArchiveManifest.self, from: data),
        manifest.guid == guid
      else {
        continue
      }
      return (url, manifest, holdsRecoveredText(manifest, in: url))
    }
    return nil
  }

  /// True when the archive at `dir` holds recovered text: the manifest says so,
  /// or recovery.json carries decodable text (archive() can throw after
  /// recover.sh wrote it, before the manifest recorded the result).
  private func holdsRecoveredText(_ manifest: ArchiveManifest?, in dir: URL) -> Bool {
    if manifest?.recovery?.recovered == true {
      return true
    }
    let recoveryURL = dir.appendingPathComponent("recovery.json", isDirectory: false)
    return (try? Data(contentsOf: recoveryURL))
      .map { RecoveredText.isPresent(inRecoveryJSON: $0) } ?? false
  }

  /// Record that the event behind `archiveDir` is final (recovered, terminal
  /// diagnosis or retries exhausted): no further attempt will reuse it, so the
  /// byte cap may delete it. Best effort; a missing manifest is left alone.
  func markRetired(_ archiveDir: URL) throws {
    let manifestURL = archiveDir.appendingPathComponent("manifest.json", isDirectory: false)
    guard fileManager.fileExists(atPath: manifestURL.path) else {
      return
    }
    var manifest = try JSONDecoder().decode(ArchiveManifest.self, from: Data(contentsOf: manifestURL))
    guard manifest.retired != true else {
      return
    }
    manifest.retired = true
    try writeManifest(manifest, to: archiveDir)
  }

  /// Prefix for earlier attempts' WAL copies kept under `wal-history/`.
  public static let priorAttemptWALPrefix = "attempt-"

  /// Move the previous attempt's chat.db-wal copy into `wal-history/` before a
  /// retry re-clones the live WAL over it. That first copy was taken seconds
  /// after the unsend, before Messages checkpointed, so it is the evidence most
  /// likely to still hold the frame. In `wal-history/` recover.sh scans it on
  /// every later attempt, and `slim` keeps it.
  private func preservePriorWALCopy(in archiveDir: URL) throws {
    let wal = archiveDir.appendingPathComponent("chat.db-wal", isDirectory: false)
    guard
      let attrs = try? fileManager.attributesOfItem(atPath: wal.path),
      let size = attrs[.size] as? NSNumber,
      size.int64Value > 0
    else {
      return
    }
    let history = archiveDir.appendingPathComponent("wal-history", isDirectory: true)
    try ensurePrivateDirectory(history)
    let existingNames = Set((try? fileManager.contentsOfDirectory(atPath: history.path)) ?? [])
    var attempt = 1
    var name = "\(Self.priorAttemptWALPrefix)\(attempt).chat.db-wal"
    while existingNames.contains(name) {
      attempt += 1
      name = "\(Self.priorAttemptWALPrefix)\(attempt).chat.db-wal"
    }
    try fileManager.moveItem(at: wal, to: history.appendingPathComponent(name, isDirectory: false))
  }

  private func isLowOnDisk() -> Bool {
    guard minFreeDiskBytes > 0, let free = freeSpaceProbe(archivesDir) else {
      return false
    }
    return free < minFreeDiskBytes
  }

  private func copyWALHistory(into archiveDir: URL) {
    guard let walSnapshotter else { return }
    let destination = archiveDir.appendingPathComponent("wal-history", isDirectory: true)
    do {
      try walSnapshotter.archiveTo(destination)
    } catch {
      // Swallowed deliberately: the buffer is an enhancement to recovery, not a
      // precondition for archiving the event.
    }
  }

  /// Bounds `archivesDir` by count, then age, then allocated bytes (#189).
  ///
  /// `protecting` (the archive this run just wrote, which a retry may have
  /// placed in an older directory) is never removed, and the newest archive is
  /// never removed by the age or byte caps. The byte cap sums allocated blocks, not logical size: a
  /// compacted archive counts for its few KB, and a `chat.db` clone counts in
  /// full even while it still shares blocks with the live database, so the cap
  /// errs towards freeing more, never less.
  ///
  /// `protecting` is left out of the byte total: it is pruned before the caller
  /// compacts or slims it, so its full `chat.db` clone is about to shrink. Counting
  /// it would make one large clone delete every older archive, including compacted
  /// ones that hold the only copy of recovered text, without ever meeting the cap.
  /// It is counted from the next run on, once it is just another archive.
  ///
  /// Neither the age cap nor the byte cap deletes an archive holding recovered
  /// text; it may be the only copy. When such an archive still holds a `chat.db`
  /// clone (it predates auto-compact, `auto_compact_recovered` is off, or
  /// compaction failed) they drop only `chat.db` and `chat.db-shm`. The byte cap
  /// treats a failed archive still due a retry (no recovery result yet, or a
  /// retryable one, and the event is not final) the same way, so a retry keeps
  /// the first attempt's WAL copies. A final one (manifest `retired`, or
  /// `retryPending` says no) is deletable as before.
  ///
  /// The byte cap works through archives still holding a full clone before any
  /// smaller one, oldest first within each group. Small archives are deleted
  /// only when every unprotected clone is gone and deleting the deletable ones
  /// can bring the total under the cap.
  ///
  /// Best effort: a removal that fails (e.g. the GUI deleted the archive first)
  /// is logged and skipped. Only listing `archivesDir` throws.
  public func pruneArchives(protecting: URL? = nil) throws {
    guard fileManager.fileExists(atPath: archivesDir.path) else {
      return
    }

    var archiveURLs = try fileManager.contentsOfDirectory(
      at: archivesDir,
      includingPropertiesForKeys: [.isDirectoryKey],
      options: [.skipsHiddenFiles]
    )
    .filter { url in
      (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }
    .sorted { $0.lastPathComponent > $1.lastPathComponent }

    let protectingName = protecting?.lastPathComponent
    // An archive a control-socket `rerun` is working on is never pruned out
    // from under the recover.sh run writing into it.
    func isBusy(_ url: URL) -> Bool {
      url.lastPathComponent != protectingName && recoveryLocks.isLocked(url)
    }
    if retentionLimit >= 0 {
      // `protecting` survives the count cap too: the caller still returns and
      // may compact it.
      // A busy archive stays listed so the later caps still treat it as
      // protected.
      var removedNames = Set<String>()
      for url in archiveURLs.dropFirst(retentionLimit)
      where url.lastPathComponent != protectingName && !isBusy(url) {
        if removeArchive(url) {
          removedNames.insert(url.lastPathComponent)
        }
      }
      archiveURLs = archiveURLs.filter { !removedNames.contains($0.lastPathComponent) }
    }

    let protectedNames = Set([archiveURLs.first?.lastPathComponent, protectingName].compactMap { $0 })
    func isProtected(_ url: URL) -> Bool {
      protectedNames.contains(url.lastPathComponent) || isBusy(url)
    }

    if maxArchiveAgeDays > 0 {
      let cutoff = now().addingTimeInterval(-TimeInterval(maxArchiveAgeDays) * 86_400)
      var kept: [URL] = []
      for url in archiveURLs {
        guard !isProtected(url), let created = archiveDate(of: url), created < cutoff else {
          kept.append(url)
          continue
        }
        if pruneDisposition(of: url) == .recovered {
          if holdsSlimmableFiles(url) {
            slimForPruning(url)
          }
          kept.append(url)
        } else if !removeArchive(url) {
          kept.append(url)
        }
      }
      archiveURLs = kept
    }

    if maxArchiveBytes > 0 {
      var sizes = archiveURLs.map { $0.lastPathComponent == protectingName ? 0 : allocatedSizeProbe($0) }
      let dispositions = archiveURLs.map(pruneDisposition(of:))
      var total = sizes.reduce(0, +)
      // Full clones go first, oldest first; only then the small archives, oldest
      // first. Protected archives stay and keep counting towards `total`.
      var done = Set<Int>()
      for clonesOnly in [true, false] {
        if !clonesOnly {
          // Small archives free next to nothing. Delete them only if that can
          // actually meet the cap; when protected or kept archives alone exceed
          // it, keep them all.
          let deletable = archiveURLs.indices
            .filter { !isProtected(archiveURLs[$0]) && !done.contains($0) && dispositions[$0] == .deletable }
            .reduce(Int64(0)) { $0 + sizes[$1] }
          if total - deletable > maxArchiveBytes { break }
        }
        var index = archiveURLs.count - 1
        while total > maxArchiveBytes, index >= 0 {
          defer { index -= 1 }
          let url = archiveURLs[index]
          guard !isProtected(url), !done.contains(index) else { continue }
          if clonesOnly {
            guard sizes[index] >= Self.fullCloneMinBytes else { continue }
            done.insert(index)
            if dispositions[index] == .deletable {
              if removeArchive(url) { total -= sizes[index] }
            } else {
              slimForPruning(url)
              let slimmed = allocatedSizeProbe(url)
              total -= sizes[index] - slimmed
              sizes[index] = slimmed
            }
          } else if dispositions[index] == .deletable {
            done.insert(index)
            if removeArchive(url) { total -= sizes[index] }
          }
        }
      }
    }
  }

  /// What the age and byte caps may do with an archive.
  enum PruneDisposition: Equatable {
    /// Holds recovered text: never deleted by the age or byte caps.
    case recovered
    /// A failed attempt that may still be retried (no recovery result, or a
    /// retryable one, and the event is not final): the byte cap slims it but
    /// never deletes it.
    case retryable
    case deletable
  }

  func pruneDisposition(of url: URL) -> PruneDisposition {
    let manifestURL = url.appendingPathComponent("manifest.json", isDirectory: false)
    let manifest = (try? Data(contentsOf: manifestURL))
      .flatMap { try? JSONDecoder().decode(ArchiveManifest.self, from: $0) }
    if holdsRecoveredText(manifest, in: url) {
      return .recovered
    }
    guard let manifest, manifest.compactionState != "slimmed", manifest.compactionState != "compacted",
          manifest.retired != true else {
      return .deletable
    }
    if let recovery = manifest.recovery, RecoveryComplete(
      archiveDir: url,
      recovered: recovery.recovered,
      exitCode: recovery.exitCode,
      failureCategory: recovery.failureCategory
    ).isTerminalDiagnosis {
      return .deletable
    }
    // A retryable-looking manifest cannot tell a pending retry from an
    // exhausted one (or one whose event the detector dropped); the detector's
    // state can.
    if let retryPending, !retryPending(manifest.guid) {
      return .deletable
    }
    return .retryable
  }

  private func holdsSlimmableFiles(_ url: URL) -> Bool {
    ArchiveCompactor.slimmedFiles.contains {
      fileManager.fileExists(atPath: url.appendingPathComponent($0, isDirectory: false).path)
    }
  }

  /// Drop `chat.db` / `chat.db-shm`, keeping the WAL copies and reports.
  /// Holds the archive's recovery lock; skipped when a rerun holds it.
  private func slimForPruning(_ url: URL) {
    do {
      try recoveryLocks.withLockIfFree(url) {
        try ArchiveCompactor.slim(archiveDir: url, forPruning: true, fileManager: fileManager, now: now())
      }
    } catch {
      log("prune slim failed dir=\(url.lastPathComponent) error=\(Self.describe(error))")
    }
  }

  /// Delete one archive holding its recovery lock, so a rerun cannot start on
  /// it mid-removal. Returns false (nothing removed) when a rerun already holds
  /// it, and logs and returns false when the removal fails.
  @discardableResult
  private func removeArchive(_ url: URL) -> Bool {
    do {
      return try recoveryLocks.withLockIfFree(url) { try fileManager.removeItem(at: url) } != nil
    } catch {
      log("prune remove failed dir=\(url.lastPathComponent) error=\(Self.describe(error))")
      return false
    }
  }

  /// Error domain and code only: localized descriptions carry full paths.
  private static func describe(_ error: Error) -> String {
    let nsError = error as NSError
    return "\(nsError.domain):\(nsError.code)"
  }

  /// Allocated size from which the byte cap treats an archive as still holding a
  /// full `chat.db` clone. Everything else in an archive (WAL, `wal-history/`,
  /// reports) stays well below this; see docs/disk-usage.md.
  static let fullCloneMinBytes: Int64 = 64 * 1_048_576

  /// When the archive was taken: the timestamp in its directory name, else the
  /// directory's creation date. `nil` (never age-pruned) when neither is known.
  func archiveDate(of url: URL) -> Date? {
    let name = url.lastPathComponent
    let stampLength = "yyyy-MM-ddTHHmmssZ".count
    if name.count > stampLength,
       let date = DateFormatter.archiveName.date(from: String(name.prefix(stampLength))) {
      return date
    }
    return try? url.resourceValues(forKeys: [.creationDateKey]).creationDate
  }

  /// Sum of allocated bytes (`st_blocks`, via `totalFileAllocatedSize`) of every
  /// regular file under `url`, i.e. what the archive really occupies rather than
  /// its logical size. See `pruneArchives` for how clones are counted.
  public static func allocatedSize(of url: URL) -> Int64 {
    let keys: [URLResourceKey] = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
    guard let enumerator = FileManager.default.enumerator(
      at: url,
      includingPropertiesForKeys: keys,
      options: []
    ) else {
      return 0
    }
    var total: Int64 = 0
    for case let fileURL as URL in enumerator {
      guard
        let values = try? fileURL.resourceValues(forKeys: Set(keys)),
        values.isRegularFile == true
      else {
        continue
      }
      total += Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
    }
    return total
  }

  public static func archiveDirectoryName(date: Date, rowid: Int64) -> String {
    "\(compactTimestamp(date))-\(rowid)"
  }

  private func snapshotChatDBFamily(
    to archiveDir: URL,
    skipChatDB: Bool
  ) throws -> [String: ArchiveSnapFile] {
    var files: [String: ArchiveSnapFile] = [:]

    for name in ["chat.db", "chat.db-wal", "chat.db-shm"] {
      let source = liveMessagesDir.appendingPathComponent(name, isDirectory: false)
      let destination = archiveDir.appendingPathComponent(name, isDirectory: false)
      if skipChatDB, name == "chat.db" {
        // Drop a previous attempt's copy too: recover.sh --wal-only ignores it,
        // and on a nearly full disk the space matters more.
        if fileManager.fileExists(atPath: destination.path) {
          try? fileManager.removeItem(at: destination)
        }
        files[name] = ArchiveSnapFile(
          present: false, size: nil, mtime: nil, sourceMtime: nil, archiveMtime: nil
        )
        continue
      }
      guard fileManager.fileExists(atPath: source.path) else {
        files[name] = ArchiveSnapFile(
          present: false,
          size: nil,
          mtime: nil,
          sourceMtime: nil,
          archiveMtime: nil
        )
        continue
      }

      let sourceMtime = fileMtime(source)
      if fileManager.fileExists(atPath: destination.path) {
        try fileManager.removeItem(at: destination)
      }
      switch ArchiveCloner.clone(from: source, to: destination) {
      case .cloned:
        break
      case .unsupported:
        try fileManager.copyItem(at: source, to: destination)
      case .failed(let err):
        throw NSError(
          domain: NSPOSIXErrorDomain,
          code: Int(err),
          userInfo: [NSLocalizedDescriptionKey: "clonefile(\(name)) failed: errno=\(err)"]
        )
      }
      try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
      let archiveMtime = fileMtime(destination)

      files[name] = ArchiveSnapFile(
        present: true,
        size: fileSize(destination),
        mtime: archiveMtime,
        sourceMtime: sourceMtime,
        archiveMtime: archiveMtime
      )
    }

    return files
  }

  private func runRecovery(target event: RecoveryTarget, archiveDir: URL, walOnly: Bool) -> RecoveryRun {
    let startedAt = Date()
    let recoveryURL = archiveDir.appendingPathComponent("recovery.json", isDirectory: false)
    let stderrURL = archiveDir.appendingPathComponent("recovery.stderr.txt", isDirectory: false)

    // Drains stdout/stderr concurrently with the wait (no pipe deadlock) and
    // enforces a bounded timeout with SIGTERM → grace → SIGKILL escalation.
    let runner = BoundedProcessRunner(
      timeout: recoveryTimeout,
      terminationGrace: terminationGrace,
      outputByteCap: outputByteCap
    )
    var arguments = [
      "--handle", event.handle,
      "--rowid", String(event.rowid),
      "--json",
      "--work", archiveDir.path
    ]
    if walOnly {
      // Without --wal-only, recover.sh would see no chat.db in the work dir and
      // take its own full (non-clone) copy of the live database — the exact
      // cost the low-disk guard exists to avoid.
      arguments += ["--wal-only", "--guid", event.guid]
    }
    let result = runner.run(executableURL: recoverScriptURL, arguments: arguments)

    switch result.outcome {
    case let .launchFailed(message):
      let diagnostic = recoveryDiagnosticJSON(exitCode: nil, error: message)
      try? diagnostic.write(to: recoveryURL, options: .atomic)
      return RecoveryRun(
        manifest: ArchiveRecovery(
          startedAt: isoString(startedAt),
          finishedAt: isoString(Date()),
          exitCode: nil,
          recovered: false,
          error: message,
          failureCategory: .scriptError
        )
      )

    case .timedOut:
      persistStderr(result, to: stderrURL)
      let message = "recover.sh timed out after \(Int(recoveryTimeout))s and was terminated"
      let diagnostic = recoveryDiagnosticJSON(exitCode: nil, error: message)
      try? diagnostic.write(to: recoveryURL, options: .atomic)
      return RecoveryRun(
        manifest: ArchiveRecovery(
          startedAt: isoString(startedAt),
          finishedAt: isoString(Date()),
          exitCode: nil,
          recovered: false,
          error: message,
          failureCategory: .scriptError
        )
      )

    case let .exited(code):
      persistStderr(result, to: stderrURL)
      let outputData: Data
      if result.stdout.isEmpty {
        outputData = recoveryDiagnosticJSON(
          exitCode: Int(code),
          error: String(data: result.stderr, encoding: .utf8) ?? "recover.sh produced no JSON"
        )
      } else {
        outputData = result.stdout
      }
      let recovered = recoveryJSONHasText(outputData)
      var failureCategory = recovered ? nil : recoveryJSONFailureCategory(outputData)
      // For a retraction preceding this fresh-state launch's monitoring start we
      // know we were not tracking it, so "wal_checkpointed" is the wrong story.
      // Outside that case we cannot tell — the daemon may have been down — so
      // wal_checkpointed stays as the honest default rather than being widened. Reclassify ONLY that (and its
      // buffer-checked refinement, wal_buffer_miss) and the no-diagnosis case: every other category
      // is a specific finding that survives on its own merits — `script_error` is a
      // real defect, `not_in_local_wal` means the retract never reached this device
      // at all (typical of a remote group-chat retraction), `unknown_handle` and
      // `attachment_only` are likewise independent of when we started watching
      // (issue #160).
      // Gate on the RAW string, not the mapped enum: an unrecognized category
      // from a newer recover.sh also maps to `.unknown`, and silently converting
      // a future diagnosis into "predates monitoring" would erase information we
      // simply don't understand yet.
      let rawCategory = recoveryJSONRawFailureCategory(outputData)
      var didReclassify = false
      if event.precedesMonitoring,
         failureCategory != nil,
         rawCategory == RecoveryFailureCategory.walCheckpointed.rawValue
           || rawCategory == RecoveryFailureCategory.walBufferMiss.rawValue
           || rawCategory == RecoveryFailureCategory.unknown.rawValue {
        failureCategory = .predatesMonitoring
        didReclassify = true
      }

      // Write recovery.json AFTER reclassifying, with the final category patched
      // in. Every consumer — ArchiveHistoryReader, RecoveryNotifier (including the
      // webhook payload) and the GUI's RecoveryDetailLoader — prefers
      // recovery.json's category over the manifest's, so leaving the raw value
      // here would have made predates_monitoring invisible everywhere the user
      // actually looks (issue #160).
      // Rewrite ONLY when we actually reclassified. Patching unconditionally would
      // flatten an unrecognized raw value to the enum's `.unknown`, destroying a
      // future recover.sh's diagnosis on its way through an older daemon.
      let finalOutput = didReclassify
        ? rewriteFailureCategory(in: outputData, to: .predatesMonitoring)
        : outputData
      try? finalOutput.write(to: recoveryURL, options: .atomic)
      return RecoveryRun(
        manifest: ArchiveRecovery(
          startedAt: isoString(startedAt),
          finishedAt: isoString(Date()),
          exitCode: Int(code),
          recovered: recovered,
          error: code == 0 ? nil : "recover.sh exited \(code)",
          failureCategory: failureCategory
        )
      )
    }
  }

  /// Persists captured stderr for diagnostics, appending a marker if the byte
  /// cap truncated it. The archive directory is private (0700), so this stays
  /// local — no subprocess output is ever emitted to CI logs.
  private func persistStderr(_ result: BoundedProcessRunner.Result, to url: URL) {
    var data = result.stderr
    if result.stderrTruncated {
      data.append(Data("\n[imu: stderr truncated at \(outputByteCap) bytes]\n".utf8))
    }
    try? data.write(to: url, options: .atomic)
  }

  private func writeManifest(_ manifest: ArchiveManifest, to archiveDir: URL) throws {
    let manifestURL = archiveDir.appendingPathComponent("manifest.json", isDirectory: false)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(manifest)
    try data.write(to: manifestURL, options: .atomic)
    try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: manifestURL.path)
  }

  private func ensurePrivateDirectory(_ url: URL) throws {
    try fileManager.createDirectory(
      at: url,
      withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700]
    )
    try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
  }

  private func fileSize(_ url: URL) -> Int64? {
    guard
      let attributes = try? fileManager.attributesOfItem(atPath: url.path),
      let size = attributes[.size] as? NSNumber
    else {
      return nil
    }

    return size.int64Value
  }

  private func fileMtime(_ url: URL) -> String? {
    guard
      let attributes = try? fileManager.attributesOfItem(atPath: url.path),
      let mtime = attributes[.modificationDate] as? Date
    else {
      return nil
    }

    return isoString(mtime)
  }
}

private struct RecoveryRun {
  let manifest: ArchiveRecovery
}

/// What `runRecovery` needs to know about the message: a live event, or an
/// existing archive's manifest on a `rerun`.
private struct RecoveryTarget {
  let handle: String
  let rowid: Int64
  let guid: String
  let precedesMonitoring: Bool

  init(handle: String, rowid: Int64, guid: String, precedesMonitoring: Bool) {
    self.handle = handle
    self.rowid = rowid
    self.guid = guid
    self.precedesMonitoring = precedesMonitoring
  }

  init(event: RetractionDetected) {
    self.init(
      handle: event.handle,
      rowid: event.rowid,
      guid: event.guid,
      precedesMonitoring: event.precedesMonitoring
    )
  }
}

public struct ArchiveManifest: Codable, Equatable {
  public let detectedAt: String
  public let rowid: Int64
  public let guid: String
  public let handle: String
  public let editedAt: Int64
  public let snapshotStartedAt: String
  public let snapshotFinishedAt: String
  public let snapFiles: [String: ArchiveSnapFile]
  /// Receipt state read off the retracted row. `nil` on archives written
  /// before this was recorded, and on databases whose `message` table lacks
  /// the receipt columns — in both cases "unknown", never "not read".
  public let readReceipt: RetractionReadContext?
  public var recovery: ArchiveRecovery?
  public var compactionState: String?
  public var compactedAt: String?
  /// Why the chat.db clone was not taken (`"low_disk"`); `nil` when it was.
  public var snapshotSkippedReason: String?
  /// `true` once the event is final and nothing will retry it; `nil` before.
  public var retired: Bool?

  public static let snapshotSkippedLowDisk = "low_disk"

  enum CodingKeys: String, CodingKey {
    case detectedAt = "detected_at"
    case rowid
    case guid
    case handle
    case editedAt = "edited_at"
    case snapshotStartedAt = "snapshot_started_at"
    case snapshotFinishedAt = "snapshot_finished_at"
    case snapFiles = "snap_files"
    case readReceipt = "read_receipt"
    case recovery
    case compactionState = "compaction_state"
    case compactedAt = "compacted_at"
    case snapshotSkippedReason = "snapshot_skipped_reason"
    case retired
  }

  public init(
    detectedAt: String,
    rowid: Int64,
    guid: String,
    handle: String,
    editedAt: Int64,
    snapshotStartedAt: String,
    snapshotFinishedAt: String,
    snapFiles: [String: ArchiveSnapFile],
    readReceipt: RetractionReadContext? = nil,
    recovery: ArchiveRecovery?,
    compactionState: String? = nil,
    compactedAt: String? = nil,
    snapshotSkippedReason: String? = nil,
    retired: Bool? = nil
  ) {
    self.detectedAt = detectedAt
    self.rowid = rowid
    self.guid = guid
    self.handle = handle
    self.editedAt = editedAt
    self.snapshotStartedAt = snapshotStartedAt
    self.snapshotFinishedAt = snapshotFinishedAt
    self.snapFiles = snapFiles
    self.readReceipt = readReceipt
    self.recovery = recovery
    self.compactionState = compactionState
    self.compactedAt = compactedAt
    self.snapshotSkippedReason = snapshotSkippedReason
    self.retired = retired
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.detectedAt = try container.decode(String.self, forKey: .detectedAt)
    self.rowid = try container.decode(Int64.self, forKey: .rowid)
    self.guid = try container.decode(String.self, forKey: .guid)
    self.handle = try container.decode(String.self, forKey: .handle)
    self.editedAt = try container.decode(Int64.self, forKey: .editedAt)
    self.snapshotStartedAt = try container.decode(String.self, forKey: .snapshotStartedAt)
    self.snapshotFinishedAt = try container.decode(String.self, forKey: .snapshotFinishedAt)
    self.snapFiles = try container.decode([String: ArchiveSnapFile].self, forKey: .snapFiles)
    // decodeIfPresent, not decode: every archive written before this field
    // existed must keep loading.
    self.readReceipt = try container.decodeIfPresent(
      RetractionReadContext.self, forKey: .readReceipt
    )
    self.recovery = try container.decodeIfPresent(ArchiveRecovery.self, forKey: .recovery)
    self.compactionState = try container.decodeIfPresent(String.self, forKey: .compactionState)
    self.compactedAt = try container.decodeIfPresent(String.self, forKey: .compactedAt)
    self.snapshotSkippedReason = try container.decodeIfPresent(
      String.self, forKey: .snapshotSkippedReason
    )
    self.retired = try container.decodeIfPresent(Bool.self, forKey: .retired)
  }
}

public struct ArchiveSnapFile: Codable, Equatable {
  public let present: Bool
  public let size: Int64?
  public let mtime: String?
  public let sourceMtime: String?
  public let archiveMtime: String?

  enum CodingKeys: String, CodingKey {
    case present
    case size
    case mtime
    case sourceMtime = "source_mtime"
    case archiveMtime = "archive_mtime"
  }

  public init(
    present: Bool,
    size: Int64?,
    mtime: String?,
    sourceMtime: String?,
    archiveMtime: String?
  ) {
    self.present = present
    self.size = size
    self.mtime = mtime
    self.sourceMtime = sourceMtime
    self.archiveMtime = archiveMtime
  }
}

public struct ArchiveRecovery: Codable, Equatable {
  public let startedAt: String
  public let finishedAt: String
  public let exitCode: Int?
  public let recovered: Bool
  public let error: String?
  public let failureCategory: RecoveryFailureCategory?

  enum CodingKeys: String, CodingKey {
    case startedAt = "started_at"
    case finishedAt = "finished_at"
    case exitCode = "exit_code"
    case recovered
    case error
    case failureCategory = "failure_category"
  }

  public init(
    startedAt: String,
    finishedAt: String,
    exitCode: Int?,
    recovered: Bool,
    error: String?,
    failureCategory: RecoveryFailureCategory? = nil
  ) {
    self.startedAt = startedAt
    self.finishedAt = finishedAt
    self.exitCode = exitCode
    self.recovered = recovered
    self.error = error
    self.failureCategory = failureCategory
  }
}

private func recoveryJSONHasText(_ data: Data) -> Bool {
  // Was `!text.isEmpty` on the raw Base64 string, which reported undecodable
  // garbage as a successful recovery — success notification, retry button
  // hidden, nothing readable in the archive (#172).
  RecoveredText.isPresent(inRecoveryJSON: data)
}

/// The `failure_category` string exactly as recover.sh wrote it, before it is
/// mapped onto the enum (which collapses anything unrecognized to `.unknown`).
func recoveryJSONRawFailureCategory(_ data: Data) -> String? {
  guard
    let object = try? JSONSerialization.jsonObject(with: data),
    let payload = object as? [String: Any],
    let recovered = payload["recovered"] as? [String: Any]
  else {
    return nil
  }
  return recovered["failure_category"] as? String
}

func recoveryJSONFailureCategory(_ data: Data) -> RecoveryFailureCategory? {
  guard
    let object = try? JSONSerialization.jsonObject(with: data),
    let payload = object as? [String: Any],
    let recovered = payload["recovered"] as? [String: Any],
    let raw = recovered["failure_category"] as? String
  else {
    return nil
  }

  return RecoveryFailureCategory(rawValue: raw) ?? .unknown
}

private func recoveryDiagnosticJSON(exitCode: Int?, error: String) -> Data {
  var payload: [String: Any] = [
    "schema_version": 1,
    "recovered": [
      "text_b64": NSNull(),
      "length": NSNull(),
      "source": NSNull(),
      "wal_offset": NSNull(),
      "failure_category": RecoveryFailureCategory.scriptError.rawValue
    ],
    "error": error
  ]
  if let exitCode {
    payload["exit_code"] = exitCode
  }
  return (try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])) ?? Data()
}

private func isoString(_ date: Date) -> String {
  ISO8601DateFormatter.archiveISO.string(from: date)
}

private func compactTimestamp(_ date: Date) -> String {
  DateFormatter.archiveName.string(from: date)
}

private extension ISO8601DateFormatter {
  static let archiveISO: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    return formatter
  }()
}

private extension DateFormatter {
  static let archiveName: DateFormatter = {
    let formatter = DateFormatter()
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "yyyy-MM-dd'T'HHmmss'Z'"
    return formatter
  }()
}

public func defaultMessagesDirURL(home: URL = imuUserHomeDirectory()) -> URL {
  home
    .appendingPathComponent("Library", isDirectory: true)
    .appendingPathComponent("Messages", isDirectory: true)
}

public func defaultRecoverScriptURL() -> URL {
  let fileManager = FileManager.default
  let cwdCandidate = URL(fileURLWithPath: fileManager.currentDirectoryPath, isDirectory: true)
    .appendingPathComponent("scripts", isDirectory: true)
    .appendingPathComponent("recover.sh", isDirectory: false)
  if fileManager.fileExists(atPath: cwdCandidate.path) {
    return cwdCandidate
  }

  let executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
  let installCandidate = executableURL
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .appendingPathComponent("scripts", isDirectory: true)
    .appendingPathComponent("recover.sh", isDirectory: false)
  if fileManager.fileExists(atPath: installCandidate.path) {
    return installCandidate
  }

  return cwdCandidate
}


/// Replace `recovered.failure_category` in a recover.sh JSON payload, preserving
/// every other field. Returns the input unchanged if it isn't the shape we expect —
/// a malformed payload is the recovery script's problem to report, not ours to mangle.
private func rewriteFailureCategory(in data: Data, to category: RecoveryFailureCategory) -> Data {
  guard var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
    return data
  }
  var recovered = (object["recovered"] as? [String: Any]) ?? [:]
  recovered["failure_category"] = category.rawValue
  object["recovered"] = recovered
  guard let rewritten = try? JSONSerialization.data(
    withJSONObject: object, options: [.prettyPrinted, .sortedKeys]
  ) else {
    return data
  }
  return rewritten
}
