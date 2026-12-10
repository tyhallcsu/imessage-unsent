import AppKit
import IMUMenuBarCore
import SwiftUI

struct HistoryWindow: View {
  @ObservedObject var model: MenuBarModel
  @State private var selectedGroup: HistoryGroup?
  @State private var loadedDetail: RecoveryDetail?
  @State private var loadError: String?
  @State private var compactAllStatus: String?

  @StateObject private var archiveStats = ArchiveStatsProviderObservable()
  @StateObject private var compactFlow: CompactAllCoordinator

  init(model: MenuBarModel, pendingDeepLink: PendingDeepLink) {
    self.model = model
    self.pendingDeepLink = pendingDeepLink
    _compactFlow = StateObject(wrappedValue: CompactAllCoordinator { [weak model] ids, force in
      guard let model else { return CompactBatchResult() }
      let result = await model.compactAllInBackground(ids: ids, force: force)
      return CompactBatchResult(ok: result.ok, failed: result.failed, bytesReclaimed: result.bytesReclaimed)
    })
  }

  /// Archive id requested via `imu://history/<id>` deep link. Set by
  /// `IMUMenuBarApp` via the `pendingArchiveId` shared box; on appear we
  /// pop it and open the matching detail sheet.
  @ObservedObject var pendingDeepLink: PendingDeepLink

