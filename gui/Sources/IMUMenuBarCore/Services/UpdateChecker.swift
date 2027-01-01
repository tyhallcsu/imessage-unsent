import Foundation

// MARK: - Release model

/// The latest published GitHub release: its tag and the page that shows it.
public struct ReleaseInfo: Codable, Equatable, Sendable {
  public let tagName: String
  public let htmlURL: URL

  public init(tagName: String, htmlURL: URL) {
    self.tagName = tagName
    self.htmlURL = htmlURL
  }

  /// Tag with exactly one leading `v` ("v0.6.9"), for display.
  public var displayVersion: String {
    tagName.hasPrefix("v") ? tagName : "v\(tagName)"
  }
}

/// Outcome of one request to the releases API. Every non-release case is
/// quiet: callers record it and move on, they never alert on it.
public enum ReleaseFetchResult: Equatable, Sendable {
  case release(ReleaseInfo)
  /// No usable release: 404, or the "latest" entry is a draft/prerelease.
  case noRelease
  /// HTTP 403/429 — GitHub's unauthenticated rate limit. `retryAt` comes
  /// from `Retry-After` or `X-RateLimit-Reset` when GitHub sent one.
  case rateLimited(retryAt: Date? = nil)
  /// Offline, timed out, unexpected status, or an unparseable body.
  /// `reason` is the error text only; `connection` is true for
  /// connection-level `URLError`s (see `isConnectionLevel`).
  case failed(String, connection: Bool = false)
}

// MARK: - HTTP transport

/// The single network seam. Production uses `URLSessionTransport`; tests
/// inject a stub so they never touch the network.
public protocol HTTPTransport: Sendable {
  func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// Ephemeral, cookie-less, cache-less URLSession. Nothing persists between
/// requests and no credentials are attached.
public struct URLSessionTransport: HTTPTransport {
  private let session: URLSession

  public init() {
    let config = URLSessionConfiguration.ephemeral
    config.httpCookieStorage = nil
    config.httpShouldSetCookies = false
    config.httpCookieAcceptPolicy = .never
    config.urlCredentialStorage = nil
    config.urlCache = nil
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    session = URLSession(configuration: config)
  }

  public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    let (data, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else {
      throw URLError(.badServerResponse)
    }
    return (data, http)
  }
}

// MARK: - Fetcher

public protocol ReleaseFetching: Sendable {
  func fetchLatest(timeout: TimeInterval) async -> ReleaseFetchResult
}

/// `GET /repos/tyhallcsu/imessage-unsent/releases/latest`, unauthenticated.
/// The request carries only `Accept` and `User-Agent`; no identifiers, no
/// telemetry (see SECURITY.md "Update check").
public struct GitHubReleaseFetcher: ReleaseFetching {
  public static let latestReleaseURL = URL(
    string: "https://api.github.com/repos/tyhallcsu/imessage-unsent/releases/latest"
  )!
  /// Fallback page for remediation links when no release has been fetched.
  public static let releasesPageURL = URL(
    string: "https://github.com/tyhallcsu/imessage-unsent/releases/latest"
  )!

  private let transport: HTTPTransport
  private let appVersion: String
  private let now: @Sendable () -> Date

  public init(
    transport: HTTPTransport = URLSessionTransport(),
    appVersion: String,
    now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.transport = transport
    self.appVersion = appVersion
    self.now = now
  }

  public func makeRequest(timeout: TimeInterval) -> URLRequest {
    var request = URLRequest(
      url: Self.latestReleaseURL,
      cachePolicy: .reloadIgnoringLocalCacheData,
      timeoutInterval: timeout
    )
    request.httpMethod = "GET"
    request.httpShouldHandleCookies = false
    request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    request.setValue("iMessage-Unsent/\(appVersion)", forHTTPHeaderField: "User-Agent")
    return request
  }

  public func fetchLatest(timeout: TimeInterval = 10) async -> ReleaseFetchResult {
    let data: Data
    let response: HTTPURLResponse
    do {
      (data, response) = try await transport.send(makeRequest(timeout: timeout))
    } catch {
      return .failed(error.localizedDescription, connection: Self.isConnectionLevel(error))
    }
    switch response.statusCode {
    case 200:
      return Self.parse(data)
    case 403, 429:
      return .rateLimited(retryAt: Self.rateLimitRetryDate(response, now: now()))
    case 404:
      return .noRelease
    default:
      return .failed("HTTP \(response.statusCode)")
    }
  }

