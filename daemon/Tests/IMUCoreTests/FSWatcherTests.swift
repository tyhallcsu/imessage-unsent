import Foundation
import SQLite3
import XCTest
@testable import IMUCore

final class FSWatcherTests: XCTestCase {
  func testSeparateProcessWriteFiresCallbackWithFileSize() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("imu-fswatcher-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer {
      try? FileManager.default.removeItem(at: directory)
    }

    let walURL = directory.appendingPathComponent("chat.db-wal", isDirectory: false)
    XCTAssertTrue(FileManager.default.createFile(atPath: walURL.path, contents: Data()))

    let callbackFired = expectation(description: "FSEvents callback fires for a WAL write")
    let lock = NSLock()
    var observedSizes: [Int64] = []
    let watcher = FSWatcher(walURL: walURL, coalesceInterval: 0.05) { size in
      lock.withLock {
        observedSizes.append(size)
      }
      if size == 17 {
        callbackFired.fulfill()
      }
    }

    try watcher.start()
    defer {
      watcher.stop()
    }

    try runShellWriter(script: "printf 'synthetic-wal-hit' >> \"$1\"", path: walURL.path)

    wait(for: [callbackFired], timeout: 5)
    lock.withLock {
      XCTAssertTrue(observedSizes.contains(17))
    }
  }

  func testDeleteAndRecreateStillFiresCallback() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("imu-fswatcher-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer {
      try? FileManager.default.removeItem(at: directory)
    }

    let walURL = directory.appendingPathComponent("chat.db-wal", isDirectory: false)
    XCTAssertTrue(FileManager.default.createFile(atPath: walURL.path, contents: Data("old".utf8)))

    let callbackFired = expectation(description: "FSEvents callback fires after recreate")
    let lock = NSLock()
    var observedSizes: [Int64] = []
    let watcher = FSWatcher(walURL: walURL, coalesceInterval: 0.05) { size in
      lock.withLock {
        observedSizes.append(size)
      }
      if size == 7 {
        callbackFired.fulfill()
      }
    }

    try watcher.start()
    defer {
      watcher.stop()
    }

    try runShellWriter(
      script: "rm -f \"$1\"\nsleep 0.1\nprintf 'new-wal' > \"$1\"",
      path: walURL.path
    )

    wait(for: [callbackFired], timeout: 5)
    lock.withLock {
      XCTAssertTrue(observedSizes.contains(7))
    }
  }

  /// Issue #59: FSEvents on `~/Library/Messages` is unreliable for high-
  /// frequency `chat.db-wal` writes. The polling fallback must detect a size
  /// change even when FSEvents never delivers an event for it.
  func testPollingFallbackDetectsSizeChangeWhenFSEventsDisabled() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("imu-fswatcher-poll-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer {
      try? FileManager.default.removeItem(at: directory)
    }

    let walURL = directory.appendingPathComponent("chat.db-wal", isDirectory: false)
    XCTAssertTrue(FileManager.default.createFile(atPath: walURL.path, contents: Data("seed".utf8)))

    let pollFired = expectation(description: "polling fallback observes the size change")
    let lock = NSLock()
    var observedSizes: [Int64] = []
    let watcher = FSWatcher(
      walURL: walURL,
      coalesceInterval: 0.05,
      pollInterval: 0.1,
      enableFSEvents: false,
      enableVnodeWatch: false
    ) { size in
      lock.withLock {
        observedSizes.append(size)
      }
      if size == 15 {
        pollFired.fulfill()
      }
    }

    try watcher.start()
    defer {
      watcher.stop()
    }

    // Write directly via FileHandle. FSEvents and the vnode watch are disabled
    // for this test, so the only path that can detect this change is the 100ms polling timer.
    let handle = try FileHandle(forWritingTo: walURL)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data("-after-seed".utf8))
    try handle.close()

    wait(for: [pollFired], timeout: 3)
    lock.withLock {
      XCTAssertTrue(observedSizes.contains(15))
    }
  }

  /// Both FSEvents and the polling timer share `lastReportedSize` for dedupe.
  /// After a single write, the handler must fire exactly once even though the
  /// poll keeps running.
  func testPollingDoesNotRefireAfterSizeIsReported() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("imu-fswatcher-dedup-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer {
      try? FileManager.default.removeItem(at: directory)
    }

    let walURL = directory.appendingPathComponent("chat.db-wal", isDirectory: false)
    XCTAssertTrue(FileManager.default.createFile(atPath: walURL.path, contents: Data()))

    let lock = NSLock()
    var fireCount = 0
    let watcher = FSWatcher(
      walURL: walURL,
      coalesceInterval: 0.05,
      pollInterval: 0.1,
      enableFSEvents: false,
      enableVnodeWatch: false
    ) { _ in
      lock.withLock {
        fireCount += 1
      }
    }

    try watcher.start()
    defer {
      watcher.stop()
    }

    let handle = try FileHandle(forWritingTo: walURL)
    try handle.write(contentsOf: Data("once".utf8))
    try handle.close()

    // Wait long enough for several poll cycles after the size has stabilised.
    Thread.sleep(forTimeInterval: 0.6)

    lock.withLock {
      XCTAssertEqual(fireCount, 1, "handler must fire exactly once per distinct size")
    }
  }

  /// #111: SQLite overwrites WAL frames in place after a checkpoint, leaving
  /// the file the same size. The polling fallback must detect that via the
  /// change signature (mtime), not size alone. FSEvents and the vnode watch
  /// are disabled so the poll is the only thing that could catch it.
  func testPollingFallbackDetectsSameSizeInPlaceChange() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("imu-fswatcher-inplace-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer {
      try? FileManager.default.removeItem(at: directory)
    }

    let walURL = directory.appendingPathComponent("chat.db-wal", isDirectory: false)
    XCTAssertTrue(FileManager.default.createFile(atPath: walURL.path, contents: Data(repeating: 0x41, count: 8)))

    let fired = expectation(description: "poll detects a same-size in-place change")
    let lock = NSLock()
    var fireCount = 0
    let watcher = FSWatcher(
      walURL: walURL,
      coalesceInterval: 0.05,
      pollInterval: 0.1,
      enableFSEvents: false,
      enableVnodeWatch: false
    ) { size in
      lock.withLock { fireCount += 1 }
      if size == 8 {
        fired.fulfill()
      }
    }

    try watcher.start()
    defer {
      watcher.stop()
    }

    // Same size (8 bytes), different content, in place (same inode), new mtime.
    let handle = try FileHandle(forWritingTo: walURL)
    try handle.seek(toOffset: 0)
    try handle.write(contentsOf: Data(repeating: 0x42, count: 8))
    try handle.close()
    try FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSince1970: 1_900_000_000)],
      ofItemAtPath: walURL.path
    )

    wait(for: [fired], timeout: 3)
    lock.withLock {
      XCTAssertGreaterThanOrEqual(fireCount, 1, "same-size in-place change must fire the poll")
    }
  }

  /// Messages keeps one SQLite connection open for its lifetime, and FSEvents
  /// only reports a content change when the writing fd is closed — so with an
  /// open writer FSEvents reported 0 of 50 WAL writes and every detection
  /// waited for the 1 Hz poll (median ~500 ms). The vnode watch must catch
  /// each open-writer write well inside one poll interval.
  func testOpenWriterWritesAreSeenWellUnderPollInterval() throws {
    let directory = try makeTemporaryDirectory("open-writer")
    defer {
      try? FileManager.default.removeItem(at: directory)
    }
    let writer = try OpenSQLiteWriter(directory: directory)
    defer {
      writer.close()
    }

    let attempts = 10
    let lock = NSLock()
    var sizeBeforeWrite: Int64 = .max
    var startedAt = Date()
    var fired: XCTestExpectation?
    var latenciesMS: [Double] = []
    let watcher = FSWatcher(walURL: writer.walURL, coalesceInterval: 0.05, pollInterval: 1.0) { size in
      let now = Date()
      lock.withLock {
        guard size > sizeBeforeWrite, let expectation = fired else {
          return
        }
        latenciesMS.append(now.timeIntervalSince(startedAt) * 1000)
        fired = nil
        expectation.fulfill()
      }
    }
    try watcher.start()
    defer {
      watcher.stop()
    }

    for attempt in 0..<attempts {
      let expectation = expectation(description: "open-writer write \(attempt) observed")
      lock.withLock {
        sizeBeforeWrite = FSWatcher.fileSize(at: writer.walURL)
        fired = expectation
        startedAt = Date()
      }
      try writer.insert("synthetic-row-\(attempt)")
      wait(for: [expectation], timeout: 3)
      // Land the next write at a different phase of the poll timer.
      Thread.sleep(forTimeInterval: 0.13)
    }

    lock.withLock {
      XCTAssertEqual(latenciesMS.count, attempts, "every open-writer write must be observed")
      guard !latenciesMS.isEmpty else {
        return
      }
      let median = latenciesMS.sorted()[latenciesMS.count / 2]
      let summary = latenciesMS.map { String(format: "%.0f", $0) }.joined(separator: " ")
      print("open-writer write→callback latency ms: \(summary)")
      XCTAssertLessThan(median, 300, "median open-writer latency; samples: \(summary)")
    }
  }

  /// The 1 Hz poll fallback stays: with FSEvents and the vnode watch both
  /// off, an open-writer write must still be caught by the poll alone.
  func testPollStillCatchesOpenWriterWhenFastPathsDisabled() throws {
    let directory = try makeTemporaryDirectory("open-writer-poll")
    defer {
      try? FileManager.default.removeItem(at: directory)
    }
    let writer = try OpenSQLiteWriter(directory: directory)
    defer {
      writer.close()
    }

    let initialSize = FSWatcher.fileSize(at: writer.walURL)
    let fired = expectation(description: "poll observes the open-writer write")
    fired.assertForOverFulfill = false
    let watcher = FSWatcher(
      walURL: writer.walURL,
      coalesceInterval: 0.05,
      pollInterval: 0.2,
      enableFSEvents: false,
      enableVnodeWatch: false
    ) { size in
      if size > initialSize {
        fired.fulfill()
      }
    }
    try watcher.start()
    defer {
      watcher.stop()
    }
    XCTAssertNil(watcher.armedVnodeInode)

    try writer.insert("synthetic-row-poll")
    wait(for: [fired], timeout: 3)
  }

  /// SQLite or Messages may replace the WAL (rename over / delete+recreate).
  /// The vnode fd then points at the dead file; the watch must re-arm on the
  /// new inode by itself (poll disabled here) and keep reporting writes.
  func testVnodeWatchReArmsAfterWALIsReplaced() throws {
    let directory = try makeTemporaryDirectory("rearm")
    defer {
      try? FileManager.default.removeItem(at: directory)
    }
    let walURL = directory.appendingPathComponent("chat.db-wal", isDirectory: false)
    XCTAssertTrue(FileManager.default.createFile(atPath: walURL.path, contents: Data("old".utf8)))

    let fired = expectation(description: "write to the replacement WAL observed")
    fired.assertForOverFulfill = false
    let watcher = FSWatcher(
      walURL: walURL,
      coalesceInterval: 0.05,
      pollInterval: 0,
      enableFSEvents: false
    ) { size in
      if size == 22 {
        fired.fulfill()
      }
    }
    try watcher.start()
    defer {
      watcher.stop()
    }
    let originalInode = WALChangeSignature.read(at: walURL).inode
    XCTAssertEqual(watcher.armedVnodeInode, originalInode)

    let replacementURL = directory.appendingPathComponent("replacement", isDirectory: false)
    XCTAssertTrue(FileManager.default.createFile(atPath: replacementURL.path, contents: Data("new-wal".utf8)))
    XCTAssertEqual(rename(replacementURL.path, walURL.path), 0)
    let replacementInode = WALChangeSignature.read(at: walURL).inode
    XCTAssertNotEqual(replacementInode, originalInode)

    let deadline = Date().addingTimeInterval(2)
    while watcher.armedVnodeInode != replacementInode, Date() < deadline {
      Thread.sleep(forTimeInterval: 0.01)
    }
    XCTAssertEqual(watcher.armedVnodeInode, replacementInode, "vnode watch must re-arm on the new WAL")

    let handle = try FileHandle(forWritingTo: walURL)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data("-synthetic-tail".utf8))
    wait(for: [fired], timeout: 3)
    try handle.close()
  }

  /// A checkpoint can truncate the WAL through the writer's open fd. The
  /// vnode watch (poll disabled) must report the shrink.
  func testVnodeWatchReportsTruncationThroughOpenFD() throws {
    let directory = try makeTemporaryDirectory("truncate")
    defer {
      try? FileManager.default.removeItem(at: directory)
    }
    let walURL = directory.appendingPathComponent("chat.db-wal", isDirectory: false)
    XCTAssertTrue(FileManager.default.createFile(atPath: walURL.path, contents: Data(repeating: 0x41, count: 64)))
    let handle = try FileHandle(forWritingTo: walURL)
    defer {
      try? handle.close()
    }

    let fired = expectation(description: "truncation observed")
    fired.assertForOverFulfill = false
    let watcher = FSWatcher(
      walURL: walURL,
      coalesceInterval: 0.05,
      pollInterval: 0,
      enableFSEvents: false
    ) { size in
      if size == 0 {
        fired.fulfill()
      }
    }
    try watcher.start()
    defer {
      watcher.stop()
    }

    try handle.truncate(atOffset: 0)
    wait(for: [fired], timeout: 3)
  }

  private func makeTemporaryDirectory(_ label: String) throws -> URL {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("imu-fswatcher-\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
  }

  private func runShellWriter(script: String, path: String) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", script, "writer", path]
    try process.run()
    process.waitUntilExit()
    XCTAssertEqual(process.terminationStatus, 0)
  }
}

