import CryptoKit
import Foundation

/// Building blocks for encrypted compacted recovery records (#25, revised scope).
///
/// Deliberately not wired into `ArchivePipeline` yet: the keychain backend
/// (bundled daemon + data-protection keychain, or file-based login keychain
/// with ACLs) is an open decision, and every production key read goes through
/// `ArchiveKeyProvider` so that choice lands in one place.
///
/// What this file does provide:
/// - the `IMU1` envelope: 4-byte magic + 12-byte nonce + ciphertext + 16-byte tag.
///   The record identity (`archiveID + "/" + relativePath`) is bound in as
///   AES-GCM authenticated data (not stored in the envelope), so a sealed file
///   moved or swapped onto another record fails to open. The byte layout is
///   unchanged; the AAD is a new requirement of the format, which has never
///   shipped wired in.
/// - fail-closed key handling: a key-fetch failure is an error, never a new key
///   and never a plaintext fallback
/// - staging of a compacted, successfully-recovered archive into a sibling
///   `staging/<id>` directory, decrypt-verified before it is reported done

public enum ArchiveEncryptionError: Error, Equatable, LocalizedError {
  /// The key provider failed (locked keychain, missing item, denied ACL...).
  /// Callers must keep the plaintext record where it is and retry later.
  case keyUnavailable(String)
  case notAnEnvelope
  case truncatedEnvelope
  case authenticationFailed
  case notARecoveredRecord(String)
  case notCompacted(String)
  case stagingInsideArchives(String)
  case stagingExists(String)
  case unsupportedEntry(String)
  case verificationFailed(String)

  public var errorDescription: String? {
    switch self {
    case let .keyUnavailable(reason):
      return "archive key unavailable (failing closed, record left untouched): \(reason)"
    case .notAnEnvelope:
      return "data does not start with the IMU1 magic"
    case .truncatedEnvelope:
      return "IMU1 envelope is shorter than magic + nonce + tag"
    case .authenticationFailed:
      return "IMU1 envelope failed authentication (wrong key or tampered data)"
    case let .notARecoveredRecord(path):
      return "\(path) holds no decodable recovered text; only successful records are encrypted"
    case let .notCompacted(name):
      return "\(name) is still present; compact the archive before encrypting it"
    case let .stagingInsideArchives(path):
      return "staging directory \(path) is inside archives/, where pruning would treat it as an archive"
    case let .stagingExists(path):
      return "staging directory \(path) already exists; quarantine it before restaging"
    case let .unsupportedEntry(path):
      return "\(path) is not a regular file or directory"
    case let .verificationFailed(path):
      return "staged copy of \(path) did not decrypt back to the original bytes"
    }
  }
}

/// The single seam for obtaining the archive key.
///
/// Implementations must throw on any failure (including
/// `errSecInteractionNotAllowed`) and must never generate a replacement key
/// for an existing one they could not read: a regenerated key makes every
/// record sealed under the old key unreadable.
public protocol ArchiveKeyProvider {
  func archiveKey() throws -> SymmetricKey
}

public enum ArchiveEnvelope {
  public static let magic = Data("IMU1".utf8)
  public static let nonceLength = 12
  public static let tagLength = 16
  public static let overhead = 4 + nonceLength + tagLength

  public static func isSealed(_ data: Data) -> Bool {
    data.count >= magic.count && data.prefix(magic.count) == magic
  }

  /// Authenticated-data string that binds a sealed file to its record.
  public static func context(archiveID: String, relativePath: String) -> String {
    archiveID + "/" + relativePath
  }

  /// `context` is authenticated but not stored; `open` must be given the same string.
  public static func seal(_ plaintext: Data, using key: SymmetricKey, context: String) throws -> Data {
    let box = try AES.GCM.seal(plaintext, using: key, authenticating: Data(context.utf8))
    var out = Data(capacity: overhead + plaintext.count)
    out.append(magic)
    out.append(contentsOf: box.nonce)
    out.append(box.ciphertext)
    out.append(box.tag)
    return out
  }

  public static func open(_ envelope: Data, using key: SymmetricKey, context: String) throws -> Data {
    guard isSealed(envelope) else {
      throw ArchiveEncryptionError.notAnEnvelope
    }
    guard envelope.count >= overhead else {
      throw ArchiveEncryptionError.truncatedEnvelope
    }
    let bytes = Data(envelope)
    let nonceStart = magic.count
    let cipherStart = nonceStart + nonceLength
    let tagStart = bytes.count - tagLength
    do {
      let box = try AES.GCM.SealedBox(
        nonce: AES.GCM.Nonce(data: bytes[nonceStart..<cipherStart]),
        ciphertext: bytes[cipherStart..<tagStart],
        tag: bytes[tagStart...]
      )
      return try AES.GCM.open(box, using: key, authenticating: Data(context.utf8))
    } catch {
      throw ArchiveEncryptionError.authenticationFailed
    }
  }
}

public enum ArchiveRecordStager {
  /// Bulk that a compacted record must no longer contain. Encrypting it would
  /// defeat clonefile(2) for no threat-model gain (#25).
  public static let bulkNames: Set<String> = [
    "chat.db", "chat.db-wal", "chat.db-shm", "wal-history"
  ]

