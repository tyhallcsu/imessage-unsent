import Dispatch
import Foundation
import IMUCore

enum WatcherDaemonError: Error, LocalizedError {
  case alreadyRunning(String)

  var errorDescription: String? {
    switch self {
    case let .alreadyRunning(lockPath):
      return "another imu-watcher instance holds \(lockPath) — "
        + "is the LaunchAgent already loaded? (launchctl print gui/$(id -u)/com.imu.watcher)"
    }
  }
}

private final class DetectorRef {
  var detector: RetractionDetector?
}

final class WatcherDaemon {
  private let queue = DispatchQueue(label: "com.imu.watcher.daemon")
  private let stopSemaphore = DispatchSemaphore(value: 0)
  private let statusBoard = DaemonStatusBoard()
  private var heartbeatTimer: DispatchSourceTimer?
  private var signalSources: [DispatchSourceSignal] = []
  private var walWatcher: FSWatcher?
  private var walSnapshotter: WALSnapshotter?
  private var detector: RetractionDetector?
  /// The detector as the pipeline's pruning sees it. Set once, before the first
  /// pipeline run, and never cleared, so the pipeline queue never reads
  /// `detector` while `stop()` clears it.
  private let pruneDetector = DetectorRef()
  private var archivePipeline: ArchivePipeline?
  private var notifier: RecoveryNotifier?
  private var controlServer: ControlServer?
  /// From config (`monitoring_grace_seconds`); how far back a fresh install looks (#160).
  private var daemonLog: DaemonLog?
  private var monitoringGraceWindow: TimeInterval = RetractionDetector.defaultMonitoringGraceWindow
  /// From config (`keep_failed_snapshots`); off = slim unrecovered archives.
  private var keepFailedSnapshots = false
  /// From config (`auto_compact_recovered`); on = compact recovered archives.
  private var autoCompactRecovered = true
  private var lastWalSize: Int64 = 0
  private var stopped = false
  // Detection + archiving run here, NOT on the FSWatcher queue (#143): a
  // recover.sh run can take up to ~2 minutes, and while it occupied the
  // watcher queue neither FSEvents nor the poll timer could fire, so no WAL
  // snapshots were taken — a second retraction in that window could be
  // checkpointed away unsnapshotted, exactly the loss the #67 buffer exists
  // to prevent. Serial, so RetractionDetector state stays single-threaded.
  private let pipelineQueue = DispatchQueue(label: "com.imu.watcher.pipeline")
  // Held (never closed) for the process lifetime — the flock IS the
  // single-instance guard.
  private var instanceLockFD: Int32 = -1

  func run() throws {
    // A client that vanishes mid-response must surface as an EPIPE write
    // error, not a fatal SIGPIPE (#141). SO_NOSIGPIPE on accepted fds is the
    // primary guard; this covers any other fd the process ever writes.
    signal(SIGPIPE, SIG_IGN)

    let configURL = defaultConfigURL()
    let config = try ConfigStore(url: configURL).load()
    monitoringGraceWindow = TimeInterval(config.monitoringGraceSeconds)
    keepFailedSnapshots = config.keepFailedSnapshots
    autoCompactRecovered = config.autoCompactRecovered
    daemonLog = DaemonLog(
      fileURL: defaultDaemonLogURL(),
      saltURL: expandTilde(config.dataDir)
        .appendingPathComponent("log-salt", isDirectory: false)
    )
    let dataDir = expandTilde(config.dataDir)
    try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dataDir.path)