/// One long-lived WAL-mode connection to a synthetic database, writing the
/// way Messages does: the WAL fd stays open across every insert.
private final class OpenSQLiteWriter {
  let walURL: URL
  private var database: OpaquePointer?

  init(directory: URL) throws {
    let databaseURL = directory.appendingPathComponent("chat.db", isDirectory: false)
    walURL = directory.appendingPathComponent("chat.db-wal", isDirectory: false)
    guard sqlite3_open(databaseURL.path, &database) == SQLITE_OK else {
      throw OpenSQLiteWriterError.failed("open")
    }
    try exec("""
    PRAGMA journal_mode=WAL;
    PRAGMA wal_autocheckpoint=0;
    CREATE TABLE synthetic (id INTEGER PRIMARY KEY, body TEXT);
    INSERT INTO synthetic (body) VALUES ('synthetic-seed');
    """)
  }

  func insert(_ body: String) throws {
    try exec("INSERT INTO synthetic (body) VALUES ('\(body)');")
  }

  func close() {
    sqlite3_close(database)
    database = nil
  }

  private func exec(_ sql: String) throws {
    var error: UnsafeMutablePointer<CChar>?
    guard sqlite3_exec(database, sql, nil, nil, &error) == SQLITE_OK else {
      let message = error.map { String(cString: $0) } ?? "exec failed"
      sqlite3_free(error)
      throw OpenSQLiteWriterError.failed(message)
    }
  }
}

private enum OpenSQLiteWriterError: Error {
  case failed(String)
}
