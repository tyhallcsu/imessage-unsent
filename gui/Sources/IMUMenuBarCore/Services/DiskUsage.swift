import Foundation

// MARK: - Allocated size

/// Disk-usage helpers shared by the History window's "Disk" stat and the
/// App Doctor storage checks.
///
/// Sizes are *allocated* bytes (the blocks a file actually occupies), not
/// logical bytes. Logical size badly overstated archive usage: each archive
/// holds an APFS clone (`clonefile`) of `chat.db`, whose logical size is the
/// full database even though it shares its blocks with the live copy — six
/// archives read "6.76 GB" while deleting them freed about 1 GB.
///
/// Allocated size is the closest cheap estimate, not an exact one: APFS
/// reports a clone's allocated size as if it owned every block, so blocks a
/// clone still shares with `chat.db` (or with another clone) are still
/// double-counted. A precise clone-aware number would need per-extent
/// queries, which is not worth the cost for a summary badge.
public enum DiskUsage {
  public struct Totals: Equatable {
    public let bytes: Int64
    public let fileCount: Int

    public init(bytes: Int64, fileCount: Int) {
      self.bytes = bytes
      self.fileCount = fileCount
    }
  }

  static let resourceKeys: [URLResourceKey] = [
    .isDirectoryKey,
    .totalFileAllocatedSizeKey,
    .fileAllocatedSizeKey
  ]

  /// Sums allocated bytes and counts non-directory entries under `dir`.
  /// Returns zero totals for a missing or empty directory.
  public static func allocatedSize(
    of dir: URL,
    fileManager: FileManager = .default
  ) -> Totals {
    var total: Int64 = 0
    var count = 0
    let enumerator = fileManager.enumerator(
      at: dir,
      includingPropertiesForKeys: resourceKeys,
      options: []
    )
    while let item = enumerator?.nextObject() as? URL {
      guard let values = try? item.resourceValues(forKeys: Set(resourceKeys)) else { continue }
      if values.isDirectory == true { continue }
      total += Int64(allocatedBytes(values))
      count += 1
    }
    return Totals(bytes: total, fileCount: count)
  }

  /// `totalFileAllocatedSize` includes resource forks and extended
  /// attributes; fall back to the data fork's allocation when it is absent.
  static func allocatedBytes(_ values: URLResourceValues) -> Int {
    values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0
  }

  /// Bytes available on the volume holding `url`. Walks up to the nearest
  /// existing ancestor so a not-yet-created archives dir still resolves to
  /// its volume. Prefers the "important usage" figure, which counts purgeable
  /// space macOS will reclaim on demand — the number Finder shows.
  public static func availableCapacity(
    forVolumeOf url: URL,
    fileManager: FileManager = .default
  ) -> Int64? {
    var candidate = url.standardizedFileURL
    while !fileManager.fileExists(atPath: candidate.path) {
      let parent = candidate.deletingLastPathComponent()
      if parent.path == candidate.path { return nil }
      candidate = parent
    }
    let keys: Set<URLResourceKey> = [
      .volumeAvailableCapacityForImportantUsageKey,
      .volumeAvailableCapacityKey
    ]
    guard let values = try? candidate.resourceValues(forKeys: keys) else { return nil }
    if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
      return important
    }
    return values.volumeAvailableCapacity.map(Int64.init)
  }
}

// MARK: - Storage probing (App Doctor)

public protocol StorageProbing {
  /// Allocated bytes under `dir`, or nil when the directory does not exist.
  func allocatedBytes(of dir: URL) -> Int64?
  /// Free bytes on the volume holding `url`, or nil when unknown.
  func availableBytes(onVolumeOf url: URL) -> Int64?
}

public struct DefaultStorageProbe: StorageProbing {
  private let fileManager: FileManager

  public init(fileManager: FileManager = .default) {
    self.fileManager = fileManager
  }

  public func allocatedBytes(of dir: URL) -> Int64? {
    var isDir: ObjCBool = false
    guard fileManager.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else {
      return nil
    }
    return DiskUsage.allocatedSize(of: dir, fileManager: fileManager).bytes
  }

  public func availableBytes(onVolumeOf url: URL) -> Int64? {
    DiskUsage.availableCapacity(forVolumeOf: url, fileManager: fileManager)
  }
}

