import Foundation

public protocol RecoveryHistoryProviding {
  func recentRecoveries(limit: Int) -> [RecoverySummary]
}

public struct EmptyRecoveryHistoryProvider: RecoveryHistoryProviding {
  public init() {}

  public func recentRecoveries(limit _: Int) -> [RecoverySummary] {
    []
  }
}

public struct NoArchiveDeleter: ArchiveDeleting {
  public init() {}
  public func deleteArchive(id _: String) -> Bool { false }
}

public protocol ArchiveCompacting {
  func compactArchive(id: String, force: Bool) -> CompactResult
}

public extension ArchiveCompacting {
  func compactArchive(id: String) -> CompactResult {
    compactArchive(id: id, force: false)
  }
}

public struct NoArchiveCompactor: ArchiveCompacting {
  public init() {}
  public func compactArchive(id _: String, force _: Bool) -> CompactResult {
    CompactResult(ok: false, errorMessage: "no compactor configured")
  }
}

public struct DaemonArchiveCompactor: ArchiveCompacting {
  private let client: DaemonControlClienting

  public init(client: DaemonControlClienting) {
    self.client = client
  }

  public func compactArchive(id: String, force: Bool) -> CompactResult {
    client.compact(id: id, force: force)
  }
}

@MainActor
public final class MenuBarModel: ObservableObject {
  @Published public private(set) var status: DaemonStatus = .idle
  @Published public private(set) var statusInfo: DaemonStatusInfo?
  @Published public private(set) var recentRecoveries: [RecoverySummary] = []
  @Published public private(set) var recentEntries: [ArchiveHistoryEntryDTO] = []
  @Published public var searchText: String = ""

  /// Most recent archive delete/compact failure, kept until the next
  /// successful action or an explicit `clearActionError()`. The 2 s refresh
  /// timer must NOT clear it — the user needs time to read the failure.
  @Published public private(set) var lastActionError: String?

  public let contactsResolver: ContactsResolving

  private let pinger: DaemonPinging
  private let historyProvider: RecoveryHistoryProviding
  private let entryProvider: RecoveryEntryProviding
  private let archiveDeleter: ArchiveDeleting
  private let archiveCompactor: ArchiveCompacting
  private let statusProvider: (() -> DaemonStatusInfo?)?
  private var timer: Timer?
  private var backgroundRefreshInFlight = false

  public init(
    pinger: DaemonPinging,
    historyProvider: RecoveryHistoryProviding = EmptyRecoveryHistoryProvider(),
    entryProvider: RecoveryEntryProviding = EmptyRecoveryEntryProvider(),
    archiveDeleter: ArchiveDeleting = NoArchiveDeleter(),
    archiveCompactor: ArchiveCompacting = NoArchiveCompactor(),
    contactsResolver: ContactsResolving = NoContactsResolver(),
    statusProvider: (() -> DaemonStatusInfo?)? = nil
  ) {
    self.pinger = pinger
    self.historyProvider = historyProvider
    self.entryProvider = entryProvider
    self.archiveDeleter = archiveDeleter
    self.archiveCompactor = archiveCompactor
    self.contactsResolver = contactsResolver
    self.statusProvider = statusProvider
  }

  public convenience init() {
    let client = DaemonControlClient()
    self.init(
      pinger: client,
      historyProvider: DaemonHistoryProvider(client: client),
      entryProvider: DaemonRecoveryEntryProvider(client: client),
      archiveDeleter: DaemonArchiveDeleter(client: client),
      archiveCompactor: DaemonArchiveCompactor(client: client),
      contactsResolver: CNContactsResolver(),
      statusProvider: { client.status() }
    )
  }

  deinit {
    timer?.invalidate()
  }

