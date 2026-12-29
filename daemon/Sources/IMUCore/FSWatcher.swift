import CoreServices
import Foundation

public enum FSWatcherError: Error, Equatable, LocalizedError {
  case parentDirectoryMissing(String)
  case streamCreationFailed(String)

  public var errorDescription: String? {
    switch self {
    case let .parentDirectoryMissing(path):
      return "watch directory does not exist: \(path)"
    case let .streamCreationFailed(path):
      return "failed to create FSEvents stream for \(path)"
    }
  }
}

public final class FSWatcher {
  public typealias ChangeHandler = (Int64) -> Void

  private let walURL: URL
  private let watchRoot: URL
  private let coalesceInterval: TimeInterval
  private let pollInterval: TimeInterval
  private let enableFSEvents: Bool
  private let enableVnodeWatch: Bool
  private let handler: ChangeHandler
  private let queue: DispatchQueue
  private var stream: FSEventStreamRef?
  private var pendingCallback: DispatchWorkItem?
  private var pollTimer: DispatchSourceTimer?
  // kqueue EVFILT_VNODE watch on the WAL file itself — the primary signal.
  // FSEvents only reports a content change when the writing fd is closed, and
  // Messages keeps one SQLite connection (one open WAL fd) for its lifetime,
  // so FSEvents sees none of its WAL writes; the vnode watch fires on every
  // write(2). Measured against a long-lived writer process (50 writes):
  // FSEvents 0/50, vnode 50/50 at median 1 ms, 1 Hz poll median 498 ms.
  // The fd is O_EVTONLY and SQLite takes no POSIX locks on the -wal file, so
  // holding and closing it cannot drop SQLite's locks in this process.
  private var vnodeSource: DispatchSourceFileSystemObject?
  private var vnodeInode: UInt64 = 0
  // `.absent` sentinel = never reported. Set to the current signature on
  // start() so the first poll cycle does not spuriously fire on the file's
  // pre-existing state. Comparing the full signature (size + nanosecond mtime +
  // inode), not just size, is what lets the poll fallback catch same-size
  // in-place WAL rewrites in SQLite's post-checkpoint steady state (#111).
  private var lastReportedSignature: WALChangeSignature = .absent

  public init(
    walURL: URL = defaultMessagesWalURL(),
    coalesceInterval: TimeInterval = 0.25,
    pollInterval: TimeInterval = 1.0,
    enableFSEvents: Bool = true,
    enableVnodeWatch: Bool = true,
    handler: @escaping ChangeHandler
  ) {
    self.walURL = walURL.standardizedFileURL
    self.watchRoot = walURL.deletingLastPathComponent().standardizedFileURL
    self.coalesceInterval = coalesceInterval
    self.pollInterval = pollInterval
    self.enableFSEvents = enableFSEvents
    self.enableVnodeWatch = enableVnodeWatch
    self.handler = handler
    self.queue = DispatchQueue(label: "com.imu.watcher.fsevents")
  }

  deinit {
    stop()
  }

