import Foundation
import XCTest
@testable import IMUMenuBarCore

final class UpdateCheckerTests: XCTestCase {
  private var suiteName: String!
  private var defaults: UserDefaults!

  override func setUp() {
    super.setUp()
    suiteName = "imu-updatecheck-tests-\(UUID().uuidString)"
    defaults = UserDefaults(suiteName: suiteName)
  }

  override func tearDown() {
    defaults.removePersistentDomain(forName: suiteName)
    super.tearDown()
  }

  private let release069 = ReleaseInfo(
    tagName: "v0.6.9",
    htmlURL: URL(string: "https://github.com/tyhallcsu/imessage-unsent/releases/tag/v0.6.9")!
  )

  // MARK: Version comparison

  func testCompare_releaseAndDevBuilds() {
    XCTAssertEqual(DaemonVersion.compare("0.6.8", "v0.6.9"), .orderedAscending)
    XCTAssertEqual(DaemonVersion.compare("0.6.9", "v0.6.9"), .orderedSame)
    XCTAssertEqual(DaemonVersion.compare("0.6", "0.6.0"), .orderedSame)
    XCTAssertEqual(DaemonVersion.compare("0.10.0", "0.9.9"), .orderedDescending)
    // Suffixed dev builds compare as their base version.
    XCTAssertEqual(DaemonVersion.compare("0.6.4-main.137fd79", "v0.6.8"), .orderedAscending)
    XCTAssertEqual(DaemonVersion.compare("0.6.8-main.137fd79", "v0.6.8"), .orderedSame)
    XCTAssertNil(DaemonVersion.compare("dev", "v0.6.8"))
    XCTAssertNil(DaemonVersion.compare("0.6.8", "nightly"))
  }

  func testUpdateStatus_evaluateAndMessages() {
    let available = UpdateStatus.evaluate(appVersion: "0.6.8", latest: release069)
    XCTAssertEqual(available, .updateAvailable(current: "0.6.8", latest: release069))
    XCTAssertEqual(available.message, "Update available: v0.6.9")

    let current = UpdateStatus.evaluate(appVersion: "0.6.9", latest: release069)
    XCTAssertEqual(current.message, "You're up to date (v0.6.9)")

    let ahead = UpdateStatus.evaluate(appVersion: "0.7.0", latest: release069)
    XCTAssertEqual(ahead, .upToDate(current: "0.7.0", latest: release069))

    let devSuffixed = UpdateStatus.evaluate(appVersion: "0.6.4-main.137fd79", latest: release069)
    XCTAssertEqual(devSuffixed, .updateAvailable(current: "0.6.4-main.137fd79", latest: release069))

    let dev = UpdateStatus.evaluate(appVersion: "dev", latest: release069)
    XCTAssertEqual(dev, .uncomparable(current: "dev", latest: release069))
    XCTAssertEqual(dev.message, "Latest release is v0.6.9 (this is a dev build)")
  }

  // MARK: Parsing

  func testParse_release() {
    let json = #"{"tag_name":"v0.6.9","html_url":"https://github.com/tyhallcsu/imessage-unsent/releases/tag/v0.6.9","draft":false,"prerelease":false,"name":"v0.6.9"}"#
    XCTAssertEqual(GitHubReleaseFetcher.parse(Data(json.utf8)), .release(release069))
  }

  func testParse_ignoresDraftAndPrerelease() {
    let draft = #"{"tag_name":"v0.7.0","html_url":"https://github.com/tyhallcsu/imessage-unsent/releases/tag/v0.7.0","draft":true,"prerelease":false}"#
    let pre = #"{"tag_name":"v0.7.0-rc1","html_url":"https://github.com/tyhallcsu/imessage-unsent/releases/tag/v0.7.0-rc1","draft":false,"prerelease":true}"#
    XCTAssertEqual(GitHubReleaseFetcher.parse(Data(draft.utf8)), .noRelease)
    XCTAssertEqual(GitHubReleaseFetcher.parse(Data(pre.utf8)), .noRelease)
  }