  public func start() {
    refreshInBackground()
    timer?.invalidate()
    timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
      Task { @MainActor in
        self?.refreshInBackground()
      }
    }
  }

  /// Off-main fetch of the three socket round-trips, applied back on the
  /// main actor. The 2s poll used to call the synchronous `refresh()` on the
  /// main actor — a daemon that accepts but never replies (1s SO_RCVTIMEO
  /// per call) stalled the UI for up to ~3s every tick (#149 / G-2).
  /// Coalesces: a tick that lands while a fetch is in flight is dropped.
  public func refreshInBackground() {
    guard !backgroundRefreshInFlight else { return }
    backgroundRefreshInFlight = true
    let statusProvider = self.statusProvider
    let pinger = self.pinger
    let historyProvider = self.historyProvider
    let entryProvider = self.entryProvider
    Task.detached(priority: .utility) { [weak self] in
      let info = statusProvider?()
      let pingUp = info != nil || pinger.ping()
      let recoveries = Array(historyProvider.recentRecoveries(limit: 5).prefix(5))
      let entries = entryProvider.recentEntries(limit: 50)
      await MainActor.run { [weak self] in
        guard let self else { return }
        self.backgroundRefreshInFlight = false
        self.statusInfo = info
        if let info {
          self.status = self.mapState(info.state)
        } else {
          self.status = pingUp ? .watching : .down
        }
        self.recentRecoveries = recoveries
        self.recentEntries = entries
      }
    }
  }

  /// Compacts every id off the main actor, then refreshes. `compactAll` from
  /// the History window used to run up to ~50 synchronous socket round-trips
  /// (each success also re-fetching everything) on the main actor in one
  /// click (#149 / G-2).
  ///
  /// `force: true` also reclaims archives that recovered nothing; the History
  /// window only passes it after its second, explicit confirmation.
  public func compactAllInBackground(
    ids: [String],
    force: Bool = false
  ) async -> (ok: Int, failed: Int, bytesReclaimed: Int64) {
    let compactor = self.archiveCompactor
    let totals = await Task.detached(priority: .utility) { () -> (Int, Int, Int64) in
      var ok = 0
      var failed = 0
      var bytes: Int64 = 0
      for id in ids {
        let result = compactor.compactArchive(id: id, force: force)
        if result.ok {
          ok += 1
          bytes += result.bytesReclaimed
        } else {
          failed += 1
        }
      }
      return (ok, failed, bytes)
    }.value
    if totals.1 > 0 {
      lastActionError = "Compact failed for \(totals.1) archive\(totals.1 == 1 ? "" : "s")."
    } else {
      lastActionError = nil
    }
    refreshInBackground()
    return (ok: totals.0, failed: totals.1, bytesReclaimed: totals.2)
  }

  public func refresh() {
    let info = statusProvider?()
    statusInfo = info
    if let info {
      status = mapState(info.state)
    } else {
      status = pinger.ping() ? .watching : .down
    }
    recentRecoveries = Array(historyProvider.recentRecoveries(limit: 5).prefix(5))
    recentEntries = entryProvider.recentEntries(limit: 50)
  }

  /// `filteredEntries` collapsed to one row per message GUID (see `HistoryGroup`).
  public var filteredGroups: [HistoryGroup] {
    HistoryGroup.group(filteredEntries)
  }

  /// All entries collapsed to one row per message GUID — what the header counts.
  public var recentGroups: [HistoryGroup] {
    HistoryGroup.group(recentEntries)
  }

  /// Filtered slice of `recentEntries` honoring `searchText`. The match is
  /// case-insensitive on the handle OR (when Contacts is available) on the
  /// resolved contact name.
  public var filteredEntries: [ArchiveHistoryEntryDTO] {
    let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if needle.isEmpty { return recentEntries }
    return recentEntries.filter { entry in
      if entry.handle.lowercased().contains(needle) { return true }
      if let name = contactsResolver.displayName(forHandle: entry.handle),
         name.lowercased().contains(needle) {
        return true
      }
      return false
    }
  }

  /// True when the daemon's own open(2) probe reports chat.db is unreadable —
  /// the Full Disk Access grant was lost (typical after a rebuild changes the
  /// binary's code identity). nil/absent probe data is NOT treated as denied.
  public var fullDiskAccessDenied: Bool {
    statusInfo?.chatDBReadable == false
  }

  /// True when the primary surfaces (menu bar icon, dropdown) should show an
  /// attention marker: recovery is silently broken while the app looks alive.
  public var needsAttention: Bool {
    status == .down || fullDiskAccessDenied
  }

  /// Removes the archive via the daemon and refreshes local state on success.
  /// Returns whether the daemon reported success.
  @discardableResult
  public func delete(id: String) -> Bool {
    delete(ids: [id])
  }

  /// Deletes every archive behind a grouped History row. Attempts all of
  /// them even if one fails; returns true only when every delete succeeded.
  @discardableResult
  public func delete(ids: [String]) -> Bool {
    var failed = 0
    for id in ids where !archiveDeleter.deleteArchive(id: id) {
      failed += 1
    }
    if failed > 0 {
      lastActionError = ids.count == 1
        ? "Delete failed — the daemon refused or the archive is already gone."
        : "Delete failed for \(failed) of \(ids.count) archives."
      if failed < ids.count {
        refresh()
      }
      return false
    }
    lastActionError = nil
    refresh()
    return true
  }

  /// Compacts the archive via the daemon — drops chat.db family, keeps
  /// recovered text + manifest. Returns the daemon's `CompactResult`.
  @discardableResult
  public func compact(id: String, force: Bool = false) -> CompactResult {
    compact(ids: [id], force: force)
  }

  /// Compacts every archive behind a grouped History row, summing the bytes
  /// reclaimed. `ok` only when every archive compacted.
  @discardableResult
  public func compact(ids: [String], force: Bool = false) -> CompactResult {
    compact(requests: ids.map { ($0, force) })
  }

  /// Compacts every compactable archive behind a History row. Each archive
  /// gets its own `force`: one that recovered nothing needs it, one that
  /// recovered text doesn't. A recovered row's failed retries would otherwise
  /// be refused by the daemon (`no_recovered_text`). The caller's confirmation
  /// alert is the consent for the forced ones.
  @discardableResult
  public func compact(group: HistoryGroup) -> CompactResult {
    compact(requests: group.entries.filter(\.isCompactable).map { ($0.id, !$0.recovered) })
  }

  private func compact(requests: [(id: String, force: Bool)]) -> CompactResult {
    var bytes: Int64 = 0
    var firstError: String?
    var failed = 0
    for (id, force) in requests {
      let result = archiveCompactor.compactArchive(id: id, force: force)
      if result.ok {
        bytes += result.bytesReclaimed
      } else {
        failed += 1
        firstError = firstError ?? result.errorMessage
      }
    }
    if failed == 0 {
      lastActionError = nil
      refresh()
      return CompactResult(ok: true, bytesReclaimed: bytes)
    }
    let message = firstError ?? "Compact failed."
    lastActionError = message
    if bytes > 0 {
      refresh()
    }
    return CompactResult(ok: false, bytesReclaimed: bytes, errorMessage: message)
  }

  public func clearActionError() {
    lastActionError = nil
  }

  private func mapState(_ raw: String) -> DaemonStatus {
    switch raw {
    case "watching":
      return .watching
    case "detecting":
      return .detecting
    case "idle":
      return .idle
    default:
      return .down
    }
  }
}