    // Single-instance guard (#141): a hand-run `imu-watcher` next to the
    // LaunchAgent used to steal the control socket and race state.json and
    // the archives dir. flock is inherited by nothing and dies with us, so
    // a crash can never wedge the lock.
    let lockURL = dataDir.appendingPathComponent("daemon.lock", isDirectory: false)
    instanceLockFD = open(lockURL.path, O_CREAT | O_WRONLY | O_CLOEXEC, 0o600)
    guard instanceLockFD >= 0, flock(instanceLockFD, LOCK_EX | LOCK_NB) == 0 else {
      throw WatcherDaemonError.alreadyRunning(lockURL.path)
    }
    let archivesDir = dataDir.appendingPathComponent("archives", isDirectory: true)
    notifier = RecoveryNotifier(config: config.notifications)
    // Construct the snapshotter FIRST: the pipeline owns the copy-into-archive
    // step now, so it needs the buffer at construction time (#169).
    let snapshotter = WALSnapshotter(
      storeDir: dataDir.appendingPathComponent("wal-history", isDirectory: true)
    )
    walSnapshotter = snapshotter
    archivePipeline = ArchivePipeline(
      archivesDir: archivesDir,
      retentionLimit: config.archiveRetention,
      maxArchiveBytes: config.archiveMaxBytes,
      maxArchiveAgeDays: config.archiveMaxAgeDays,
      walSnapshotter: snapshotter,
      minFreeDiskBytes: Int64(config.minFreeDiskGB) * 1_000_000_000,
      log: { [weak self] message in self?.log(message) },
      // Pruning runs inside archive(), on the pipeline queue that also marks
      // the detector. No detector means unknown: keep it as if a retry were
      // pending.
      retryPending: { [pruneDetector] guid in pruneDetector.detector?.isRetryPending(guid: guid) ?? true }
    )

    statusBoard.recordStart()
    let server = ControlServer(
      socketPath: dataDir.appendingPathComponent("daemon.sock", isDirectory: false),
      statusBoard: statusBoard,
      historyReader: ArchiveHistoryReader(
        archivesDir: archivesDir,
        onSkip: { [weak self] name, reason in
          self?.log("history skip dir=\(name) reason=\(reason)")
        }
      ),
      version: imuDaemonVersion,
      dataDir: dataDir,
      notificationsShow: config.notifications.show,
      addressBook: AddressBookDirectory(),
      archivePipeline: archivePipeline,
      logger: { [weak self] message in self?.log(message) }
    )
    try server.start()
    controlServer = server