  /// Seal every file of a compacted, successfully-recovered archive into
  /// `stagingDir`, then decrypt every staged file and compare it with the
  /// source. The source is never modified. On any failure the partial stage
  /// is removed and the error is rethrown.
  ///
  /// The key is fetched once, before anything is written, so a locked or
  /// missing key leaves no partial stage behind.
  public static func stage(
    archiveDir: URL,
    stagingDir: URL,
    archivesDir: URL,
    keyProvider: ArchiveKeyProvider,
    fileManager: FileManager = .default
  ) throws {
    let stagingPath = stagingDir.standardizedFileURL.resolvingSymlinksInPath().path
    let archivesPath = archivesDir.standardizedFileURL.resolvingSymlinksInPath().path
    if stagingPath == archivesPath || stagingPath.hasPrefix(archivesPath + "/") {
      throw ArchiveEncryptionError.stagingInsideArchives(stagingDir.path)
    }

    let recoveryURL = archiveDir.appendingPathComponent("recovery.json", isDirectory: false)
    guard let recoveryData = try? Data(contentsOf: recoveryURL),
          RecoveredText.isPresent(inRecoveryJSON: recoveryData) else {
      throw ArchiveEncryptionError.notARecoveredRecord(recoveryURL.path)
    }
    let topLevel = try fileManager.contentsOfDirectory(atPath: archiveDir.path)
    if let bulk = topLevel.sorted().first(where: { bulkNames.contains($0) }) {
      throw ArchiveEncryptionError.notCompacted(bulk)
    }

    let key: SymmetricKey
    do {
      key = try keyProvider.archiveKey()
    } catch {
      throw ArchiveEncryptionError.keyUnavailable(String(describing: error))
    }

    // Create the leaf atomically: mkdir(2) fails with EEXIST if another stager
    // (or a quarantined stage) already owns it, so an existing dir is an error
    // and only a dir this call created is ever removed on failure.
    try fileManager.createDirectory(
      at: stagingDir.deletingLastPathComponent(), withIntermediateDirectories: true
    )
    if mkdir(stagingDir.path, 0o700) != 0 {
      if errno == EEXIST {
        throw ArchiveEncryptionError.stagingExists(stagingDir.path)
      }
      throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: stagingDir.path])
    }

    let archiveID = archiveDir.lastPathComponent
    do {
      try sealTree(from: archiveDir, to: stagingDir, archiveID: archiveID, relativePrefix: "", key: key, fileManager: fileManager)
      try verifyTree(source: archiveDir, staged: stagingDir, archiveID: archiveID, relativePrefix: "", key: key, fileManager: fileManager)
    } catch {
      try? fileManager.removeItem(at: stagingDir)
      throw error
    }
  }

  private static func sealTree(
    from source: URL,
    to dest: URL,
    archiveID: String,
    relativePrefix: String,
    key: SymmetricKey,
    fileManager: FileManager
  ) throws {
    for name in try fileManager.contentsOfDirectory(atPath: source.path).sorted() {
      let src = source.appendingPathComponent(name)
      let dst = dest.appendingPathComponent(name)
      let rel = relativePrefix + name
      let values = try src.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
      if values.isSymbolicLink == true {
        throw ArchiveEncryptionError.unsupportedEntry(src.path)
      } else if values.isDirectory == true {
        try fileManager.createDirectory(at: dst, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try sealTree(from: src, to: dst, archiveID: archiveID, relativePrefix: rel + "/", key: key, fileManager: fileManager)
      } else if values.isRegularFile == true {
        let sealed = try ArchiveEnvelope.seal(
          Data(contentsOf: src),
          using: key,
          context: ArchiveEnvelope.context(archiveID: archiveID, relativePath: rel)
        )
        guard fileManager.createFile(atPath: dst.path, contents: sealed, attributes: [.posixPermissions: 0o600]) else {
          throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: dst.path])
        }
      } else {
        throw ArchiveEncryptionError.unsupportedEntry(src.path)
      }
    }
  }

  private static func verifyTree(
    source: URL,
    staged: URL,
    archiveID: String,
    relativePrefix: String,
    key: SymmetricKey,
    fileManager: FileManager
  ) throws {
    let sourceNames = try fileManager.contentsOfDirectory(atPath: source.path).sorted()
    let stagedNames = try fileManager.contentsOfDirectory(atPath: staged.path).sorted()
    guard sourceNames == stagedNames else {
      throw ArchiveEncryptionError.verificationFailed(source.path)
    }
    for name in sourceNames {
      let src = source.appendingPathComponent(name)
      let dst = staged.appendingPathComponent(name)
      let rel = relativePrefix + name
      var isDir: ObjCBool = false
      fileManager.fileExists(atPath: src.path, isDirectory: &isDir)
      if isDir.boolValue {
        try verifyTree(source: src, staged: dst, archiveID: archiveID, relativePrefix: rel + "/", key: key, fileManager: fileManager)
        continue
      }
      let opened = try? ArchiveEnvelope.open(
        Data(contentsOf: dst),
        using: key,
        context: ArchiveEnvelope.context(archiveID: archiveID, relativePath: rel)
      )
      guard let opened, opened == (try Data(contentsOf: src)) else {
        throw ArchiveEncryptionError.verificationFailed(src.path)
      }
    }
  }
}
