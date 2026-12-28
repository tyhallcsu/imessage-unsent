import AppKit
import IMUMenuBarCore
import SwiftUI

struct RecoveryDetailView: View {
  @ObservedObject var model: MenuBarModel
  let entry: ArchiveHistoryEntryDTO
  /// Every archive behind the History row (retries of one unsend). Delete and
  /// Compact act on all of them; the rest of the sheet shows `entry`.
  let group: HistoryGroup
  let dismiss: () -> Void

  @StateObject private var retryModel: IPhoneBackupRetryModel
  @StateObject private var rerunModel: ArchiveRerunModel
  @State private var currentDetail: RecoveryDetail?
  @State private var currentLoadError: String?

  @State private var showingDeleteConfirmation = false
  @State private var showingCompactConfirmation = false
  /// The `entry` param is an immutable snapshot; without this, a successful
  /// Compact leaves the chip missing, the Compact button enabled, and the
  /// iPhone-backup retry pointed at snapshots that no longer exist.
  @State private var didCompact = false
  @State private var copyConfirmation: String?
  @State private var compactStatus: String?

  init(
    model: MenuBarModel,
    group: HistoryGroup,
    detail: RecoveryDetail?,
    loadError: String?,
    dismiss: @escaping () -> Void,
    retryRunner: IPhoneBackupRetryRunning = IPhoneBackupRetryRunner(),
    rerunner: ArchiveRerunning = DaemonArchiveRerunner()
  ) {
    self.model = model
    self.entry = group.primary
    self.group = group
    self.dismiss = dismiss
    _currentDetail = State(initialValue: detail)
    _currentLoadError = State(initialValue: loadError)
    _retryModel = StateObject(wrappedValue: IPhoneBackupRetryModel(runner: retryRunner))
    _rerunModel = StateObject(wrappedValue: ArchiveRerunModel(rerunner: rerunner))
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      header
      Divider()
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          recoveredTextBlock
          metadataBlock
        }
        .padding(20)
      }
      Divider()
      footer
    }
    .frame(minWidth: 520, minHeight: 420)
    .alert("Delete archive?", isPresented: $showingDeleteConfirmation) {
      Button("Cancel", role: .cancel) {}
      Button("Delete", role: .destructive) {
        if model.delete(ids: group.archiveIds) {
          dismiss()
        }
      }
    } message: {
      Text(group.attemptCount > 1
           ? "This permanently removes all \(group.attemptCount) archive directories for this unsend and their snapshot files. The original chat.db is not touched."
           : "This permanently removes the archive directory and its snapshot files. The original chat.db is not touched.")
    }
    .alert(entry.recovered ? "Compact archive?" : "Delete database snapshots?", isPresented: $showingCompactConfirmation) {
      Button("Cancel", role: .cancel) {}
      Button(entry.recovered ? "Compact" : "Delete snapshots", role: .destructive) {
        // Archives with no recovered text (incl. a recovered row's failed
        // retries) are only compactable with force; this alert confirms it.
        let result = model.compact(group: group)
        if result.ok {
          didCompact = true
          let mb = Double(result.bytesReclaimed) / 1_000_000
          compactStatus = String(format: "Compacted — reclaimed up to %.1f MB", mb)
        } else {
          compactStatus = "Compact failed: \(result.errorMessage ?? "unknown error")"
        }
        Task { @MainActor in
          try? await Task.sleep(nanoseconds: 2_500_000_000)
          compactStatus = nil
        }
      }
    } message: {
      Text(entry.recovered
           ? "This drops the chat.db snapshot files but keeps the recovered text and metadata. The recovered message will still appear in History; the underlying chat.db copy is gone forever."
           : "Nothing was recovered from this unsend. Deleting its database snapshots frees the space but rules out any later retry. This can't be undone.")
    }
  }

  private var compactableIds: [String] {
    group.entries.filter(\.isCompactable).map(\.id)
  }

  private var isCompacted: Bool {
    compactableIds.isEmpty || didCompact
  }

  /// `isCompacted` also covers slimmed archives, which still hold the WAL a
  /// re-run scans. This is only the "nothing left at all" state.
  private var isFullyCompacted: Bool {
    entry.isCompacted || didCompact
  }

  private var header: some View {
    HStack(alignment: .firstTextBaseline) {
      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 6) {
          // Daemon-resolved first: on an ad-hoc build the local CNContactStore
          // path can never be authorised, so it would always return nil (#179).
          Text(entry.displayName
               ?? model.contactsResolver.displayName(forHandle: entry.handle)
               ?? entry.handle)
            .font(.title3)
            .fontWeight(.semibold)
          if isCompacted {
            Text("Compacted")
              .font(.caption2)
              .foregroundStyle(.secondary)
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(RoundedRectangle(cornerRadius: 4).fill(.quaternary))
              .help("Snapshot files dropped to reclaim disk space; recovered text retained.")
          }
        }
        Text(entry.handle)
          .font(.caption)
          .foregroundStyle(.secondary)
          .textSelection(.enabled)
      }
      Spacer()
      Button(role: .cancel) { dismiss() } label: {
        Image(systemName: "xmark.circle.fill")
          .font(.title2)
          .foregroundStyle(.secondary)
      }
      .buttonStyle(.plain)
      .keyboardShortcut(.cancelAction)
      .help("Close")
      .accessibilityLabel("Close")
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 14)
  }

  @ViewBuilder
  private var recoveredTextBlock: some View {
    if let text = currentDetail?.recoveredText ?? entry.text, !text.isEmpty {
      VStack(alignment: .leading, spacing: 6) {
        Text("Recovered text")
          .font(.caption)
          .foregroundStyle(.secondary)
        Text(text)
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(12)
          .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))
      }
    } else {
      VStack(alignment: .leading, spacing: 6) {
        Text(notRecoverableHeader)
          .font(.caption)
          .foregroundStyle(.secondary)
        VStack(alignment: .leading, spacing: 8) {
          Text(notRecoverableMessage)
            .textSelection(.enabled)
            .foregroundStyle(.primary)
          if let hint = notRecoverableHint {
            Text(hint)
              .font(.caption)
              .foregroundStyle(.secondary)
              .textSelection(.enabled)
          }
          if shouldShowIPhoneBackupRetry {
            HStack(alignment: .center, spacing: 10) {
              Button {
                rerunRecovery()
              } label: {
                Label("Re-run recovery", systemImage: "arrow.clockwise")
              }
              // Works on slimmed archives too (WAL-only); only a fully
              // compacted archive has nothing left to scan.
              .disabled(rerunModel.isRunning || retryModel.isRunning || isFullyCompacted)
              .help(isFullyCompacted
                    ? "Re-run unavailable: this archive's snapshots were deleted"
                    : "Run the current recover.sh again on this archive's saved WAL and snapshots.")
              Button {
                retryFromIPhoneBackup()
              } label: {
                Label("Try iPhone backup", systemImage: "iphone")
              }
              // A slimmed archive has no chat.db; recover.sh would take a fresh
              // full copy of the live database to rebuild it.
              .disabled(retryModel.isRunning || rerunModel.isRunning || isCompacted || entry.isSlimmed)
              .help(isCompacted
                    ? "Retry unavailable after compaction"
                    : entry.isSlimmed
                      ? "Retry unavailable: the chat.db snapshot was removed after recovery failed"
                      : "Re-run recover.sh against iPhone backups only.")
            }
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.08)))
      }
    }
  }

  private var failureCategory: RecoveryFailureCategory? {
    currentDetail?.failureCategory ?? entry.failureCategory
  }

  private var notRecoverableHeader: String {
    if let category = failureCategory {
      return "Not recoverable — \(category.rawValue)"
    }
    return "Not recoverable"
  }

  private var notRecoverableMessage: String {
    if let category = failureCategory {
      return category.displayMessage
    }
    return currentDetail?.recoveryError ?? entry.error ?? "(no text recovered)"
  }

  private var notRecoverableHint: String? {
    failureCategory?.actionableHint
  }

  private var metadataBlock: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Details")
        .font(.caption)
        .foregroundStyle(.secondary)
      VStack(alignment: .leading, spacing: 6) {
        metadataRow("Handle", entry.handle)
        metadataRow("Row ID", String(entry.rowid))
        if let currentDetail {
          metadataRow("GUID", currentDetail.guid)
        }
        metadataRow("Read before unsend", readBeforeUnsendText)
        if let receipt = currentDetail?.readReceipt {
          metadataRow("Delivery", receipt.deliverySummary)
        }
        metadataRow("Detected at", entry.detectedAt)
        metadataRow("Archive ID", entry.id)
        metadataRow("Archive path", entry.archivePath)
        if let currentDetail, !currentDetail.snapshotFiles.isEmpty {
          metadataRow("Snapshot files", currentDetail.snapshotFiles.joined(separator: ", "))
        }
        if let currentLoadError {
          metadataRow("Load warning", currentLoadError)
        }
      }
      .padding(12)
      .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))
    }
  }

  /// Archives written before the daemon recorded receipt state have no block
  /// at all — that reads as "unknown", never "no".
  private var readBeforeUnsendText: String {
    guard let detail = currentDetail else {
      // A failed manifest load is a different unknown from a legacy archive.
      return "Unknown — archive details could not be loaded"
    }
    return detail.readReceipt?.summary
      ?? "Unknown — this archive predates read-receipt capture"
  }

  private func metadataRow(_ label: String, _ value: String) -> some View {
    HStack(alignment: .top, spacing: 8) {
      Text(label)
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(width: 110, alignment: .leading)
      Text(value)
        .font(.system(.caption, design: .monospaced))
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private var footer: some View {
    HStack {
      if let confirmation = copyConfirmation {
        Label(confirmation, systemImage: "checkmark")
          .foregroundStyle(.secondary)
          .font(.caption)
      } else if let status = compactStatus {
        Label(status, systemImage: "archivebox")
          .foregroundStyle(.secondary)
          .font(.caption)
      } else if let actionError = model.lastActionError {
        // A failed delete/compact must not be silent — the button otherwise
        // appears to do nothing (the sheet only dismisses on success).
        Label(actionError, systemImage: "exclamationmark.triangle.fill")
          .foregroundStyle(.orange)
          .font(.caption)
          .lineLimit(2)
      } else if let statusText = rerunModel.statusMessage,
                let statusImage = rerunModel.statusSystemImage {
        retryStatusChip(text: statusText, systemImage: statusImage)
      } else if let statusText = retryModel.statusMessage,
                let statusImage = retryModel.statusSystemImage {
        retryStatusChip(text: statusText, systemImage: statusImage)
      }
      Spacer()
      Button {
        copyRecoveredText()
      } label: {
        Label("Copy text", systemImage: "doc.on.doc")
      }
      .disabled((currentDetail?.recoveredText ?? entry.text)?.isEmpty != false)
      Button {
        NSWorkspace.shared.open(URL(fileURLWithPath: entry.archivePath, isDirectory: true))
      } label: {
        Label("Open archive", systemImage: "folder")
      }
      Button {
        showingCompactConfirmation = true
      } label: {
        Label("Compact", systemImage: "archivebox")
      }
      .disabled(isCompacted)
      .help(isCompacted
            ? "Already compacted"
            : (entry.recovered
               ? "Drop snapshot files; keep recovered text + manifest."
               : "Delete snapshot files to free space; nothing was recovered."))
      Button(role: .destructive) {
        showingDeleteConfirmation = true
      } label: {
        Label("Delete", systemImage: "trash")
      }
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 12)
  }

  private func copyRecoveredText() {
    let text = currentDetail?.recoveredText ?? entry.text ?? ""
    guard !text.isEmpty else { return }
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    pasteboard.setString(text, forType: .string)
    copyConfirmation = "Copied to clipboard"
    Task { @MainActor in
      try? await Task.sleep(nanoseconds: 1_500_000_000)
      copyConfirmation = nil
    }
  }

  private var shouldShowIPhoneBackupRetry: Bool {
    !(currentDetail?.recovered ?? entry.recovered)
  }

  private func retryFromIPhoneBackup() {
    let archiveDir = URL(fileURLWithPath: entry.archivePath, isDirectory: true)
    Task { @MainActor in
      if let reloadedDetail = await retryModel.retry(
        archiveDir: archiveDir,
        handle: entry.handle,
        rowid: entry.rowid
      ) {
        currentDetail = reloadedDetail
        currentLoadError = nil
        model.refreshInBackground()
      }
    }
  }

  private func rerunRecovery() {
    let archiveDir = URL(fileURLWithPath: entry.archivePath, isDirectory: true)
    let id = entry.id
    Task { @MainActor in
      if let reloadedDetail = await rerunModel.rerun(id: id, archiveDir: archiveDir) {
        currentDetail = reloadedDetail
        currentLoadError = nil
      }
      model.refreshInBackground()
    }
  }

  private func retryStatusChip(text: String, systemImage: String) -> some View {
    Label(text, systemImage: systemImage)
      .font(.caption)
      .foregroundStyle(.secondary)
      .padding(.horizontal, 8)
      .padding(.vertical, 4)
      .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))
  }
}