  func testParse_rejectsJunk() {
    for body in [
      "not json",
      #"{"html_url":"https://github.com/x"}"#,
      #"{"tag_name":"nightly","html_url":"https://github.com/tyhallcsu/imessage-unsent/releases/tag/nightly"}"#,
      #"{"tag_name":"v0.6.9","html_url":"https://example.com/phish"}"#,
      #"{"tag_name":"v0.6.9","html_url":"http://github.com/tyhallcsu/imessage-unsent"}"#
    ] {
      guard case .failed = GitHubReleaseFetcher.parse(Data(body.utf8)) else {
        return XCTFail("expected .failed for \(body)")
      }
    }
  }

  // MARK: Fetch

  func testFetch_requestCarriesOnlyAcceptAndUserAgent() async {
    let transport = StubTransport(status: 200, body: validBody)
    let fetcher = GitHubReleaseFetcher(transport: transport, appVersion: "0.6.8")
    let result = await fetcher.fetchLatest(timeout: 10)
    XCTAssertEqual(result, .release(release069))

    let request = try! XCTUnwrap(transport.requests.first)
    XCTAssertEqual(transport.requests.count, 1)
    XCTAssertEqual(request.url, GitHubReleaseFetcher.latestReleaseURL)
    XCTAssertEqual(request.httpMethod, "GET")
    XCTAssertEqual(request.timeoutInterval, 10)
    XCTAssertFalse(request.httpShouldHandleCookies)
    XCTAssertNil(request.httpBody)
    XCTAssertEqual(request.allHTTPHeaderFields, [
      "Accept": "application/vnd.github+json",
      "User-Agent": "iMessage-Unsent/0.6.8"
    ])
  }

  func testFetch_statusMapping() async {
    let cases: [(Int, ReleaseFetchResult)] = [
      (403, .rateLimited(retryAt: nil)),
      (429, .rateLimited(retryAt: nil)),
      (404, .noRelease),
      (500, .failed("HTTP 500"))
    ]
    for (status, expected) in cases {
      let fetcher = GitHubReleaseFetcher(transport: StubTransport(status: status, body: validBody), appVersion: "0.6.8")
      let result = await fetcher.fetchLatest(timeout: 10)
      XCTAssertEqual(result, expected, "HTTP \(status)")
    }
  }

  func testFetch_offlineIsFailed() async {
    let fetcher = GitHubReleaseFetcher(transport: StubTransport(error: URLError(.notConnectedToInternet)), appVersion: "0.6.8")
    guard case let .failed(reason, connection) = await fetcher.fetchLatest(timeout: 10) else {
      return XCTFail("offline must map to .failed")
    }
    XCTAssertEqual(reason, URLError(.notConnectedToInternet).localizedDescription)
    XCTAssertTrue(connection)
  }

  func testFetch_connectionLevelClassification() async {
    let connectionCodes: [URLError.Code] = [
      .cannotConnectToHost, .notConnectedToInternet, .networkConnectionLost, .timedOut,
      .secureConnectionFailed, .cannotFindHost, .dnsLookupFailed
    ]
    for code in connectionCodes {
      let fetcher = GitHubReleaseFetcher(transport: StubTransport(error: URLError(code)), appVersion: "0.6.8")
      guard case .failed(_, connection: true) = await fetcher.fetchLatest(timeout: 10) else {
        return XCTFail("\(code) should be connection-level")
      }
    }
    for error: Error in [URLError(.badServerResponse), URLError(.cancelled), CocoaError(.fileNoSuchFile)] {
      let fetcher = GitHubReleaseFetcher(transport: StubTransport(error: error), appVersion: "0.6.8")
      guard case .failed(_, connection: false) = await fetcher.fetchLatest(timeout: 10) else {
        return XCTFail("\(error) should not be connection-level")
      }
    }
    let http = GitHubReleaseFetcher(transport: StubTransport(status: 502, body: validBody), appVersion: "0.6.8")
    let httpResult = await http.fetchLatest(timeout: 10)
    XCTAssertEqual(httpResult, .failed("HTTP 502", connection: false))
  }