  /// URLError codes that mean the request never reached GitHub: offline,
  /// DNS, refused/dropped connections, TLS setup, timeouts. A local
  /// firewall blocking the app typically surfaces as one of these.
  static let connectionLevelCodes: Set<URLError.Code> = [
    .cannotConnectToHost, .notConnectedToInternet, .networkConnectionLost, .timedOut,
    .secureConnectionFailed, .cannotFindHost, .dnsLookupFailed
  ]

  public static func isConnectionLevel(_ error: Error) -> Bool {
    guard let urlError = error as? URLError else { return false }
    return connectionLevelCodes.contains(urlError.code)
  }

  /// When GitHub says a rate-limited client may retry: `Retry-After`
  /// (seconds) first, else `X-RateLimit-Reset` (epoch seconds), else nil.
  public static func rateLimitRetryDate(_ response: HTTPURLResponse, now: Date) -> Date? {
    if let raw = response.value(forHTTPHeaderField: "Retry-After"),
       let seconds = TimeInterval(raw.trimmingCharacters(in: .whitespaces)), seconds >= 0 {
      return now.addingTimeInterval(seconds)
    }
    if let raw = response.value(forHTTPHeaderField: "X-RateLimit-Reset"),
       let epoch = TimeInterval(raw.trimmingCharacters(in: .whitespaces)), epoch > 0 {
      return Date(timeIntervalSince1970: epoch)
    }
    return nil
  }

  private struct Payload: Decodable {
    let tag_name: String?
    let html_url: String?
    let draft: Bool?
    let prerelease: Bool?
  }

  /// Parses a releases/latest body. Drafts and prereleases are ignored.
  public static func parse(_ data: Data) -> ReleaseFetchResult {
    guard let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
      return .failed("unparseable release JSON")
    }
    if payload.draft == true || payload.prerelease == true { return .noRelease }
    guard let tag = payload.tag_name?.trimmingCharacters(in: .whitespacesAndNewlines),
          DaemonVersion.parse(tag) != nil,
          let raw = payload.html_url, let url = URL(string: raw),
          url.scheme == "https", url.host == "github.com" else {
      return .failed("release JSON missing tag_name/html_url")
    }
    return .release(ReleaseInfo(tagName: tag, htmlURL: url))
  }
}

// MARK: - Evaluation

/// How the running app compares to the latest release.
public enum UpdateStatus: Equatable, Sendable {
  case upToDate(current: String, latest: ReleaseInfo)
  case updateAvailable(current: String, latest: ReleaseInfo)
  /// The app version is not comparable (bare `dev` build).
  case uncomparable(current: String, latest: ReleaseInfo)

  public static func evaluate(appVersion: String, latest: ReleaseInfo) -> UpdateStatus {
    switch DaemonVersion.compare(appVersion, latest.tagName) {
    case .orderedAscending?:
      return .updateAvailable(current: appVersion, latest: latest)
    case .orderedSame?, .orderedDescending?:
      return .upToDate(current: appVersion, latest: latest)
    case nil:
      return .uncomparable(current: appVersion, latest: latest)
    }
  }

  /// One line for the "Check for Updates…" result.
  public var message: String {
    switch self {
    case let .upToDate(current, _):
      return "You're up to date (\(Self.display(current)))"
    case let .updateAvailable(_, latest):
      return "Update available: \(latest.displayVersion)"
    case let .uncomparable(current, latest):
      return "Latest release is \(latest.displayVersion) (this is a \(current) build)"
    }
  }

  static func display(_ version: String) -> String {
    version.hasPrefix("v") ? version : "v\(version)"
  }
}

// MARK: - Persistence

/// The last check, persisted in UserDefaults. `release` survives failed
/// checks so a later offline launch still shows a known update. Fields
/// added after the first release are optional so older records decode.
public struct UpdateCheckRecord: Codable, Equatable, Sendable {
  public enum Outcome: String, Codable, Sendable {
    case ok
    case noRelease
    case rateLimited
    case failed
  }

