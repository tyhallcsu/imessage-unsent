import Foundation

public struct ArchiveHistoryEntry: Codable, Equatable {
  public let id: String
  public let detectedAt: String
  public let handle: String
  public let rowid: Int64
  public let recovered: Bool
  public let text: String?
  public let error: String?
  public let archivePath: String
  public let failureCategory: RecoveryFailureCategory?
  public let compactionState: String?
  /// Message GUID from the manifest. Several archives can share one: a
  /// daemon bug archived each failed event three times, and the GUI collapses
  /// those retries into one History row keyed on this.
  public let guid: String?

  enum CodingKeys: String, CodingKey {
    case id
    case detectedAt = "detected_at"
    case handle
    case rowid
    case recovered
    case text
    case error
    case archivePath = "archive_path"
    case failureCategory = "failure_category"
    case compactionState = "compaction_state"
    case guid
  }

  public init(
    id: String,
    detectedAt: String,
    handle: String,
    rowid: Int64,
    recovered: Bool,
    text: String?,
    error: String?,
    archivePath: String,
    failureCategory: RecoveryFailureCategory? = nil,
    compactionState: String? = nil,
    guid: String? = nil
  ) {
    self.id = id
    self.detectedAt = detectedAt
    self.handle = handle
    self.rowid = rowid
    self.recovered = recovered
    self.text = text
    self.error = error
    self.archivePath = archivePath
    self.failureCategory = failureCategory
    self.compactionState = compactionState
    self.guid = guid
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.id = try c.decode(String.self, forKey: .id)
    self.detectedAt = try c.decode(String.self, forKey: .detectedAt)
    self.handle = try c.decode(String.self, forKey: .handle)
    self.rowid = try c.decode(Int64.self, forKey: .rowid)
    self.recovered = try c.decode(Bool.self, forKey: .recovered)
    self.text = try c.decodeIfPresent(String.self, forKey: .text)
    self.error = try c.decodeIfPresent(String.self, forKey: .error)
    self.archivePath = try c.decode(String.self, forKey: .archivePath)
    self.failureCategory = try c.decodeIfPresent(RecoveryFailureCategory.self, forKey: .failureCategory)
    self.compactionState = try c.decodeIfPresent(String.self, forKey: .compactionState)
    self.guid = try c.decodeIfPresent(String.self, forKey: .guid)
  }
}

public struct ArchiveHistoryReader {
  public let archivesDir: URL
  private let fileManager: FileManager
  private let onSkip: ((String, String) -> Void)?

  public init(
    archivesDir: URL,
    fileManager: FileManager = .default,
    onSkip: ((String, String) -> Void)? = nil
  ) {
    self.archivesDir = archivesDir
    self.fileManager = fileManager
    self.onSkip = onSkip
  }

  public func recent(limit: Int) -> [ArchiveHistoryEntry] {
    guard limit > 0, fileManager.fileExists(atPath: archivesDir.path) else {
      return []
    }

    let contents = (try? fileManager.contentsOfDirectory(
      at: archivesDir,
      includingPropertiesForKeys: [.isDirectoryKey],
      options: [.skipsHiddenFiles]
    )) ?? []

    let candidates = contents
      .filter { url in
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
          && Self.archiveDirectoryNamePattern.firstMatch(
            in: url.lastPathComponent,
            range: NSRange(location: 0, length: url.lastPathComponent.utf16.count)
          ) != nil
      }
      .sorted { $0.lastPathComponent > $1.lastPathComponent }

    var entries: [ArchiveHistoryEntry] = []
    for url in candidates {
      if entries.count >= limit {
        break
      }
      switch parseEntry(at: url) {
      case let .success(entry):
        entries.append(entry)
      case let .failure(reason):
        onSkip?(url.lastPathComponent, reason)
      }
    }
    return entries
  }

  private enum ParseResult {
    case success(ArchiveHistoryEntry)
    case failure(String)
  }

  private func parseEntry(at archiveDir: URL) -> ParseResult {
    let manifestURL = archiveDir.appendingPathComponent("manifest.json", isDirectory: false)
    let recoveryURL = archiveDir.appendingPathComponent("recovery.json", isDirectory: false)

    guard let manifestData = try? Data(contentsOf: manifestURL) else {
      return .failure("manifest.json missing or unreadable")
    }
    let manifest: ArchiveManifest
    do {
      manifest = try JSONDecoder().decode(ArchiveManifest.self, from: manifestData)
    } catch {
      return .failure("manifest.json decode failed: \(error.localizedDescription)")
    }

    var recovered = manifest.recovery?.recovered ?? false
    var text: String?
    var error = manifest.recovery?.error
    var failureCategory = manifest.recovery?.failureCategory

    if let recoveryData = try? Data(contentsOf: recoveryURL) {
      if let payload = try? JSONDecoder().decode(RecoveryFileDTO.self, from: recoveryData) {
        // This site already validated correctly; it is now the shared predicate
        // so the manifest, the compactor and this list cannot drift apart (#172).
        if let decoded = RecoveredText.decode(fromRecoveryJSON: recoveryData) {
          text = decoded
          recovered = true
        }
        if let payloadError = payload.error, !payloadError.isEmpty {
          error = payloadError
        }
        if let raw = payload.recovered?.failureCategory {
          failureCategory = RecoveryFailureCategory(rawValue: raw) ?? .unknown
        }
      }
    }

    if recovered {
      failureCategory = nil
    }

    return .success(
      ArchiveHistoryEntry(
        id: archiveDir.lastPathComponent,
        detectedAt: manifest.detectedAt,
        handle: manifest.handle,
        rowid: manifest.rowid,
        recovered: recovered,
        text: text,
        error: error,
        archivePath: archiveDir.path,
        failureCategory: failureCategory,
        compactionState: manifest.compactionState,
        guid: manifest.guid
      )
    )
  }

  static let archiveDirectoryNamePattern: NSRegularExpression = {
    // swiftlint:disable:next force_try
    try! NSRegularExpression(pattern: "^\\d{4}-\\d{2}-\\d{2}T\\d{6}Z-\\d+$")
  }()
}

// recovery.json is written by scripts/recover.sh, not by ArchivePipeline, so it
// stays a small private mirror — its schema lives in the shell tool.
private struct RecoveryFileDTO: Decodable {
  let recovered: RecoveredFileDTO?
  let error: String?
}

private struct RecoveredFileDTO: Decodable {
  let textB64: String?
  let failureCategory: String?

  enum CodingKeys: String, CodingKey {
    case textB64 = "text_b64"
    case failureCategory = "failure_category"
  }
}