  func testFetch_rateLimitHeaders() async {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let cases: [([String: String], Date?)] = [
      (["Retry-After": "120"], now.addingTimeInterval(120)),
      (["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "1800003600"], Date(timeIntervalSince1970: 1_800_003_600)),
      (["Retry-After": "60", "X-RateLimit-Reset": "1800003600"], now.addingTimeInterval(60)),
      (["Retry-After": "Wed, 21 Oct 2015 07:28:00 GMT"], nil),
      ([:], nil)
    ]
    for (headers, expected) in cases {
      let transport = StubTransport(status: 403, body: Data(), headers: headers)
      let fetcher = GitHubReleaseFetcher(transport: transport, appVersion: "0.6.8", now: { now })
      let result = await fetcher.fetchLatest(timeout: 10)
      XCTAssertEqual(result, .rateLimited(retryAt: expected), "\(headers)")
    }
  }

  // MARK: Throttle

  func testThrottle_atMostOncePer24h() async {
    let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
    let fetcher = StubFetcher(result: .release(release069))
    let checker = makeChecker(fetcher: fetcher, clock: clock)

    XCTAssertTrue(checker.isDue(), "never checked → due")
    await checker.checkIfDue()
    XCTAssertEqual(fetcher.calls, 1)

    clock.advance(23 * 3600)
    await checker.checkIfDue()
    XCTAssertEqual(fetcher.calls, 1, "within 24 h → no fetch")

    clock.advance(3600)
    await checker.checkIfDue()
    XCTAssertEqual(fetcher.calls, 2, "24 h later → fetch again")
  }

  func testThrottle_persistsAcrossInstances() async {
    let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
    let fetcher = StubFetcher(result: .release(release069))
    await makeChecker(fetcher: fetcher, clock: clock).checkIfDue()
    clock.advance(3600)
    let relaunched = makeChecker(fetcher: fetcher, clock: clock)
    await relaunched.checkIfDue()
    XCTAssertEqual(fetcher.calls, 1, "a relaunch inside 24 h reuses the UserDefaults record")
    XCTAssertEqual(relaunched.cachedStatus(), .updateAvailable(current: "0.6.8", latest: release069))
  }

  func testThrottle_rateLimitWithoutResetWaitsAnHour() async {
    let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
    let fetcher = StubFetcher(result: .rateLimited(retryAt: nil))
    let checker = makeChecker(fetcher: fetcher, clock: clock)
    await checker.checkIfDue()
    clock.advance(59 * 60)
    await checker.checkIfDue()
    XCTAssertEqual(fetcher.calls, 1, "rate limited, no reset header → wait 1 h")
    XCTAssertEqual(checker.store.record?.outcome, .rateLimited)
    clock.advance(60)
    await checker.checkIfDue()
    XCTAssertEqual(fetcher.calls, 2)
  }

  func testThrottle_rateLimitResetIsHonoured() async {
    let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
    let reset = clock.now.addingTimeInterval(3 * 3600)
    let fetcher = StubFetcher(result: .rateLimited(retryAt: reset))
    let checker = makeChecker(fetcher: fetcher, clock: clock)
    await checker.checkIfDue()
    XCTAssertEqual(checker.store.record?.retryAt, reset)
    clock.advance(2 * 3600)
    await checker.checkIfDue()
    XCTAssertEqual(fetcher.calls, 1, "before GitHub's reset time → no fetch")
    clock.advance(3600)
    await checker.checkIfDue()
    XCTAssertEqual(fetcher.calls, 2, "at the reset time → fetch again")
  }

  func testThrottle_rateLimitFarFutureResetIsCappedAt24h() async {
    let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
    let fetcher = StubFetcher(result: .rateLimited(retryAt: clock.now.addingTimeInterval(30 * 86400)))
    let checker = makeChecker(fetcher: fetcher, clock: clock)
    await checker.checkIfDue()
    clock.advance(24 * 3600)
    XCTAssertTrue(checker.isDue())
  }

  func testThrottle_failedRetriesAfterBackoffNotBefore() async {
    let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
    let fetcher = StubFetcher(result: .failed("Could not connect to the server.", connection: true))
    let checker = makeChecker(fetcher: fetcher, clock: clock)
    await checker.checkIfDue()
    XCTAssertEqual(fetcher.calls, 1)

    clock.advance(30 * 60)
    XCTAssertFalse(checker.isDue())
    await checker.checkIfDue()
    XCTAssertEqual(fetcher.calls, 1, "30 min after a failure → no fetch")

    clock.advance(UpdateChecker.failedRetryInterval - 30 * 60)
    XCTAssertTrue(checker.isDue())
    await checker.checkIfDue()
    XCTAssertEqual(fetcher.calls, 2, "after the backoff → retry")
    XCTAssertLessThanOrEqual(UpdateChecker.failedRetryInterval, 3600, "the hourly timer must be able to retry")
  }

  func testThrottle_failedThenOk_backToDaily() async {
    let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
    let fetcher = StubFetcher(result: .failed("HTTP 502"))
    let checker = makeChecker(fetcher: fetcher, clock: clock)
    await checker.checkIfDue()
    fetcher.result = .release(release069)
    clock.advance(3600)
    await checker.checkIfDue()
    XCTAssertEqual(fetcher.calls, 2)
    XCTAssertNil(checker.store.record?.failureReason, "success clears the reason")
    clock.advance(23 * 3600)
    XCTAssertFalse(checker.isDue(), "after an ok check the 24 h interval applies")
    clock.advance(3600)
    XCTAssertTrue(checker.isDue())
  }

  func testThrottle_noReleaseWaits24h() async {
    let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
    let checker = makeChecker(fetcher: StubFetcher(result: .noRelease), clock: clock)
    await checker.checkIfDue()
    clock.advance(23 * 3600)
    XCTAssertFalse(checker.isDue())
    clock.advance(3600)
    XCTAssertTrue(checker.isDue())
  }

  // MARK: Persistence

  @MainActor
  func testRecord_oldFormatWithoutNewFieldsDecodes() throws {
    // A record written by the first release: no failureReason /
    // connectionFailure / retryAt keys. JSONEncoder's default Date
    // encoding is seconds since 2001-01-01.
    let old = #"{"checkedAt":788918400,"outcome":"failed"}"#
    defaults.set(Data(old.utf8), forKey: UpdateCheckStore.recordKey)
    let store = UpdateCheckStore(defaults: defaults)
    let record = try XCTUnwrap(store.record)
    XCTAssertEqual(record.outcome, .failed)
    XCTAssertNil(record.failureReason)
    XCTAssertNil(record.connectionFailure)
    XCTAssertNil(record.retryAt)
    XCTAssertNil(record.connectionHint)

    let clock = Clock(record.checkedAt.addingTimeInterval(2 * 3600))
    let checker = makeChecker(fetcher: StubFetcher(result: .release(release069)), clock: clock)
    XCTAssertTrue(checker.isDue(), "an old failed record no longer blocks retries for 24 h")

    let manual = UpdateCheckModel.manualResult(record: record, appVersion: "0.6.8")
    XCTAssertEqual(manual.message, "Couldn't reach GitHub to check for updates.")
    XCTAssertNil(manual.hint)
  }

  func testRecord_oldFormatWithReleaseDecodes() throws {
    let old = #"{"checkedAt":788918400,"outcome":"ok","release":{"tagName":"v0.6.9","htmlURL":"https:\/\/github.com\/tyhallcsu\/imessage-unsent\/releases\/tag\/v0.6.9"},"releaseCheckedAt":788918400}"#
    defaults.set(Data(old.utf8), forKey: UpdateCheckStore.recordKey)
    let record = try XCTUnwrap(UpdateCheckStore(defaults: defaults).record)
    XCTAssertEqual(record.release, release069)
    XCTAssertNil(record.failureReason)
  }

  func testStore_persistsFailureReasonRoundTrip() async {
    let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
    let checker = makeChecker(fetcher: StubFetcher(result: .failed("HTTP 502")), clock: clock)
    await checker.checkNow()
    let reloaded = UpdateCheckStore(defaults: defaults).record
    XCTAssertEqual(reloaded?.failureReason, "HTTP 502")
    XCTAssertEqual(reloaded?.connectionFailure, false)
  }

  func testAutomaticDisabled_neverFetches_butManualDoes() async {
    let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
    let fetcher = StubFetcher(result: .release(release069))
    let checker = makeChecker(fetcher: fetcher, clock: clock)
    checker.store.automaticEnabled = false
    XCTAssertFalse(checker.isDue())
    await checker.checkIfDue()
    XCTAssertEqual(fetcher.calls, 0)
    await checker.checkNow()
    XCTAssertEqual(fetcher.calls, 1)
  }

  func testAutomaticDefaultsToOn() {
    XCTAssertTrue(UpdateCheckStore(defaults: defaults).automaticEnabled)
  }

  // MARK: Silent failures

  @MainActor
  func testOfflineAnd403_areSilent_andKeepLastKnownRelease() async {
    let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
    let fetcher = StubFetcher(result: .release(release069))
    let model = UpdateCheckModel(checker: makeChecker(fetcher: fetcher, clock: clock))
    await model.checkIfDue()
    XCTAssertEqual(model.availableUpdate, release069)

    for failure in [ReleaseFetchResult.failed("offline"), .rateLimited()] {
      fetcher.result = failure
      clock.advance(25 * 3600)
      await model.checkIfDue()
      XCTAssertEqual(model.availableUpdate, release069, "a failed automatic check keeps the known update")
      XCTAssertFalse(model.isChecking)
    }
    XCTAssertEqual(fetcher.calls, 3)
  }

  @MainActor
  func testOfflineFirstLaunch_showsNothing() async {
    let fetcher = StubFetcher(result: .failed("offline"))
    let model = UpdateCheckModel(checker: makeChecker(fetcher: fetcher, clock: Clock(Date())))
    await model.checkIfDue()
    XCTAssertNil(model.availableUpdate)
  }

  // MARK: Manual check

  @MainActor
  func testManualCheck_messages() async {
    let fetcher = StubFetcher(result: .release(release069))
    let model = UpdateCheckModel(checker: makeChecker(fetcher: fetcher, clock: Clock(Date()), appVersion: "0.6.8"))
    let available = await model.checkNow()
    XCTAssertEqual(available, ManualCheckResult(message: "Update available: v0.6.9", release: release069))

    let current = UpdateCheckModel(checker: makeChecker(
      fetcher: StubFetcher(result: .release(release069)), clock: Clock(Date()), appVersion: "0.6.9"
    ))
    let upToDate = await current.checkNow()
    XCTAssertEqual(upToDate, ManualCheckResult(message: "You're up to date (v0.6.9)", release: nil))
    XCTAssertNil(current.availableUpdate)
  }

  @MainActor
  func testManualCheck_failureNeverClaimsUpToDate() async {
    let fetcher = StubFetcher(result: .release(release069))
    let model = UpdateCheckModel(checker: makeChecker(fetcher: fetcher, clock: Clock(Date()), appVersion: "0.6.9"))
    await model.checkNow()
    fetcher.result = .failed("offline")
    let offline = await model.checkNow()
    XCTAssertEqual(offline.message, "Couldn't reach GitHub to check for updates: offline.")
    XCTAssertNil(offline.release)
    XCTAssertNil(offline.hint)
    fetcher.result = .rateLimited()
    let limited = await model.checkNow()
    XCTAssertTrue(limited.message.contains("rate limit"), limited.message)
    XCTAssertNil(limited.hint)
  }

  @MainActor
  func testManualCheck_reasonAndFirewallHint_forConnectionErrors() async {
    let reason = URLError(.cannotConnectToHost).localizedDescription
    let fetcher = StubFetcher(result: .failed(reason, connection: true))
    let model = UpdateCheckModel(checker: makeChecker(fetcher: fetcher, clock: Clock(Date())))
    let result = await model.checkNow()
    let trimmed = reason.hasSuffix(".") ? String(reason.dropLast()) : reason
    XCTAssertEqual(result.message, "Couldn't reach GitHub to check for updates: \(trimmed).")
    XCTAssertFalse(result.message.hasSuffix(".."), result.message)
    XCTAssertEqual(result.hint, "A firewall (e.g. Little Snitch) may be blocking iMessage Unsent.")
    XCTAssertNil(result.release)
  }

  @MainActor
  func testManualCheck_noFirewallHint_forHTTPOrParseErrors() async {
    for failure in [ReleaseFetchResult.failed("HTTP 502"), .failed("unparseable release JSON")] {
      let model = UpdateCheckModel(checker: makeChecker(fetcher: StubFetcher(result: failure), clock: Clock(Date())))
      let result = await model.checkNow()
      guard case let .failed(reason, _) = failure else { return XCTFail() }
      XCTAssertEqual(result.message, "Couldn't reach GitHub to check for updates: \(reason).")
      XCTAssertNil(result.hint, "\(failure)")
    }
  }

  // MARK: Doctor provider

  func testProvider_usesCacheWithoutFetching() async {
    let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
    let fetcher = StubFetcher(result: .release(release069))
    let checker = makeChecker(fetcher: fetcher, clock: clock)
    await checker.checkNow()
    let snapshot = await CachedLatestReleaseProvider(checker: checker).latestRelease()
    XCTAssertEqual(snapshot, .known(release069, checkedAt: clock.now))
    XCTAssertEqual(fetcher.calls, 1, "Doctor reads the cache")
  }

  func testProvider_noCache_fetchesOnceWithShortTimeout() async {
    let fetcher = StubFetcher(result: .release(release069))
    let checker = makeChecker(fetcher: fetcher, clock: Clock(Date(timeIntervalSince1970: 1_800_000_000)))
    let snapshot = await CachedLatestReleaseProvider(checker: checker).latestRelease()
    guard case .known(release069, _) = snapshot else { return XCTFail("\(snapshot)") }
    XCTAssertEqual(fetcher.timeouts, [5])
  }

  func testProvider_noCache_disabled_isDisabledWithoutFetching() async {
    let fetcher = StubFetcher(result: .release(release069))
    let checker = makeChecker(fetcher: fetcher, clock: Clock(Date()))
    checker.store.automaticEnabled = false
    let snapshot = await CachedLatestReleaseProvider(checker: checker).latestRelease()
    XCTAssertEqual(snapshot, .disabled)
    XCTAssertEqual(fetcher.calls, 0)
  }

  func testProvider_offlineOrRateLimited_isUnavailable() async {
    for failure in [ReleaseFetchResult.failed("offline"), .rateLimited(), .noRelease] {
      defaults.removePersistentDomain(forName: suiteName)
      let checker = makeChecker(fetcher: StubFetcher(result: failure), clock: Clock(Date()))
      guard case .unavailable = await CachedLatestReleaseProvider(checker: checker).latestRelease() else {
        return XCTFail("\(failure) should be .unavailable")
      }
    }
  }

  func testProvider_failedRecord_carriesLastCheck() async {
    let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
    let checker = makeChecker(fetcher: StubFetcher(result: .failed("HTTP 502")), clock: clock)
    await checker.checkNow()
    let snapshot = await CachedLatestReleaseProvider(checker: checker).latestRelease()
    guard case let .unavailable(_, lastCheck?) = snapshot else { return XCTFail("\(snapshot)") }
    XCTAssertEqual(lastCheck.outcome, .failed)
    XCTAssertEqual(lastCheck.failureReason, "HTTP 502")
    XCTAssertEqual(lastCheck.checkedAt, clock.now)
  }

  // MARK: Helpers

  private var validBody: Data {
    Data(#"{"tag_name":"v0.6.9","html_url":"https://github.com/tyhallcsu/imessage-unsent/releases/tag/v0.6.9","draft":false,"prerelease":false}"#.utf8)
  }

  private func makeChecker(fetcher: StubFetcher, clock: Clock, appVersion: String = "0.6.8") -> UpdateChecker {
    UpdateChecker(
      fetcher: fetcher,
      store: UpdateCheckStore(defaults: defaults),
      appVersion: appVersion,
      now: { clock.now }
    )
  }
}

private final class Clock: @unchecked Sendable {
  var now: Date
  init(_ now: Date) { self.now = now }
  func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}

private final class StubFetcher: ReleaseFetching, @unchecked Sendable {
  var result: ReleaseFetchResult
  private(set) var calls = 0
  private(set) var timeouts: [TimeInterval] = []

  init(result: ReleaseFetchResult) { self.result = result }

  func fetchLatest(timeout: TimeInterval) async -> ReleaseFetchResult {
    calls += 1
    timeouts.append(timeout)
    return result
  }
}

private final class StubTransport: HTTPTransport, @unchecked Sendable {
  private let status: Int
  private let body: Data
  private let error: Error?
  private let headers: [String: String]?
  private(set) var requests: [URLRequest] = []

  init(status: Int = 200, body: Data = Data(), error: Error? = nil, headers: [String: String]? = nil) {
    self.status = status
    self.body = body
    self.error = error
    self.headers = headers
  }

  func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    requests.append(request)
    if let error { throw error }
    let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    return (body, response)
  }
}