// MARK: - Daemon version probing

public enum DaemonVersionProbeResult: Equatable, Sendable {
  /// `imu-watcher --version` printed this version.
  case version(String)
  /// The binary predates the strict argv handling from #141, so running it
  /// with `--version` would start a second daemon. It was not executed.
  case predatesVersionFlag
  /// The probe could not produce a version (launch failure, timeout, junk).
  case unavailable(String)
}

public protocol DaemonVersionProbing {
  func installedVersion(binary: URL) -> DaemonVersionProbeResult
}

/// Runs `<binary> --version` with a short timeout. Before #141 the daemon
/// ignored unknown flags and fell through to `daemon.run()`, so `--version`
/// on an old binary would launch a second watcher that stole the control
/// socket. The probe therefore only executes binaries that contain the
/// usage string introduced alongside strict argv handling; anything without
/// it is reported as `.predatesVersionFlag` without being run.
public struct DefaultDaemonVersionProbe: DaemonVersionProbing {
  /// Present in every `imu-watcher` built since #141 (the usage text).
  public static let strictArgvMarker = Data("usage: imu-watcher [--version".utf8)

  private let timeout: TimeInterval

  public init(timeout: TimeInterval = 3.0) {
    self.timeout = timeout
  }

  public func installedVersion(binary: URL) -> DaemonVersionProbeResult {
    guard let contents = try? Data(contentsOf: binary, options: .alwaysMapped) else {
      return .unavailable("could not read \(binary.path)")
    }
    guard contents.range(of: Self.strictArgvMarker) != nil else {
      return .predatesVersionFlag
    }
    let process = Process()
    process.executableURL = binary
    process.arguments = ["--version"]
    let stdoutPipe = Pipe()
    process.standardOutput = stdoutPipe
    process.standardError = FileHandle.nullDevice
    do {
      try process.run()
    } catch {
      return .unavailable("failed to launch: \(error.localizedDescription)")
    }
    let timer = DispatchWorkItem { [weak process] in
      if let proc = process, proc.isRunning { proc.terminate() }
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
    // `--version` prints one short line, well under the pipe buffer, so
    // waiting before reading cannot deadlock.
    process.waitUntilExit()
    timer.cancel()
    let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
    let output = String(data: data, encoding: .utf8)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard process.terminationStatus == 0, DaemonVersion.parse(output) != nil else {
      return .unavailable("`--version` exited \(process.terminationStatus) with output \"\(output.prefix(80))\"")
    }
    return .version(output)
  }
}

/// Numeric comparison of `MAJOR.MINOR.PATCH` versions. A leading `v` and any
/// pre-release suffix (`-rc1`) are ignored, matching the release workflow's
/// base-semver guard.
public enum DaemonVersion {
  public static func parse(_ raw: String) -> [Int]? {
    var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if text.hasPrefix("v") { text.removeFirst() }
    if let dash = text.firstIndex(of: "-") { text = String(text[..<dash]) }
    let parts = text.split(separator: ".", omittingEmptySubsequences: false)
    guard !parts.isEmpty, parts.count <= 4 else { return nil }
    var numbers: [Int] = []
    for part in parts {
      guard let value = Int(part), value >= 0 else { return nil }
      numbers.append(value)
    }
    return numbers
  }

  /// Orders two versions numerically, padding the shorter with zeros
  /// ("0.6" == "0.6.0"). Suffixed dev builds ("0.6.4-main.137fd79") compare
  /// as their base version. Nil when either side is not a parseable version
  /// (e.g. a bare `dev` build).
  public static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult? {
    guard let left = parse(lhs), let right = parse(rhs) else { return nil }
    let width = max(left.count, right.count)
    let paddedLeft = left + Array(repeating: 0, count: width - left.count)
    let paddedRight = right + Array(repeating: 0, count: width - right.count)
    if paddedLeft == paddedRight { return .orderedSame }
    return paddedLeft.lexicographicallyPrecedes(paddedRight) ? .orderedAscending : .orderedDescending
  }

  /// True when `installed` is strictly older than `expected`. Nil when
  /// either side is not a parseable version (e.g. a `dev` build).
  public static func isOlder(_ installed: String, than expected: String) -> Bool? {
    compare(installed, expected).map { $0 == .orderedAscending }
  }
}
