import Foundation
import XCTest
@testable import IMUMenuBarCore

final class DiskUsageTests: XCTestCase {
  private var root: URL!

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("imu-diskusage-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: root)
  }

  private func allocated(_ url: URL) throws -> Int64 {
    let values = try url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
    return Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
  }

  // MARK: Allocated size

  func testAllocatedSize_sumsAllocatedBytesNotLogicalSize() throws {
    let archive = root.appendingPathComponent("archive-1", isDirectory: true)
    try FileManager.default.createDirectory(
      at: archive.appendingPathComponent("nested", isDirectory: true),
      withIntermediateDirectories: true
    )
    let dense = archive.appendingPathComponent("dense.bin")
    try Data(repeating: 0xAB, count: 200_000).write(to: dense)
    let small = archive.appendingPathComponent("nested/small.txt")
    try Data("x".utf8).write(to: small)

    // A sparse file: 64 MB logical, almost nothing allocated. Logical-size
    // summing would report ~64 MB here.
    let sparse = archive.appendingPathComponent("sparse.bin")
    FileManager.default.createFile(atPath: sparse.path, contents: nil)
    let handle = try FileHandle(forWritingTo: sparse)
    try handle.truncate(atOffset: 64 * 1_048_576)
    try handle.close()

    let totals = DiskUsage.allocatedSize(of: archive)
    let expected = try allocated(dense) + allocated(small) + allocated(sparse)
    XCTAssertEqual(totals.fileCount, 3, "directories must not be counted as files")
    XCTAssertEqual(totals.bytes, expected)
    XCTAssertLessThan(totals.bytes, 64 * 1_048_576, "sparse file must not count its logical size")
    XCTAssertGreaterThanOrEqual(totals.bytes, 200_000)
  }

  func testAllocatedSize_missingDir_isZero() {
    let totals = DiskUsage.allocatedSize(of: root.appendingPathComponent("nope", isDirectory: true))
    XCTAssertEqual(totals, DiskUsage.Totals(bytes: 0, fileCount: 0))
  }

  func testArchiveStatsProvider_reportsAllocatedSize() throws {
    let archive = root.appendingPathComponent("a1", isDirectory: true)
    try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
    let sparse = archive.appendingPathComponent("chat.db")
    FileManager.default.createFile(atPath: sparse.path, contents: nil)
    let handle = try FileHandle(forWritingTo: sparse)
    try handle.truncate(atOffset: 32 * 1_048_576)
    try handle.close()

    let provider = ArchiveStatsProvider(archivesDir: root)
    let stats = try XCTUnwrap(provider.stats(forArchiveId: "a1"))
    XCTAssertEqual(stats.fileCount, 1)
    XCTAssertEqual(stats.bytes, try allocated(sparse))
    XCTAssertLessThan(stats.bytes, 32 * 1_048_576)
    XCTAssertEqual(provider.aggregate(forArchiveIds: ["a1", "missing"]).bytes, stats.bytes)
  }

  // MARK: Storage probe

  func testDefaultStorageProbe_nilForMissingDir_andBytesForExisting() throws {
    let probe = DefaultStorageProbe()
    XCTAssertNil(probe.allocatedBytes(of: root.appendingPathComponent("missing", isDirectory: true)))
    try Data(repeating: 1, count: 10_000).write(to: root.appendingPathComponent("f"))
    XCTAssertGreaterThanOrEqual(probe.allocatedBytes(of: root) ?? 0, 10_000)
  }

  func testAvailableCapacity_resolvesNotYetCreatedDirToItsVolume() {
    let missing = root.appendingPathComponent("a/b/archives", isDirectory: true)
    let free = DiskUsage.availableCapacity(forVolumeOf: missing)
    XCTAssertNotNil(free)
    XCTAssertGreaterThan(free ?? 0, 0)
  }

  // MARK: Version comparison

  func testVersionParse() {
    XCTAssertEqual(DaemonVersion.parse("0.6.2"), [0, 6, 2])
    XCTAssertEqual(DaemonVersion.parse("v1.2.3-rc1"), [1, 2, 3])
    XCTAssertEqual(DaemonVersion.parse(" 0.7 \n"), [0, 7])
    XCTAssertNil(DaemonVersion.parse("dev"))
    XCTAssertNil(DaemonVersion.parse(""))
    XCTAssertNil(DaemonVersion.parse("0..1"))
  }

  func testVersionIsOlder() {
    XCTAssertEqual(DaemonVersion.isOlder("0.5.0", than: "0.6.2"), true)
    XCTAssertEqual(DaemonVersion.isOlder("0.6.1", than: "0.6.2"), true)
    XCTAssertEqual(DaemonVersion.isOlder("0.6", than: "0.6.2"), true)
    XCTAssertEqual(DaemonVersion.isOlder("0.6.2", than: "0.6.2"), false)
    XCTAssertEqual(DaemonVersion.isOlder("0.6.2-rc1", than: "0.6.2"), false)
    XCTAssertEqual(DaemonVersion.isOlder("0.10.0", than: "0.9.9"), false)
    XCTAssertEqual(DaemonVersion.isOlder("1.0.0", than: "0.6.2"), false)
    XCTAssertNil(DaemonVersion.isOlder("dev", than: "0.6.2"))
  }

  // MARK: Version probe (real process, fake binaries)

  private func writeScript(_ name: String, _ body: String) throws -> URL {
    let url = root.appendingPathComponent(name)
    try Data(body.utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url
  }

  func testVersionProbe_runsStrictArgvBinary() throws {
    // The marker comment stands in for the usage string compiled into every
    // post-#141 imu-watcher.
    let bin = try writeScript("imu-watcher", """
      #!/bin/sh
      # usage: imu-watcher [--version | --help | --self-test]
      [ "$1" = "--version" ] && echo 0.6.2 && exit 0
      exit 2
      """)
    XCTAssertEqual(DefaultDaemonVersionProbe().installedVersion(binary: bin), .version("0.6.2"))
  }

  func testVersionProbe_neverExecutesPreStrictArgvBinary() throws {
    let sentinel = root.appendingPathComponent("executed")
    let bin = try writeScript("old-watcher", """
      #!/bin/sh
      touch '\(sentinel.path)'
      echo 0.1.0
      """)
    XCTAssertEqual(DefaultDaemonVersionProbe().installedVersion(binary: bin), .predatesVersionFlag)
    XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel.path),
                   "an old binary would start a second daemon — it must not be run")
  }

  func testVersionProbe_timesOut() throws {
    let bin = try writeScript("hang", """
      #!/bin/sh
      # usage: imu-watcher [--version | --help | --self-test]
      exec sleep 30
      """)
    let start = Date()
    let result = DefaultDaemonVersionProbe(timeout: 0.5).installedVersion(binary: bin)
    guard case .unavailable = result else {
      return XCTFail("expected .unavailable, got \(result)")
    }
    XCTAssertLessThan(Date().timeIntervalSince(start), 10)
  }

  func testVersionProbe_junkOutput_isUnavailable() throws {
    let bin = try writeScript("junk", """
      #!/bin/sh
      # usage: imu-watcher [--version | --help | --self-test]
      echo hello
      """)
    guard case .unavailable = DefaultDaemonVersionProbe().installedVersion(binary: bin) else {
      return XCTFail("junk output must not parse as a version")
    }
  }
}