    log("imu-watcher starting log_level=\(config.logLevel) data_dir=\(dataDir.path) version=\(imuDaemonVersion)")
    try startWalWatcher()
    installSignalHandlers()
    probeChatDBAccess()
    startHeartbeat()
    stopSemaphore.wait()
    log("imu-watcher stopped")
  }

  func selfTest() throws {
    let config = try ConfigStore(url: defaultConfigURL()).load()
    let dataDir = expandTilde(config.dataDir)
    let detectorResult = try runDetectorSelfTest()
    let payload = [
      "status": "ok",
      "log_level": config.logLevel,
      "data_dir": dataDir.path,
      "detector_event_count": detectorResult.eventCount,
      "detector_latency_ms": detectorResult.latencyMS
    ] as [String: Any]
    let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
    print(String(data: data, encoding: .utf8) ?? "{}")
  }

  private func installSignalHandlers() {
    for signalNumber in [SIGTERM, SIGINT] {
      signal(signalNumber, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: queue)
      source.setEventHandler { [weak self] in
        self?.stop(reason: "signal \(signalNumber)")
      }
      source.resume()
      signalSources.append(source)
    }
  }

  private func startHeartbeat() {
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now(), repeating: .seconds(60))
    timer.setEventHandler { [weak self] in
      self?.log("heartbeat status=idle")
      self?.probeChatDBAccess()
      // Age out stale WAL snapshots during quiet periods too — snapshot()
      // only trims on write activity (#143).
      self?.walSnapshotter?.trimExpired()
    }
    timer.resume()
    heartbeatTimer = timer
  }

  /// Probes the daemon's TCC permission for `chat.db` by attempting an
  /// `open(2)` and immediate close. Stat-only access can succeed under TCC
  /// while `open` still fails (#59 surfaced this), so we record the open
  /// result on the status board for the GUI to display.
  private func probeChatDBAccess() {
    let url = defaultMessagesChatDBURL()
    do {
      let handle = try FileHandle(forReadingFrom: url)
      try handle.close()
      statusBoard.recordChatDBProbe(readable: true)
    } catch {
      statusBoard.recordChatDBProbe(readable: false)
      log("chat.db probe failed error=\(error.localizedDescription)")
    }
  }

  private func startWalWatcher() throws {
    let walURL = defaultMessagesWalURL()
    let chatDBURL = defaultMessagesChatDBURL()
    // Route state-store diagnostics (e.g. corrupt state.json quarantine, #109)
    // into the daemon log so a reset is visible rather than silent.
    detector = try RetractionDetector(
      chatDBURL: chatDBURL,
      stateStore: DetectorStateStore(logger: { [weak self] in self?.log($0) }),
      monitoringGraceWindow: monitoringGraceWindow
    )
    pruneDetector.detector = detector
    lastWalSize = FSWatcher.fileSize(at: walURL)
    let watcher = FSWatcher(walURL: walURL) { [weak self] size in
      self?.handleWalChange(size: size)
    }

    try watcher.start()
    walWatcher = watcher
    log("watching wal path=\(walURL.path) initial_size=\(lastWalSize)")

    // FSWatcher records the current WAL signature on start() so the first poll
    // does not fire on pre-existing state, and detection otherwise only runs from
    // handleWalChange. Without this pass, a retraction that happened inside the
    // grace window — the exact case the window exists for, someone installing
    // right after seeing a message vanish — would wait for an unrelated WAL write
    // while its recoverable frame ages out. Run one detection now (#160).
    if let detector, let archivePipeline {
      let walSnapshotter = self.walSnapshotter
      let notifier = self.notifier
      // Snapshot BEFORE detecting, same order as handleWalChange, so the buffer
      // holds the WAL as it was at startup rather than after any intervening
      // checkpoint.
      //
      // Caveat worth knowing: the buffer does not currently reach recover.sh at
      // all — it is copied into the archive AFTER archive() has already run the
      // script (#169). So this preserves the frames for a later attempt (manual
      // recover.sh against the archive, or the iPhone-backup retry), not for the
      // immediate run. Once #169 lands, this ordering is what makes the buffer
      // useful to the grace-window event.
      do {
        _ = try walSnapshotter?.snapshot()
      } catch {
        log("startup wal snapshot error=\(error.localizedDescription)")
      }
      log("startup detection pass (grace window)")
      pipelineQueue.async { [weak self] in
        self?.runDetectionPipeline(
          detector: detector,
          archivePipeline: archivePipeline,
          walSnapshotter: walSnapshotter,
          notifier: notifier
        )
      }
    }
  }

  private func handleWalChange(size: Int64) {
    // Snapshot the WAL into the rolling buffer FIRST, before any SQL work
    // that might race against iMessage's auto-checkpoint (#67). The buffer is
    // intended as recovery's fallback when the live WAL no longer contains the
    // pre-retract page — though see #169: it is copied into the archive after
    // recover.sh has already run, so today it only serves later attempts.
    do {
      _ = try walSnapshotter?.snapshot()
    } catch {
      log("wal snapshot error=\(error.localizedDescription)")
    }

    let delta = size - lastWalSize
    lastWalSize = size
    let deltaText = delta >= 0 ? "+\(delta)" : "\(delta)"
    log("wal change size=\(size) delta=\(deltaText)")
    statusBoard.recordWalChange(size: size)

    guard let detector, let archivePipeline else {
      return
    }

    // Capture the refs HERE (watcher queue) so the pipeline never reads
    // self's mutable properties from another queue.
    let walSnapshotter = self.walSnapshotter
    let notifier = self.notifier
    pipelineQueue.async { [weak self] in
      self?.runDetectionPipeline(
        detector: detector,
        archivePipeline: archivePipeline,
        walSnapshotter: walSnapshotter,
        notifier: notifier
      )
    }
  }

  private func runDetectionPipeline(
    detector: RetractionDetector,
    archivePipeline: ArchivePipeline,
    walSnapshotter: WALSnapshotter?,
    notifier: RecoveryNotifier?
  ) {
    do {
      let events = try detector.detect()
      // Every event the loop touched — including ones whose archive() threw —
      // must reach markProcessed: it caps the high-water below events that
      // still have retry attempts left, so omitting a failed event here
      // would let a newer success starve its retries forever (#142).
      var handledEvents: [RetractionDetected] = []
      for event in events {
        log(
          "retraction detected rowid=\(event.rowid) guid=\(event.guid) " +
            "handle=\(event.handle) edited_at=\(event.editedAt)"
        )
        // Recovered / terminal-diagnosis / retry policy, archive reuse and
        // slimming live in RetractionEventProcessor so they are testable.
        let processor = RetractionEventProcessor(
          detector: detector,
          archivePipeline: archivePipeline,
          keepFailedSnapshots: keepFailedSnapshots,
          autoCompactRecovered: autoCompactRecovered,
          log: { [weak self] in self?.log($0) }
        )
        do {
          _ = try processor.process(event) { complete in
            notifier?.notify(complete)
            statusBoard.recordRecovery()
          }
        } catch {
          statusBoard.recordError(error.localizedDescription)
        }
        handledEvents.append(event)
      }
      try detector.markProcessed(handledEvents)
    } catch {
      log("detector error=\(error.localizedDescription)")
      statusBoard.recordError(error.localizedDescription)
    }
  }

  private func stop(reason: String) {
    guard !stopped else {
      return
    }
    stopped = true
    heartbeatTimer?.cancel()
    walWatcher?.stop()
    walWatcher = nil
    walSnapshotter = nil
    detector = nil
    archivePipeline = nil
    notifier = nil
    controlServer?.stop()
    controlServer = nil
    log("shutdown requested reason=\(reason)")
    stopSemaphore.signal()
  }

  private func log(_ message: String) {
    // Redacts handles and rotates by size; see DaemonLog (#174). Falls back to a
    // bare print if the log could not be constructed, so a logging problem never
    // silences the daemon.
    if let daemonLog {
      daemonLog.write(message)
    } else {
      print("[\(ISO8601DateFormatter().string(from: Date()))] \(message)")
      fflush(stdout)
    }
  }
}

