import Foundation

/// One History row: every archive the daemon wrote for the same message GUID.
///
/// A daemon bug archived each failed unsend three times, so existing installs
/// have runs of archives sharing one GUID. Showing them as one row keeps the
/// list (and the "Total" / "Not recoverable" counts) about events, while
/// delete/compact still act on every archive behind the row.
public struct HistoryGroup: Identifiable, Equatable {
  /// The row's representative archive: the newest one that recovered text,
  /// else the newest one. Preferring a recovered attempt keeps a successful
  /// retry from being hidden behind a newer failed one.
  public let primary: ArchiveHistoryEntryDTO
  /// Every archive in the group, newest first. Always contains `primary`.
  public let entries: [ArchiveHistoryEntryDTO]

  public var id: String { primary.id }
  public var archiveIds: [String] { entries.map(\.id) }
  public var attemptCount: Int { entries.count }
  public var recovered: Bool { primary.recovered }

  /// Every archive has had its snapshots dropped (compacted or slimmed).
  public var isFullyCompacted: Bool { entries.allSatisfy { !$0.isCompactable } }

  public init(primary: ArchiveHistoryEntryDTO, entries: [ArchiveHistoryEntryDTO]) {
    self.primary = primary
    self.entries = entries
  }

  /// Groups entries by GUID, preserving the input order of each group's first
  /// (newest) appearance. Entries without a GUID — older daemons — stay single.
  public static func group(_ entries: [ArchiveHistoryEntryDTO]) -> [HistoryGroup] {
    var order: [String] = []
    var buckets: [String: [ArchiveHistoryEntryDTO]] = [:]
    for entry in entries {
      let key: String
      if let guid = entry.guid, !guid.isEmpty {
        key = "guid:" + guid
      } else {
        key = "id:" + entry.id
      }
      if buckets[key] == nil {
        order.append(key)
      }
      buckets[key, default: []].append(entry)
    }
    return order.compactMap { key in
      // Archive ids are "<UTC timestamp>-<rowid>", so lexical order is age order.
      guard let members = buckets[key]?.sorted(by: { $0.id > $1.id }),
            let newest = members.first else {
        return nil
      }
      let primary = members.first(where: \.recovered) ?? newest
      return HistoryGroup(primary: primary, entries: members)
    }
  }
}