  public var checkedAt: Date
  public var outcome: Outcome
  public var release: ReleaseInfo?
  public var releaseCheckedAt: Date?
  /// Error text of the last `.failed` check (e.g. "HTTP 502" or the
  /// URLError description). Nil for every other outcome.
  public var failureReason: String?
  /// True when the last `.failed` check was a connection-level URLError.
  public var connectionFailure: Bool?
  /// For `.rateLimited`: when GitHub said to retry, if it said.
  public var retryAt: Date?

  public init(
    checkedAt: Date,
    outcome: Outcome,
    release: ReleaseInfo?,
    releaseCheckedAt: Date?,
    failureReason: String? = nil,
    connectionFailure: Bool? = nil,
    retryAt: Date? = nil
  ) {
    self.checkedAt = checkedAt
    self.outcome = outcome
    self.release = release
    self.releaseCheckedAt = releaseCheckedAt
    self.failureReason = failureReason
    self.connectionFailure = connectionFailure
    self.retryAt = retryAt
  }
}

extension UpdateCheckRecord {
  public static let firewallHint = "A firewall (e.g. Little Snitch) may be blocking iMessage Unsent."

  /// `failureReason` without a trailing period, for embedding in a sentence.
  public var trimmedFailureReason: String? {
    guard var reason = failureReason?.trimmingCharacters(in: .whitespacesAndNewlines),
          !reason.isEmpty else { return nil }
    while reason.hasSuffix(".") { reason.removeLast() }
    return reason
  }

  /// The firewall hint, only for a connection-level failure.
  public var connectionHint: String? {
    outcome == .failed && connectionFailure == true ? Self.firewallHint : nil
  }
}

public final class UpdateCheckStore: @unchecked Sendable {
  public static let automaticKey = "updateCheck.automatic"
  public static let recordKey = "updateCheck.lastRecord"

  private let defaults: UserDefaults

  public init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
  }

  /// "Check for updates automatically" — defaults to ON.
  public var automaticEnabled: Bool {
    get { defaults.object(forKey: Self.automaticKey) as? Bool ?? true }
    set { defaults.set(newValue, forKey: Self.automaticKey) }
  }

  public var record: UpdateCheckRecord? {
    get {
      guard let data = defaults.data(forKey: Self.recordKey) else { return nil }
      return try? JSONDecoder().decode(UpdateCheckRecord.self, from: data)
    }
    set {
      if let newValue, let data = try? JSONEncoder().encode(newValue) {
        defaults.set(data, forKey: Self.recordKey)
      } else {
        defaults.removeObject(forKey: Self.recordKey)
      }
    }
  }

  /// Folds a fetch result into the stored record and returns it.
  @discardableResult
  public func store(_ result: ReleaseFetchResult, at date: Date) -> UpdateCheckRecord {
    var next = record ?? UpdateCheckRecord(checkedAt: date, outcome: .failed, release: nil, releaseCheckedAt: nil)
    next.checkedAt = date
    next.failureReason = nil
    next.connectionFailure = nil
    next.retryAt = nil
    switch result {
    case let .release(info):
      next.outcome = .ok
      next.release = info
      next.releaseCheckedAt = date
    case .noRelease:
      next.outcome = .noRelease
    case let .rateLimited(retryAt):
      next.outcome = .rateLimited
      next.retryAt = retryAt
    case let .failed(reason, connection):
      next.outcome = .failed
      next.failureReason = reason
      next.connectionFailure = connection
    }
    record = next
    return next
  }
}

// MARK: - Checker

/// Throttled release check. Automatic checks run only while enabled:
/// once per `interval` (24 h) after a successful answer, once per
/// `failedRetryInterval` after a failure, and no sooner than GitHub asked
/// after a rate limit. `checkNow` always runs.
public final class UpdateChecker: @unchecked Sendable {
  public static let defaultInterval: TimeInterval = 24 * 60 * 60
  /// Just under an hour, so every tick of the app's hourly timer retries
  /// a failed check even when the timer fires a little early.
  public static let failedRetryInterval: TimeInterval = 55 * 60
  /// Rate-limit backoff when GitHub sent no reset time.
  public static let rateLimitedRetryInterval: TimeInterval = 60 * 60

  public let store: UpdateCheckStore
  public let appVersion: String
  private let fetcher: ReleaseFetching
  private let interval: TimeInterval
  private let now: @Sendable () -> Date

