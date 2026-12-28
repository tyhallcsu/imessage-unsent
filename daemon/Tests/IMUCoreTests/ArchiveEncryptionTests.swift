import CryptoKit
import XCTest
@testable import IMUCore

/// #25 (revised scope) — the envelope, the fail-closed key seam, and staging
/// of compacted successful records. All fixtures are synthetic temp dirs; no
/// keychain is touched.
final class ArchiveEncryptionTests: XCTestCase {
  private struct FixedKey: ArchiveKeyProvider {
    let key: SymmetricKey
    func archiveKey() throws -> SymmetricKey { key }
  }

  private struct LockedKeychain: ArchiveKeyProvider {
    struct Locked: Error {}
    func archiveKey() throws -> SymmetricKey { throw Locked() }
  }

  private var root: URL!
  private let ctx = "20260101T000000Z-synthetic/report.txt"
  private let key = SymmetricKey(size: .bits256)

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("imu-enc-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: root)
  }

  // MARK: - Envelope

  func testRoundTripSmallAndLarge() throws {
    for payload in [Data(), Data("synthetic".utf8), Data((0..<(3 << 20)).map { UInt8($0 & 0xFF) })] {
      let sealed = try ArchiveEnvelope.seal(payload, using: key, context: ctx)
      XCTAssertEqual(sealed.prefix(4), Data("IMU1".utf8))
      XCTAssertEqual(sealed.count, payload.count + ArchiveEnvelope.overhead)
      XCTAssertEqual(try ArchiveEnvelope.open(sealed, using: key, context: ctx), payload)
    }
  }

  func testFreshNoncePerSeal() throws {
    let payload = Data("same input".utf8)
    XCTAssertNotEqual(try ArchiveEnvelope.seal(payload, using: key, context: ctx), try ArchiveEnvelope.seal(payload, using: key, context: ctx))
  }

  func testTamperingAndWrongKeyFailAuthentication() throws {
    let sealed = try ArchiveEnvelope.seal(Data("synthetic payload".utf8), using: key, context: ctx)
    for index in [4, 4 + ArchiveEnvelope.nonceLength, sealed.count - 1] {
      var tampered = sealed
      tampered[index] ^= 0x01
      XCTAssertThrowsError(try ArchiveEnvelope.open(tampered, using: key, context: ctx)) {
        XCTAssertEqual($0 as? ArchiveEncryptionError, .authenticationFailed)
      }
    }
    XCTAssertThrowsError(try ArchiveEnvelope.open(sealed, using: SymmetricKey(size: .bits256), context: ctx)) {
      XCTAssertEqual($0 as? ArchiveEncryptionError, .authenticationFailed)
    }
  }