  public func start() throws {
    try queue.sync {
      guard stream == nil, pollTimer == nil, vnodeSource == nil else {
        return
      }

      guard FileManager.default.fileExists(atPath: watchRoot.path) else {
        throw FSWatcherError.parentDirectoryMissing(watchRoot.path)
      }

      if enableFSEvents {
        let eventLatency = min(coalesceInterval, 0.05)
        var context = FSEventStreamContext(
          version: 0,
          info: Unmanaged.passUnretained(self).toOpaque(),
          retain: nil,
          release: nil,
          copyDescription: nil
        )
        let pathsToWatch = [watchRoot.path] as CFArray
        let flags = FSEventStreamCreateFlags(
          kFSEventStreamCreateFlagFileEvents |
            kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagNoDefer
        )

        guard let newStream = FSEventStreamCreate(
          kCFAllocatorDefault,
          Self.handleEvents,
          &context,
          pathsToWatch,
          FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
          eventLatency,
          flags
        ) else {
          throw FSWatcherError.streamCreationFailed(walURL.path)
        }

        FSEventStreamSetDispatchQueue(newStream, queue)
        guard FSEventStreamStart(newStream) else {
          FSEventStreamInvalidate(newStream)
          FSEventStreamRelease(newStream)
          throw FSWatcherError.streamCreationFailed(walURL.path)
        }

        stream = newStream
      }

      lastReportedSignature = WALChangeSignature.read(at: walURL)
      armVnodeWatchIfNeeded()

      if pollInterval > 0 {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
          deadline: .now() + pollInterval,
          repeating: pollInterval,
          leeway: .milliseconds(100)
        )
        timer.setEventHandler { [weak self] in
          self?.pollWAL()
        }
        timer.resume()
        pollTimer = timer
      }
    }
  }

  public func stop() {
    queue.sync {
      pendingCallback?.cancel()
      pendingCallback = nil

      pollTimer?.cancel()
      pollTimer = nil

      disarmVnodeWatch()

      if let activeStream = stream {
        FSEventStreamStop(activeStream)
        FSEventStreamInvalidate(activeStream)
        FSEventStreamRelease(activeStream)
        stream = nil
      }
    }
  }

  public static func fileSize(at url: URL) -> Int64 {
    guard
      let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
      let size = attributes[.size] as? NSNumber
    else {
      return 0
    }

    return size.int64Value
  }

  private static let handleEvents: FSEventStreamCallback = { _, info, eventCount, eventPaths, _, _ in
    guard let info else {
      return
    }

    let watcher = Unmanaged<FSWatcher>.fromOpaque(info).takeUnretainedValue()
    let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] ?? []
    watcher.handle(paths: paths.prefix(eventCount))
  }

  private func handle<S: Sequence>(paths: S) where S.Element == String {
    let targetPath = walURL.path
    let sawWalChange = paths.contains { path in
      URL(fileURLWithPath: path).standardizedFileURL.path == targetPath
    }

    guard sawWalChange else {
      return
    }

    // A create/rename event on the WAL path is the earliest chance to re-arm
    // the vnode watch on a replaced file.
    armVnodeWatchIfNeeded()
    scheduleCoalescedCallback()
  }

  /// Whether the vnode watch currently holds an fd, and on which inode.
  /// Internal for tests.
  var armedVnodeInode: UInt64? {
    queue.sync { vnodeSource == nil ? nil : vnodeInode }
  }

  /// Opens the vnode watch on the WAL, or re-opens it when the file at the
  /// path is no longer the one the fd points at (deleted, renamed over,
  /// recreated). Called on `queue` from start(), every poll tick and FSEvents
  /// WAL events. A missing WAL just leaves the watch disarmed until a later
  /// call finds it; the poll keeps covering that gap.
  private func armVnodeWatchIfNeeded() {
    guard enableVnodeWatch else {
      return
    }
    let inode = WALChangeSignature.read(at: walURL).inode
    if vnodeSource != nil, inode == vnodeInode {
      return
    }
    disarmVnodeWatch()
    guard inode != 0 else {
      return
    }

    let fd = open(walURL.path, O_EVTONLY)
    guard fd >= 0 else {
      return
    }
    var info = stat()
    guard fstat(fd, &info) == 0 else {
      close(fd)
      return
    }

    let source = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: fd,
      eventMask: [.write, .extend, .attrib, .delete, .rename, .revoke],
      queue: queue
    )
    source.setEventHandler { [weak self, weak source] in
      guard let self, let source else {
        return
      }
      let events = source.data
      if !events.isDisjoint(with: [.delete, .rename, .revoke]) {
        // The fd now points at a file that is gone from the path; re-arm on
        // whatever is there now (or leave it to the next poll tick).
        armVnodeWatchIfNeeded()
      }
      scheduleCoalescedCallback()
    }
    source.setCancelHandler {
      close(fd)
    }
    vnodeSource = source
    vnodeInode = UInt64(info.st_ino)
    source.resume()
  }

  private func disarmVnodeWatch() {
    vnodeSource?.cancel()
    vnodeSource = nil
    vnodeInode = 0
  }

  /// Called by the polling timer on `queue`. Detects WAL changes that FSEvents
  /// may have missed (a known macOS quirk for high-frequency writes inside
  /// TCC-protected directories like `~/Library/Messages`, issue #59). Compares
  /// the full change signature — not just size — so a same-size in-place frame
  /// overwrite in SQLite's post-checkpoint steady state is still caught (#111).
  /// Also re-arms the vnode watch if the WAL was replaced or appeared late.
  private func pollWAL() {
    armVnodeWatchIfNeeded()
    let currentSignature = WALChangeSignature.read(at: walURL)
    guard currentSignature != lastReportedSignature else {
      return
    }
    scheduleCoalescedCallback()
  }

  private func scheduleCoalescedCallback() {
    guard pendingCallback == nil else {
      return
    }

    let callback = DispatchWorkItem { [weak self] in
      guard let self else {
        return
      }

      pendingCallback = nil
      let signature = WALChangeSignature.read(at: walURL)
      lastReportedSignature = signature
      handler(signature.byteSize)
    }

    pendingCallback = callback
    queue.asyncAfter(deadline: .now() + coalesceInterval, execute: callback)
  }
}

public func defaultMessagesWalURL(home: URL = imuUserHomeDirectory()) -> URL {
  home
    .appendingPathComponent("Library", isDirectory: true)
    .appendingPathComponent("Messages", isDirectory: true)
    .appendingPathComponent("chat.db-wal", isDirectory: false)
}
