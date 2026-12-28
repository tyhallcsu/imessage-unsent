import Darwin
import Foundation

public protocol DaemonPinging {
  func ping() -> Bool
}

public protocol DaemonControlClienting: DaemonPinging {
  func status() -> DaemonStatusInfo?
  func recent(limit: Int) -> [ArchiveHistoryEntryDTO]
  func delete(id: String) -> Bool
  /// `force: true` also reclaims archives that recovered no text — the daemon
  /// refuses those otherwise (#172). Only send it after explicit user consent.
  func compact(id: String, force: Bool) -> CompactResult
  /// Re-run recover.sh on an existing archive's own files. Blocks for as long
  /// as the run takes (up to the daemon's recovery timeout); call it off the
  /// main thread.
  func rerun(id: String) -> RerunResult
}

public extension DaemonControlClienting {
  func compact(id: String) -> CompactResult {
    compact(id: id, force: false)
  }

  func rerun(id _: String) -> RerunResult {
    RerunResult(ok: false, errorCode: "unsupported", errorMessage: "re-run is not supported")
  }
}

/// Outcome of the daemon's `rerun` op. `ok` means recover.sh ran; whether it
/// found anything is `recovered`. `text` is only ever text the daemon could
/// decode (#172).
public struct RerunResult: Equatable {
  public let ok: Bool
  public let recovered: Bool
  public let text: String?
  public let failureCategory: RecoveryFailureCategory?
  /// Daemon error code (`busy`, `not_found`, `no_evidence`, ...) when `ok` is false.
  public let errorCode: String?
  public let errorMessage: String?

  public init(
    ok: Bool,
    recovered: Bool = false,
    text: String? = nil,
    failureCategory: RecoveryFailureCategory? = nil,
    errorCode: String? = nil,
    errorMessage: String? = nil
  ) {
    self.ok = ok
    self.recovered = recovered
    self.text = text
    self.failureCategory = failureCategory
    self.errorCode = errorCode
    self.errorMessage = errorMessage
  }
}

public struct CompactResult: Equatable {
  public let ok: Bool
  public let bytesReclaimed: Int64
  public let errorMessage: String?

  public init(ok: Bool, bytesReclaimed: Int64 = 0, errorMessage: String? = nil) {
    self.ok = ok
    self.bytesReclaimed = bytesReclaimed
    self.errorMessage = errorMessage
  }
}

public protocol ArchiveDeleting {
  func deleteArchive(id: String) -> Bool
}

public final class DaemonControlClient: DaemonControlClienting {
  public let socketURL: URL
  private let timeoutSeconds: Int
  /// `rerun` waits for a whole recover.sh run: the daemon's 120 s timeout plus
  /// its SIGTERM/SIGKILL grace, with headroom.
  private let rerunTimeoutSeconds: Int

  public init(
    socketURL: URL = defaultDaemonSocketURL(),
    timeoutSeconds: Int = 1,
    rerunTimeoutSeconds: Int = 150
  ) {
    self.socketURL = socketURL
    self.timeoutSeconds = timeoutSeconds
    self.rerunTimeoutSeconds = rerunTimeoutSeconds
  }

  public func ping() -> Bool {
    guard let response = sendRequest(["op": "ping"]) else {
      return false
    }
    return (response["ok"] as? Bool) == true
  }

  public func status() -> DaemonStatusInfo? {
    guard let response = sendRequest(["op": "status"]),
          (response["ok"] as? Bool) == true,
          let statusObject = response["status"] as? [String: Any] else {
      return nil
    }
    guard let data = try? JSONSerialization.data(withJSONObject: statusObject) else {
      return nil
    }
    return try? JSONDecoder().decode(DaemonStatusInfo.self, from: data)
  }

  public func recent(limit: Int) -> [ArchiveHistoryEntryDTO] {
    let payload: [String: Any] = ["op": "recent", "limit": max(1, min(50, limit))]
    guard let response = sendRequest(payload),
          (response["ok"] as? Bool) == true,
          let recoveries = response["recoveries"] as? [[String: Any]] else {
      return []
    }
    return recoveries.compactMap { entry in
      guard let data = try? JSONSerialization.data(withJSONObject: entry) else {
        return nil
      }
      return try? JSONDecoder().decode(ArchiveHistoryEntryDTO.self, from: data)
    }
  }

  public func delete(id: String) -> Bool {
    guard !id.isEmpty else { return false }
    let payload: [String: Any] = ["op": "delete", "id": id]
    guard let response = sendRequest(payload) else { return false }
    return (response["ok"] as? Bool) == true
  }