  func testRejectsNonEnvelopeAndTruncatedInput() {
    XCTAssertFalse(ArchiveEnvelope.isSealed(Data(#"{"schema_version":1}"#.utf8)))
    XCTAssertThrowsError(try ArchiveEnvelope.open(Data("plain".utf8), using: key, context: ctx)) {
      XCTAssertEqual($0 as? ArchiveEncryptionError, .notAnEnvelope)
    }
    XCTAssertThrowsError(try ArchiveEnvelope.open(Data("IMU1short".utf8), using: key, context: ctx)) {
      XCTAssertEqual($0 as? ArchiveEncryptionError, .truncatedEnvelope)
    }
  }

  func testContextBindsCiphertextToItsRecord() throws {
    let payload = Data("synthetic payload".utf8)
    let sealed = try ArchiveEnvelope.seal(payload, using: key, context: "archive-a/report.txt")
    XCTAssertEqual(try ArchiveEnvelope.open(sealed, using: key, context: "archive-a/report.txt"), payload)
    for other in ["archive-b/report.txt", "archive-a/recovery.json", ""] {
      XCTAssertThrowsError(try ArchiveEnvelope.open(sealed, using: key, context: other), other) {
        XCTAssertEqual($0 as? ArchiveEncryptionError, .authenticationFailed)
      }
    }
  }

  func testSwappedStagedFilesFailToOpen() throws {
    let (archives, archive) = try makeArchive(recovery: recoveryJSON("synthetic text"))
    let staging = stagingDir(archive)
    try ArchiveRecordStager.stage(
      archiveDir: archive, stagingDir: staging, archivesDir: archives, keyProvider: FixedKey(key: key)
    )
    let swapped = try Data(contentsOf: staging.appendingPathComponent("report.txt"))
    XCTAssertThrowsError(try ArchiveEnvelope.open(
      swapped, using: key,
      context: ArchiveEnvelope.context(archiveID: archive.lastPathComponent, relativePath: "manifest.json")
    )) {
      XCTAssertEqual($0 as? ArchiveEncryptionError, .authenticationFailed)
    }
  }

  // MARK: - Staging

  private func recoveryJSON(_ text: String) -> Data {
    try! JSONSerialization.data(withJSONObject: [
      "schema_version": 1,
      "recovered": ["text_b64": Data(text.utf8).base64EncodedString()]
    ])
  }

  private func makeArchive(recovery: Data, extra: [String] = []) throws -> (archives: URL, archive: URL) {
    let archives = root.appendingPathComponent("archives", isDirectory: true)
    let archive = archives.appendingPathComponent("20260101T000000Z-synthetic", isDirectory: true)
    try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
    try Data(#"{"compaction_state":"compacted"}"#.utf8).write(to: archive.appendingPathComponent("manifest.json"))
    try recovery.write(to: archive.appendingPathComponent("recovery.json"))
    try Data("synthetic report".utf8).write(to: archive.appendingPathComponent("report.txt"))
    for name in extra {
      try Data("bulk".utf8).write(to: archive.appendingPathComponent(name))
    }
    return (archives, archive)
  }

  private func stagingDir(_ archive: URL) -> URL {
    root.appendingPathComponent("staging", isDirectory: true)
      .appendingPathComponent(archive.lastPathComponent, isDirectory: true)
  }

  func testStagesEveryFileSealedAndLeavesSourceUntouched() throws {
    let (archives, archive) = try makeArchive(recovery: recoveryJSON("synthetic text"))
    let nested = archive.appendingPathComponent("extra", isDirectory: true)
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    try Data("nested".utf8).write(to: nested.appendingPathComponent("note.txt"))
    let staging = stagingDir(archive)

    try ArchiveRecordStager.stage(
      archiveDir: archive, stagingDir: staging, archivesDir: archives, keyProvider: FixedKey(key: key)
    )

    for rel in ["manifest.json", "recovery.json", "report.txt", "extra/note.txt"] {
      let staged = try Data(contentsOf: staging.appendingPathComponent(rel))
      let original = try Data(contentsOf: archive.appendingPathComponent(rel))
      XCTAssertTrue(ArchiveEnvelope.isSealed(staged), rel)
      XCTAssertNil(staged.range(of: original), "\(rel) must not appear in plaintext")
      XCTAssertEqual(try ArchiveEnvelope.open(
        staged, using: key,
        context: ArchiveEnvelope.context(archiveID: archive.lastPathComponent, relativePath: rel)
      ), original, rel)
      let mode = try FileManager.default.attributesOfItem(
        atPath: staging.appendingPathComponent(rel).path
      )[.posixPermissions] as? Int
      XCTAssertEqual(mode, 0o600, rel)
    }
    XCTAssertTrue(FileManager.default.fileExists(atPath: archive.appendingPathComponent("recovery.json").path))
  }

  func testKeyFailureFailsClosedWithNoStage() throws {
    let recovery = recoveryJSON("synthetic text")
    let (archives, archive) = try makeArchive(recovery: recovery)
    let staging = stagingDir(archive)
    XCTAssertThrowsError(try ArchiveRecordStager.stage(
      archiveDir: archive, stagingDir: staging, archivesDir: archives, keyProvider: LockedKeychain()
    )) { error in
      guard case .keyUnavailable = error as? ArchiveEncryptionError else {
        return XCTFail("expected keyUnavailable, got \(error)")
      }
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
    XCTAssertEqual(try Data(contentsOf: archive.appendingPathComponent("recovery.json")), recovery)
  }

  func testRefusesFailedRecords() throws {
    let bad = try JSONSerialization.data(withJSONObject: ["recovered": ["text_b64": "!!!! not base64"]])
    let (archives, archive) = try makeArchive(recovery: bad)
    XCTAssertThrowsError(try ArchiveRecordStager.stage(
      archiveDir: archive, stagingDir: stagingDir(archive), archivesDir: archives, keyProvider: FixedKey(key: key)
    )) { error in
      guard case .notARecoveredRecord = error as? ArchiveEncryptionError else {
        return XCTFail("expected notARecoveredRecord, got \(error)")
      }
    }
  }

  func testRefusesUncompactedArchives() throws {
    for bulk in ["chat.db", "chat.db-wal", "wal-history"] {
      try? FileManager.default.removeItem(at: root.appendingPathComponent("archives"))
      let (archives, archive) = try makeArchive(recovery: recoveryJSON("synthetic text"), extra: [bulk])
      XCTAssertThrowsError(try ArchiveRecordStager.stage(
        archiveDir: archive, stagingDir: stagingDir(archive), archivesDir: archives, keyProvider: FixedKey(key: key)
      )) {
        XCTAssertEqual($0 as? ArchiveEncryptionError, .notCompacted(bulk))
      }
    }
  }

  func testRefusesStagingInsideArchivesOrOverExistingStage() throws {
    let (archives, archive) = try makeArchive(recovery: recoveryJSON("synthetic text"))
    let inside = archives.appendingPathComponent(".stage-\(archive.lastPathComponent)")
    XCTAssertThrowsError(try ArchiveRecordStager.stage(
      archiveDir: archive, stagingDir: inside, archivesDir: archives, keyProvider: FixedKey(key: key)
    )) {
      XCTAssertEqual($0 as? ArchiveEncryptionError, .stagingInsideArchives(inside.path))
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: inside.path))

    let staging = stagingDir(archive)
    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
    XCTAssertThrowsError(try ArchiveRecordStager.stage(
      archiveDir: archive, stagingDir: staging, archivesDir: archives, keyProvider: FixedKey(key: key)
    )) {
      XCTAssertEqual($0 as? ArchiveEncryptionError, .stagingExists(staging.path))
    }
  }

  func testRefusesSymlinksAndRemovesPartialStage() throws {
    let (archives, archive) = try makeArchive(recovery: recoveryJSON("synthetic text"))
    try FileManager.default.createSymbolicLink(
      at: archive.appendingPathComponent("zz-link"),
      withDestinationURL: archive.appendingPathComponent("report.txt")
    )
    let staging = stagingDir(archive)
    XCTAssertThrowsError(try ArchiveRecordStager.stage(
      archiveDir: archive, stagingDir: staging, archivesDir: archives, keyProvider: FixedKey(key: key)
    )) { error in
      guard case .unsupportedEntry = error as? ArchiveEncryptionError else {
        return XCTFail("expected unsupportedEntry, got \(error)")
      }
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path), "a failed stage must not linger")
  }

  func testExistingStageIsRefusedAndLeftUntouched() throws {
    let (archives, archive) = try makeArchive(recovery: recoveryJSON("synthetic text"))
    let staging = stagingDir(archive)
    try ArchiveRecordStager.stage(
      archiveDir: archive, stagingDir: staging, archivesDir: archives, keyProvider: FixedKey(key: key)
    )
    let before = try Data(contentsOf: staging.appendingPathComponent("report.txt"))

    // A second stager on the same staging/<id> must fail and must not remove the first stage.
    XCTAssertThrowsError(try ArchiveRecordStager.stage(
      archiveDir: archive, stagingDir: staging, archivesDir: archives, keyProvider: FixedKey(key: key)
    )) {
      XCTAssertEqual($0 as? ArchiveEncryptionError, .stagingExists(staging.path))
    }
    XCTAssertEqual(try Data(contentsOf: staging.appendingPathComponent("report.txt")), before)
    XCTAssertEqual(
      try FileManager.default.contentsOfDirectory(atPath: staging.path).sorted(),
      ["manifest.json", "recovery.json", "report.txt"]
    )
  }

  func testConcurrentStagersOnlyOneWinsAndWinnerSurvives() throws {
    let (archives, archive) = try makeArchive(recovery: recoveryJSON("synthetic text"))
    let staging = stagingDir(archive)
    let provider = FixedKey(key: key)
    let lock = NSLock()
    var successes = 0
    var exists = 0
    DispatchQueue.concurrentPerform(iterations: 8) { _ in
      do {
        try ArchiveRecordStager.stage(
          archiveDir: archive, stagingDir: staging, archivesDir: archives, keyProvider: provider
        )
        lock.lock(); successes += 1; lock.unlock()
      } catch ArchiveEncryptionError.stagingExists {
        lock.lock(); exists += 1; lock.unlock()
      } catch {
        XCTFail("unexpected error \(error)")
      }
    }
    XCTAssertEqual(successes, 1)
    XCTAssertEqual(exists, 7)
    for rel in ["manifest.json", "recovery.json", "report.txt"] {
      let staged = try Data(contentsOf: staging.appendingPathComponent(rel))
      XCTAssertEqual(
        try ArchiveEnvelope.open(
          staged, using: key,
          context: ArchiveEnvelope.context(archiveID: archive.lastPathComponent, relativePath: rel)
        ),
        try Data(contentsOf: archive.appendingPathComponent(rel))
      )
    }
  }
}