  private let detailLoader: RecoveryDetailLoading = FileSystemRecoveryDetailLoader()

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      header
      summaryBar
      Divider()
      content
    }
    .frame(minWidth: 520, minHeight: 380)
    .searchable(text: $model.searchText, placement: .toolbar, prompt: "Search by name or handle")
    .onAppear {
      model.refreshInBackground()
      archiveStats.invalidateAll()
      handlePendingDeepLinkIfAny()
    }
    .onChange(of: pendingDeepLink.archiveId) { _ in
      handlePendingDeepLinkIfAny()
    }
    .onChange(of: model.recentEntries) { _ in
      // Deep link may have arrived before `refresh()` populated the entries;
      // re-try when the list lands.
      handlePendingDeepLinkIfAny()
    }
    .sheet(item: $selectedGroup, onDismiss: {
      loadedDetail = nil
      loadError = nil
      model.clearActionError()
    }) { group in
      RecoveryDetailView(
        model: model,
        group: group,
        detail: loadedDetail,
        loadError: loadError,
        dismiss: { selectedGroup = nil }
      )
    }
    .alert(
      compactAlertTitle,
      isPresented: compactPromptBinding,
      presenting: compactFlow.prompt
    ) { prompt in
      Button("Cancel", role: .cancel) { compactFlow.cancel() }
      switch prompt {
      case let .recovered(count):
        Button("Compact \(count)", role: .destructive) { compactFlow.confirm() }
      case .failed:
        Button("Delete snapshots", role: .destructive) { compactFlow.confirm() }
      }
    } message: { prompt in
      switch prompt {
      case let .recovered(count):
        Text("This drops the chat.db snapshot files from \(count) archives but keeps the recovered text + metadata. The action cannot be undone — recover.sh can no longer be re-run against compacted archives.")
      case let .failed(count, bytes):
        Text("\(count) archive\(count == 1 ? "" : "s") recovered nothing. Delete their database snapshots to free up to \(Self.formatBytes(bytes))? That is logical size; APFS clones share blocks, so the real space freed is usually less. This can't be undone.")
      }
    }
    .onChange(of: compactFlow.isRunning) { running in
      // Each compact step changes sizes on disk; recompute as soon as it lands.
      if !running { archiveStats.invalidateAll() }
    }
    .onChange(of: compactFlow.lastResult) { result in
      guard let result else { return }
      showCompactSummary(result)
    }
  }

  private var compactAlertTitle: String {
    switch compactFlow.prompt {
    case .failed: return "Delete snapshots of failed recoveries?"
    default: return "Compact all archives?"
    }
  }

  /// Read-only view of `compactFlow.prompt`. The Cancel/confirm buttons drive
  /// the coordinator; a dismissal that bypasses them (e.g. the window closing)
  /// is treated as Cancel — deferred one turn, so a confirm that already ran
  /// (and cleared the prompt) is never undone.
  private var compactPromptBinding: Binding<Bool> {
    Binding(
      get: { compactFlow.prompt != nil },
      set: { presented in
        guard !presented, let shown = compactFlow.prompt else { return }
        DispatchQueue.main.async {
          if compactFlow.prompt == shown {
            compactFlow.cancel()
          }
        }
      }
    )
  }

  private var compactPlan: CompactAllPlan {
    let stats = archiveStats.provider
    return CompactAllPlan(entries: model.recentEntries) { id in
      stats.stats(forArchiveId: id)?.bytes ?? 0
    }
  }

  private var compactCandidateCount: Int {
    model.recentEntries.filter(\.isCompactable).count
  }

  private static func formatBytes(_ bytes: Int64) -> String {
    let formatter = ByteCountFormatter()
    formatter.allowedUnits = [.useKB, .useMB, .useGB]
    formatter.countStyle = .file
    return formatter.string(fromByteCount: bytes)
  }

  private var header: some View {
    HStack {
      Text("Recovered Messages")
        .font(.headline)
      Spacer()
      Button {
        compactFlow.start(plan: compactPlan)
      } label: {
        if compactFlow.isRunning {
          HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text("Compacting…")
          }
        } else {
          Label("Compact all", systemImage: "archivebox")
        }
      }
      .disabled(compactCandidateCount == 0 || compactFlow.isRunning || compactFlow.prompt != nil)
      .help(compactCandidateCount == 0
            ? "Nothing to compact — every archive is already compacted."
            : "Drop snapshot files from \(compactCandidateCount) archives. Archives that recovered nothing are asked about separately.")
      Button {
        model.refreshInBackground()
        archiveStats.invalidateAll()
      } label: {
        Label("Refresh", systemImage: "arrow.clockwise")
      }
      .help("Refresh from daemon + recompute archive sizes")
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 12)
  }

  /// Storage stats summary bar between header and list. Surfaces total bytes
  /// + recovered/compacted/failed counts so users have a glance-level view of
  /// disk usage and recovery health.
  @ViewBuilder
  private var summaryBar: some View {
    // Total / Recovered / Not recoverable count unique unsends (retries of one
    // GUID are one event); Disk is an "up to" figure — clones share blocks (#190).
    let groups = model.recentGroups
    let aggregate = archiveStats.provider.aggregate(forArchiveIds: model.recentEntries.map { $0.id })
    let recovered = groups.filter { $0.recovered }.count
    let compacted = groups.filter { $0.isFullyCompacted }.count
    let notRecoverable = groups.filter { !$0.recovered }.count

    HStack(spacing: 16) {
      summaryItem(label: "Total", value: "\(groups.count)")
      summaryItem(label: "Disk (up to)", value: aggregate.humanSize,
                  help: "Up to \(aggregate.humanSize) logical: APFS clones share blocks with chat.db, so deleting archives usually frees less. Measure real space with df.")
      if recovered > 0 { summaryItem(label: "Recovered", value: "\(recovered)") }
      if compacted > 0 { summaryItem(label: "Compacted", value: "\(compacted)") }
      if notRecoverable > 0 { summaryItem(label: "Not recoverable", value: "\(notRecoverable)") }
      Spacer()
      if let status = compactAllStatus {
        Label(status, systemImage: "checkmark.circle")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
    .padding(.horizontal, 16)
    .padding(.bottom, 8)
  }

  private func summaryItem(label: String, value: String, help: String? = nil) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      Text(value).font(.callout).fontWeight(.semibold).monospacedDigit()
      Text(label).font(.caption2).foregroundStyle(.secondary)
    }
    .accessibilityElement(children: .combine)
    .help(help ?? "")
  }

  @ViewBuilder
  private var content: some View {
    let groups = model.filteredGroups
    if groups.isEmpty {
      emptyState
    } else {
      List(groups) { group in
        let entry = group.primary
        // Button (not onTapGesture) so rows are keyboard-activatable and
        // VoiceOver exposes them as actionable elements.
        Button {
          openDetail(for: group)
        } label: {
          RecoveryRowView(
            entry: entry,
            // Daemon-resolved first — see RecoveryDetailView / #179.
            displayName: entry.displayName
              ?? model.contactsResolver.displayName(forHandle: entry.handle),
            avatarImageData: model.contactsResolver.avatarImageData(forHandle: entry.handle),
            archiveStats: archiveStats.provider.aggregate(forArchiveIds: group.archiveIds),
            attemptCount: group.attemptCount,
            isFullyCompacted: group.isFullyCompacted
          )
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
      }
      .listStyle(.inset)
    }
  }

  private func showCompactSummary(_ result: CompactBatchResult) {
    let humanReclaimed = Self.formatBytes(result.bytesReclaimed)
    if result.failed == 0 {
      compactAllStatus = "Compacted \(result.ok) — reclaimed up to \(humanReclaimed)"
    } else {
      compactAllStatus = "Compacted \(result.ok), failed \(result.failed) — reclaimed up to \(humanReclaimed)"
    }
    Task { @MainActor in
      try? await Task.sleep(nanoseconds: 4_000_000_000)
      compactAllStatus = nil
    }
  }

  private var emptyState: some View {
    VStack(spacing: 8) {
      Image(systemName: model.recentEntries.isEmpty ? "tray" : "magnifyingglass")
        .font(.system(size: 36))
        .foregroundStyle(.tertiary)
      Text(emptyStateTitle)
        .foregroundStyle(.secondary)
      if model.status == .down {
        Text("Start imu-watcher to begin watching chat.db.")
          .font(.caption)
          .foregroundStyle(.tertiary)
        Button("Run Health Check…") {
          if let url = URL(string: "imu://doctor") {
            NSWorkspace.shared.open(url)
          }
        }
        .padding(.top, 4)
      } else if model.recentEntries.isEmpty {
        Text("Once someone unsends a message you'll see it here.")
          .font(.caption)
          .foregroundStyle(.tertiary)
      } else {
        Text("No recoveries match \"\(model.searchText)\".")
          .font(.caption)
          .foregroundStyle(.tertiary)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private var emptyStateTitle: String {
    if model.status == .down { return "Daemon is not running" }
    if model.recentEntries.isEmpty { return "No recoveries yet" }
    return "No matches"
  }

  private func openDetail(for group: HistoryGroup) {
    do {
      loadedDetail = try detailLoader.load(archiveDir: URL(fileURLWithPath: group.primary.archivePath, isDirectory: true))
      loadError = nil
    } catch {
      loadedDetail = nil
      loadError = error.localizedDescription
    }
    selectedGroup = group
  }

  /// If `pendingDeepLink.archiveId` is set, find the matching entry in
  /// `model.recentEntries` and open its detail. Clears the pending id so the
  /// same link doesn't re-fire on the next state change.
  private func handlePendingDeepLinkIfAny() {
    guard let id = pendingDeepLink.archiveId else { return }
    // The id may name any retry of a grouped unsend, not just the row's primary.
    guard let group = model.recentGroups.first(where: { $0.archiveIds.contains(id) }) else {
      // Entry isn't loaded yet (deep link may have arrived before refresh()
      // populated the list). Leave the id pending so onChange(recentEntries)
      // can retry when the data lands.
      return
    }
    pendingDeepLink.archiveId = nil
    openDetail(for: group)
  }
}

/// Shared mailbox so external triggers (notification clicks, deep links) can
/// hand a target archive id to the History window without taking a hard
/// dependency on its lifecycle.
@MainActor
public final class PendingDeepLink: ObservableObject {
  @Published public var archiveId: String?

  public init() {}
}
