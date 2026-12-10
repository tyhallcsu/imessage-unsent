import AppKit
import IMUMenuBarCore
import SwiftUI

struct RecoveryRowView: View {
  let entry: ArchiveHistoryEntryDTO
  let displayName: String?
  let avatarImageData: Data?
  let archiveStats: ArchiveStatsProvider.Stats?
  /// Archives behind this row (retries of one unsend share a GUID). `archiveStats`
  /// is already summed across all of them.
  let attemptCount: Int
  /// Every archive behind the row is compacted or slimmed.
  let isFullyCompacted: Bool

  init(
    entry: ArchiveHistoryEntryDTO,
    displayName: String?,
    avatarImageData: Data?,
    archiveStats: ArchiveStatsProvider.Stats? = nil,
    attemptCount: Int = 1,
    isFullyCompacted: Bool? = nil
  ) {
    self.entry = entry
    self.displayName = displayName
    self.avatarImageData = avatarImageData
    self.archiveStats = archiveStats
    self.attemptCount = attemptCount
    self.isFullyCompacted = isFullyCompacted ?? !entry.isCompactable
  }

  var body: some View {
    HStack(alignment: .top, spacing: 12) {
      avatar
        .frame(width: 36, height: 36)

      VStack(alignment: .leading, spacing: 4) {
        Text(titleLine)
          .lineLimit(2)
          .truncationMode(.tail)
          .font(.body)
        HStack(spacing: 6) {
          Text(displayName ?? entry.handle)
            .font(.caption)
            .foregroundStyle(.secondary)
          Text("·")
            .foregroundStyle(.tertiary)
          Text(Self.relativeTimeString(from: entry.detectedAt))
            .font(.caption)
            .foregroundStyle(.secondary)
          if let archiveStats {
            Text("·")
              .foregroundStyle(.tertiary)
            Text(archiveStats.humanSize)
              .font(.caption)
              .foregroundStyle(.secondary)
              .help("Archive size on disk, up to \(archiveStats.bytes) bytes (logical) across \(archiveStats.fileCount) files; APFS clones share blocks, so deleting it usually frees less")
          }
          if attemptCount > 1 {
            Text("·")
              .foregroundStyle(.tertiary)
            chip("\(attemptCount) attempts")
              .help("The daemon archived this unsend \(attemptCount) times. Size, Delete and Compact cover every attempt.")
          }
          if isFullyCompacted {
            Text("·")
              .foregroundStyle(.tertiary)
            chip(entry.isSlimmed ? "Slimmed" : "Compacted")
              .help("Snapshot files dropped to reclaim disk space; recovered text retained.")
          }
        }
      }

      Spacer()
      statusBadge
    }
    .padding(.vertical, 4)
    .contentShape(Rectangle())
    // One element per row for VoiceOver: "message, sender, time, status"
    // instead of five separate stops.
    .accessibilityElement(children: .combine)
  }

  private var titleLine: String {
    entry.historyTitle
  }

  private func chip(_ label: String) -> some View {
    Text(label)
      .font(.caption2)
      .foregroundStyle(.secondary)
      .padding(.horizontal, 4)
      .padding(.vertical, 1)
      .background(RoundedRectangle(cornerRadius: 3).fill(.quaternary))
  }

  @ViewBuilder
  private var avatar: some View {
    if let data = avatarImageData, let nsImage = NSImage(data: data) {
      Image(nsImage: nsImage)
        .resizable()
        .scaledToFill()
        .clipShape(Circle())
        .accessibilityHidden(true)
    } else {
      ZStack {
        Circle().fill(Color.accentColor.opacity(0.18))
        Text(Self.initials(displayName: displayName, handle: entry.handle))
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(Color.accentColor)
      }
    }
  }

  @ViewBuilder
  private var statusBadge: some View {
    if entry.recovered {
      Label("Recovered", systemImage: "checkmark.circle.fill")
        .labelStyle(.iconOnly)
        .foregroundStyle(.green)
        .help("Recovered")
    } else {
      Label("Not recoverable", systemImage: "exclamationmark.triangle.fill")
        .labelStyle(.iconOnly)
        .foregroundStyle(.orange)
        .help(badgeTooltip)
    }
  }

  private var badgeTooltip: String {
    if let category = entry.failureCategory {
      if let hint = category.actionableHint {
        return "\(category.displayMessage)\n\n\(hint)"
      }
      return category.displayMessage
    }
    return entry.error ?? "Not recoverable"
  }

  static func initials(displayName: String?, handle: String) -> String {
    if let name = displayName?.trimmingCharacters(in: .whitespaces), !name.isEmpty {
      let parts = name.split(separator: " ").prefix(2)
      let chars = parts.compactMap { $0.first.map { String($0) } }
      if !chars.isEmpty {
        return chars.joined().uppercased()
      }
    }
    let trimmed = handle.trimmingCharacters(in: CharacterSet(charactersIn: "+ "))
    if let last = trimmed.suffix(2).first {
      return String(last) + String(trimmed.last ?? Character("?"))
    }
    return "??"
  }

  static func relativeTimeString(from iso: String, now: Date = Date()) -> String {
    guard let date = Self.isoFormatter.date(from: iso) else { return iso }
    let formatter = RelativeDateTimeFormatter()
    formatter.unitsStyle = .short
    return formatter.localizedString(for: date, relativeTo: now)
  }

  private static let isoFormatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    return formatter
  }()
}