  public init(
    fetcher: ReleaseFetching,
    store: UpdateCheckStore = UpdateCheckStore(),
    appVersion: String,
    interval: TimeInterval = UpdateChecker.defaultInterval,
    now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.fetcher = fetcher
    self.store = store
    self.appVersion = appVersion
    self.interval = interval
    self.now = now
  }

  /// True when automatic checks are on and the last attempt's backoff
  /// has passed (see the type comment).
  public func isDue() -> Bool {
    guard store.automaticEnabled else { return false }
    guard let record = store.record else { return true }
    return now() >= nextDueDate(after: record)
  }

  /// When an automatic check may run again after `record`.
  public func nextDueDate(after record: UpdateCheckRecord) -> Date {
    let last = record.checkedAt
    switch record.outcome {
    case .ok, .noRelease:
      return last.addingTimeInterval(interval)
    case .failed:
      return last.addingTimeInterval(min(Self.failedRetryInterval, interval))
    case .rateLimited:
      // Honour GitHub's reset time, but never wait longer than `interval`
      // on a bogus far-future header.
      let asked = record.retryAt ?? last.addingTimeInterval(Self.rateLimitedRetryInterval)
      return min(asked, last.addingTimeInterval(interval))
    }
  }

  /// Automatic check: fetches only when due. Never surfaces failures.
  @discardableResult
  public func checkIfDue() async -> UpdateCheckRecord? {
    guard isDue() else { return store.record }
    return await checkNow()
  }

  /// Manual check, regardless of the toggle or the throttle.
  @discardableResult
  public func checkNow(timeout: TimeInterval = 10) async -> UpdateCheckRecord {
    let result = await fetcher.fetchLatest(timeout: timeout)
    return store.store(result, at: now())
  }

  /// Status from the cached release, or nil when none is known.
  public func cachedStatus() -> UpdateStatus? {
    guard let release = store.record?.release else { return nil }
    return UpdateStatus.evaluate(appVersion: appVersion, latest: release)
  }
}

// MARK: - App Doctor provider

/// What App Doctor's `app.latest` row knows about the latest release.
public enum LatestReleaseSnapshot: Equatable, Sendable {
  case known(ReleaseInfo, checkedAt: Date)
  case neverChecked
  case disabled
  /// Offline, rate-limited or no published release, with nothing cached.
  /// `lastCheck` is the record behind it, for the time/outcome/reason.
  case unavailable(String, lastCheck: UpdateCheckRecord? = nil)
}

public protocol LatestReleaseProviding {
  func latestRelease() async -> LatestReleaseSnapshot
}

/// Default for callers (and tests) that never wired an update checker.
public struct NoLatestReleaseProvider: LatestReleaseProviding {
  public init() {}
  public func latestRelease() async -> LatestReleaseSnapshot { .neverChecked }
}

/// Reads the cached check. With no record at all it makes one short fetch
/// (`fetchTimeout`, 5 s) — but only when automatic checks are on.
public struct CachedLatestReleaseProvider: LatestReleaseProviding {
  private let checker: UpdateChecker
  private let fetchTimeout: TimeInterval

  public init(checker: UpdateChecker, fetchTimeout: TimeInterval = 5) {
    self.checker = checker
    self.fetchTimeout = fetchTimeout
  }

  public func latestRelease() async -> LatestReleaseSnapshot {
    if let record = checker.store.record {
      return Self.snapshot(from: record)
    }
    guard checker.store.automaticEnabled else { return .disabled }
    return Self.snapshot(from: await checker.checkNow(timeout: fetchTimeout))
  }

  static func snapshot(from record: UpdateCheckRecord) -> LatestReleaseSnapshot {
    if let release = record.release {
      return .known(release, checkedAt: record.releaseCheckedAt ?? record.checkedAt)
    }
    switch record.outcome {
    case .rateLimited:
      return .unavailable("GitHub's API rate limit was reached", lastCheck: record)
    case .noRelease:
      return .unavailable("No published release was found", lastCheck: record)
    case .failed, .ok:
      return .unavailable("GitHub could not be reached", lastCheck: record)
    }
  }
}

extension String {
  func trimmingPrefixV() -> String {
    hasPrefix("v") ? String(dropFirst()) : self
  }
}