private struct DetectorSelfTestResult {
  let eventCount: Int
  let latencyMS: Double
}

private enum DetectorSelfTestError: Error, LocalizedError {
  case timeout
  case noEvents
  case latencyExceeded(Double)
  case sqliteFailed(String)

  var errorDescription: String? {
    switch self {
    case .timeout:
      return "self-test timed out waiting for detector event"
    case .noEvents:
      return "self-test did not detect the synthetic retraction"
    case let .latencyExceeded(latencyMS):
      return "self-test detector latency exceeded 500 ms: \(latencyMS) ms"
    case let .sqliteFailed(message):
      return "self-test sqlite command failed: \(message)"
    }
  }
}

private func runDetectorSelfTest() throws -> DetectorSelfTestResult {
  let root = FileManager.default.temporaryDirectory
    .appendingPathComponent("imu-detector-self-test-\(UUID().uuidString)", isDirectory: true)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer {
    try? FileManager.default.removeItem(at: root)
  }

  let chatDBURL = root.appendingPathComponent("chat.db", isDirectory: false)
  let walURL = root.appendingPathComponent("chat.db-wal", isDirectory: false)
  let stateURL = root.appendingPathComponent("state.json", isDirectory: false)
  try runSQLite(
    chatDBURL,
    sql: """
    PRAGMA journal_mode=WAL;
    PRAGMA wal_autocheckpoint=0;
    CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT NOT NULL, service TEXT);
    CREATE TABLE message (
      ROWID INTEGER PRIMARY KEY,
      guid TEXT NOT NULL,
      handle_id INTEGER,
      date_edited INTEGER,
      is_empty INTEGER,
      is_from_me INTEGER
    );
    INSERT INTO handle (ROWID, id, service) VALUES (1, '+15550001000', 'iMessage');
    """
  )

  let detector = try RetractionDetector(
    chatDBURL: chatDBURL,
    stateStore: DetectorStateStore(url: stateURL)
  )
  let semaphore = DispatchSemaphore(value: 0)
  let lock = NSLock()
  var detectedEvents: [RetractionDetected] = []
  var callbackError: Error?
  var writeStartedAt = Date()
  var latencyMS = 0.0
  let watcher = FSWatcher(walURL: walURL, coalesceInterval: 0.05) { _ in
    do {
      let events = try detector.detect()
      guard !events.isEmpty else {
        return
      }
      try detector.markProcessed(events)
      lock.lock()
      detectedEvents = events
      latencyMS = Date().timeIntervalSince(writeStartedAt) * 1000
      lock.unlock()
      semaphore.signal()
    } catch {
      lock.lock()
      callbackError = error
      lock.unlock()
      semaphore.signal()
    }
  }
  try watcher.start()
  defer {
    watcher.stop()
  }

  let editedAt = appleEpochNanoseconds()
  writeStartedAt = Date()
  try runSQLite(
    chatDBURL,
    sql: """
    PRAGMA journal_mode=WAL;
    PRAGMA wal_autocheckpoint=0;
    INSERT INTO message (guid, handle_id, date_edited, is_empty, is_from_me)
    VALUES ('self-test-guid', 1, \(editedAt), 1, 0);
    """
  )

  guard semaphore.wait(timeout: .now() + 2) == .success else {
    throw DetectorSelfTestError.timeout
  }
  if let callbackError {
    throw callbackError
  }
  guard !detectedEvents.isEmpty else {
    throw DetectorSelfTestError.noEvents
  }
  guard latencyMS < 500 else {
    throw DetectorSelfTestError.latencyExceeded(latencyMS)
  }

  return DetectorSelfTestResult(eventCount: detectedEvents.count, latencyMS: latencyMS)
}