  public func compact(id: String, force: Bool = false) -> CompactResult {
    guard !id.isEmpty else { return CompactResult(ok: false, errorMessage: "empty id") }
    var payload: [String: Any] = ["op": "compact", "id": id]
    // Omitted rather than sent as false so an older daemon sees the exact
    // request it always did.
    if force {
      payload["force"] = true
    }
    guard let response = sendRequest(payload) else {
      return CompactResult(ok: false, errorMessage: "no response from daemon")
    }
    if (response["ok"] as? Bool) == true {
      let bytes = (response["bytes_reclaimed"] as? Int64) ?? Int64((response["bytes_reclaimed"] as? Int) ?? 0)
      return CompactResult(ok: true, bytesReclaimed: bytes)
    }
    let message: String
    if let err = response["error"] as? [String: Any], let m = err["message"] as? String {
      message = m
    } else {
      message = "compact failed"
    }
    return CompactResult(ok: false, errorMessage: message)
  }

  public func rerun(id: String) -> RerunResult {
    guard !id.isEmpty else {
      return RerunResult(ok: false, errorCode: "bad_request", errorMessage: "empty id")
    }
    guard let response = sendRequest(["op": "rerun", "id": id], timeoutSeconds: rerunTimeoutSeconds) else {
      return RerunResult(ok: false, errorMessage: "no response from daemon")
    }
    guard (response["ok"] as? Bool) == true else {
      let error = response["error"] as? [String: Any]
      return RerunResult(
        ok: false,
        errorCode: error?["code"] as? String,
        errorMessage: (error?["message"] as? String) ?? "re-run failed"
      )
    }
    let text = (response["text"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    return RerunResult(
      ok: true,
      recovered: (response["recovered"] as? Bool) == true && text != nil,
      text: text,
      failureCategory: (response["failure_category"] as? String)
        .map { RecoveryFailureCategory(rawValue: $0) ?? .unknown }
    )
  }

  private func sendRequest(_ payload: [String: Any], timeoutSeconds: Int? = nil) -> [String: Any]? {
    guard let body = try? JSONSerialization.data(withJSONObject: payload) else {
      return nil
    }
    guard let response = exchange(body: body, timeoutSeconds: timeoutSeconds ?? self.timeoutSeconds) else {
      return nil
    }
    return try? JSONSerialization.jsonObject(with: response) as? [String: Any]
  }

  private func exchange(body: Data, timeoutSeconds: Int) -> Data? {
    let path = socketURL.path
    let pathBytes = Array(path.utf8CString)
    guard pathBytes.count <= MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
      return nil
    }

    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else {
      return nil
    }
    defer {
      Darwin.close(fd)
    }

    var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
    _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { rawBuffer in
      let buffer = rawBuffer.bindMemory(to: CChar.self)
      for index in pathBytes.indices {
        buffer[index] = pathBytes[index]
      }
    }

    let connectResult = withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
        Darwin.connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard connectResult == 0 else {
      return nil
    }

    var outgoing = body
    outgoing.append(0x0A) // newline
    let sent = outgoing.withUnsafeBytes { ptr -> Int in
      var offset = 0
      while offset < outgoing.count {
        let written = Darwin.send(fd, ptr.baseAddress?.advanced(by: offset), outgoing.count - offset, 0)
        if written <= 0 {
          return offset
        }
        offset += written
      }
      return offset
    }
    guard sent == outgoing.count else {
      return nil
    }

    var buffer = Data()
    var byte: UInt8 = 0
    while buffer.count < 65_536 {
      let n = Darwin.recv(fd, &byte, 1, 0)
      if n <= 0 {
        break
      }
      if byte == 0x0A {
        break
      }
      buffer.append(byte)
    }
    return buffer.isEmpty ? nil : buffer
  }
}

public struct DaemonSocketClient: DaemonPinging {
  public let client: DaemonControlClient

  public init(socketURL: URL = defaultDaemonSocketURL()) {
    self.client = DaemonControlClient(socketURL: socketURL)
  }

  public init(client: DaemonControlClient) {
    self.client = client
  }

  public var socketURL: URL {
    client.socketURL
  }

  public func ping() -> Bool {
    client.ping()
  }
}

/// Adapts `DaemonControlClienting` to the narrower `ArchiveDeleting` protocol
/// the model depends on.
public struct DaemonArchiveDeleter: ArchiveDeleting {
  private let client: DaemonControlClienting

  public init(client: DaemonControlClienting) {
    self.client = client
  }

  public func deleteArchive(id: String) -> Bool {
    client.delete(id: id)
  }
}

public func defaultDaemonSocketURL(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
  home
    .appendingPathComponent("Library", isDirectory: true)
    .appendingPathComponent("Application Support", isDirectory: true)
    .appendingPathComponent("imessage-unsent", isDirectory: true)
    .appendingPathComponent("daemon.sock", isDirectory: false)
}
