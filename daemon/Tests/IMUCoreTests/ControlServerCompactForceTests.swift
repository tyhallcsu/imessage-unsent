import Darwin
import Foundation
import XCTest
@testable import IMUCore

/// The `compact` op's optional `force` flag: an archive that recovered nothing
/// is refused by default (#172) and only reclaimed when the client spells
/// `"force": true` explicitly.
final class ControlServerCompactForceTests: XCTestCase {
  private var workDir: URL!
  private var archivesDir: URL!
  private var socketPath: URL!
  private var server: ControlServer!

  private let failedId = "2026-04-30T130000Z-202"

  override func setUpWithError() throws {
    signal(SIGPIPE, SIG_IGN)
    workDir = URL(
      fileURLWithPath: "/private/tmp/imu-cf-\(UUID().uuidString.prefix(8))",
      isDirectory: true
    )
    archivesDir = workDir.appendingPathComponent("archives", isDirectory: true)
    try FileManager.default.createDirectory(at: archivesDir, withIntermediateDirectories: true)
    try writeFailedArchive(name: failedId, rowid: 202)

    socketPath = workDir.appendingPathComponent("daemon.sock", isDirectory: false)
    server = ControlServer(
      socketPath: socketPath,
      statusBoard: DaemonStatusBoard(now: Date(timeIntervalSince1970: 1_800_000_000)),
      historyReader: ArchiveHistoryReader(archivesDir: archivesDir),
      version: "test-0.1",
      dataDir: workDir,
      notificationsShow: true
    )
    try server.start()
  }

  override func tearDown() {
    server?.stop()
    if let workDir {
      try? FileManager.default.removeItem(at: workDir)
    }
    server = nil
    workDir = nil
    archivesDir = nil
    socketPath = nil
  }

  private var snapshotURL: URL {
    archivesDir
      .appendingPathComponent(failedId, isDirectory: true)
      .appendingPathComponent("chat.db", isDirectory: false)
  }

  func testCompactWithoutForceRefusesArchiveWithNoRecoveredText() throws {
    let response = try roundTrip(#"{"op":"compact","id":"\#(failedId)"}"#)
    XCTAssertEqual(response["ok"] as? Bool, false)
    let error = try XCTUnwrap(response["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, "no_recovered_text")
    XCTAssertTrue(FileManager.default.fileExists(atPath: snapshotURL.path))
  }

  func testCompactWithForceFalseStillRefuses() throws {
    let response = try roundTrip(#"{"op":"compact","id":"\#(failedId)","force":false}"#)
    XCTAssertEqual(response["ok"] as? Bool, false)
    let error = try XCTUnwrap(response["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, "no_recovered_text")
    XCTAssertTrue(FileManager.default.fileExists(atPath: snapshotURL.path))
  }

  func testCompactWithForceTrueReclaimsArchiveWithNoRecoveredText() throws {
    let response = try roundTrip(#"{"op":"compact","id":"\#(failedId)","force":true}"#)
    XCTAssertEqual(response["ok"] as? Bool, true)
    XCTAssertEqual(response["compacted"] as? String, failedId)
    XCTAssertEqual(response["bytes_reclaimed"] as? Int, 4096)
    XCTAssertFalse(FileManager.default.fileExists(atPath: snapshotURL.path))
    let manifestURL = archivesDir
      .appendingPathComponent(failedId, isDirectory: true)
      .appendingPathComponent("manifest.json", isDirectory: false)
    XCTAssertTrue(FileManager.default.fileExists(atPath: manifestURL.path), "manifest is preserved")
  }

  func testCompactRejectsNonBooleanForce() throws {
    for raw in ["1", #""yes""#, "0"] {
      let response = try roundTrip(#"{"op":"compact","id":"\#(failedId)","force":\#(raw)}"#)
      XCTAssertEqual(response["ok"] as? Bool, false, "force=\(raw)")
      let error = try XCTUnwrap(response["error"] as? [String: Any])
      XCTAssertEqual(error["code"] as? String, "bad_request", "force=\(raw)")
    }
    XCTAssertTrue(FileManager.default.fileExists(atPath: snapshotURL.path))
  }

  func testRecentCarriesGuidAndFailureCategory() throws {
    let response = try roundTrip(#"{"op":"recent","limit":5}"#)
    let recoveries = try XCTUnwrap(response["recoveries"] as? [[String: Any]])
    let entry = try XCTUnwrap(recoveries.first)
    XCTAssertEqual(entry["guid"] as? String, "guid-202")
    XCTAssertEqual(entry["failure_category"] as? String, "wal_checkpointed")
    XCTAssertEqual(entry["recovered"] as? Bool, false)
  }

  // MARK: - Helpers

  private func writeFailedArchive(name: String, rowid: Int64) throws {
    let archive = archivesDir.appendingPathComponent(name, isDirectory: true)
    try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
    let manifest: [String: Any] = [
      "detected_at": "2026-04-30T13:00:00.000Z",
      "rowid": rowid,
      "guid": "guid-\(rowid)",
      "handle": "+15550002000",
      "edited_at": 0,
      "snapshot_started_at": "2026-04-30T13:00:00.000Z",
      "snapshot_finished_at": "2026-04-30T13:00:00.500Z",
      "snap_files": [String: Any](),
      "recovery": [
        "started_at": "2026-04-30T13:00:00.000Z",
        "finished_at": "2026-04-30T13:00:01.000Z",
        "exit_code": 0,
        "recovered": false,
        "error": NSNull()
      ]
    ]
    try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted])
      .write(to: archive.appendingPathComponent("manifest.json", isDirectory: false))
    let recovery: [String: Any] = [
      "schema_version": 1,
      "recovered": ["failure_category": "wal_checkpointed"],
      "error": NSNull()
    ]
    try JSONSerialization.data(withJSONObject: recovery, options: [.prettyPrinted])
      .write(to: archive.appendingPathComponent("recovery.json", isDirectory: false))
    try Data(repeating: 0, count: 4096)
      .write(to: archive.appendingPathComponent("chat.db", isDirectory: false))
  }

  private func roundTrip(_ request: String) throws -> [String: Any] {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    XCTAssertGreaterThanOrEqual(fd, 0)
    defer { Darwin.close(fd) }
    var tv = timeval(tv_sec: 2, tv_usec: 0)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var noSigPipe: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(socketPath.path.utf8CString)
    withUnsafeMutableBytes(of: &addr.sun_path) { rawBuffer in
      let buffer = rawBuffer.bindMemory(to: CChar.self)
      for index in pathBytes.indices {
        buffer[index] = pathBytes[index]
      }
    }
    let connected = withUnsafePointer(to: &addr) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    XCTAssertEqual(connected, 0, "connect to test socket")

    let payload = Data((request + "\n").utf8)
    _ = payload.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, payload.count, 0) }
    var buffer = Data()
    var byte: UInt8 = 0
    while buffer.count < 65_536 {
      let n = Darwin.recv(fd, &byte, 1, 0)
      if n <= 0 || byte == 0x0A { break }
      buffer.append(byte)
    }
    return try XCTUnwrap(JSONSerialization.jsonObject(with: buffer) as? [String: Any])
  }
}