private func runSQLite(_ databaseURL: URL, sql: String) throws {
  let process = Process()
  let stdout = Pipe()
  let stderr = Pipe()
  process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
  process.arguments = [databaseURL.path, sql]
  process.standardOutput = stdout
  process.standardError = stderr
  try process.run()
  process.waitUntilExit()
  _ = stdout.fileHandleForReading.readDataToEndOfFile()

  guard process.terminationStatus == 0 else {
    let data = stderr.fileHandleForReading.readDataToEndOfFile()
    let message = String(data: data, encoding: .utf8) ?? "exit \(process.terminationStatus)"
    throw DetectorSelfTestError.sqliteFailed(message.trimmingCharacters(in: .whitespacesAndNewlines))
  }
}

private func appleEpochNanoseconds(date: Date = Date()) -> Int64 {
  Int64(date.timeIntervalSinceReferenceDate * 1_000_000_000)
}

let usageText = """
usage: imu-watcher [--version | --help | --self-test]

Runs the imessage-unsent watcher daemon (normally via the LaunchAgent).
  --version    print the daemon version and exit
  --help       print this help and exit
  --self-test  run the synthetic detector self-test and exit
"""

let daemon = WatcherDaemon()

do {
  // Strict argv handling (#141): an unknown flag used to fall through to
  // daemon.run() — `imu-watcher --version` started a SECOND daemon that
  // stole the control socket from the LaunchAgent instance.
  let arguments = Array(CommandLine.arguments.dropFirst())
  switch arguments.first {
  case nil:
    try daemon.run()
  case "--self-test":
    try daemon.selfTest()
  case "--version":
    print(imuDaemonVersion)
  case "--help", "-h":
    print(usageText)
  case let .some(unknown):
    fputs("imu-watcher: unknown argument '\(unknown)'\n\(usageText)\n", stderr)
    exit(2)
  }
} catch {
  fputs("imu-watcher error: \(error.localizedDescription)\n", stderr)
  exit(1)
}
