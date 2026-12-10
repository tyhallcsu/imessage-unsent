import Foundation

/// Mirror of the daemon's `DaemonConfig` for the subset the menu bar settings
/// pane edits or displays. Field names and TOML keys match the daemon's parser
/// so round-trips between the two are lossless.
public struct SettingsConfig: Equatable {
  public var logLevel: String
  public var dataDir: String
  public var archiveRetention: Int
  /// Not editable in the Settings pane, but mirrored so a GUI save does not delete
  /// it. `ConfigFileStore.serialize` rewrites the whole file, so any daemon key the
  /// GUI does not model is silently dropped — which would have reset the #160
  /// backfill escape hatch the moment a user toggled an unrelated setting.
  public var monitoringGraceSeconds: Int
  /// Mirrored for the same reason: `keep_failed_snapshots` /
  /// `auto_compact_recovered` / `min_free_disk_gb` / `archive_max_bytes` /
  /// `archive_max_age_days` are daemon-only knobs that a GUI save must not reset.
  public var keepFailedSnapshots: Bool
  public var autoCompactRecovered: Bool
  public var minFreeDiskGB: Int
  public var archiveMaxBytes: Int64
  public var archiveMaxAgeDays: Int
  public var notifications: SettingsNotifications
  public var experimental: SettingsExperimental

  public init(
    logLevel: String = "info",
    dataDir: String = "~/Library/Application Support/imessage-unsent",
    archiveRetention: Int = 25,
    monitoringGraceSeconds: Int = 300,
    keepFailedSnapshots: Bool = false,
    autoCompactRecovered: Bool = true,
    minFreeDiskGB: Int = 5,
    archiveMaxBytes: Int64 = 5 * 1024 * 1024 * 1024,
    archiveMaxAgeDays: Int = 30,
    notifications: SettingsNotifications = SettingsNotifications(),
    experimental: SettingsExperimental = SettingsExperimental()
  ) {
    self.logLevel = logLevel
    self.dataDir = dataDir
    self.archiveRetention = archiveRetention
    self.monitoringGraceSeconds = monitoringGraceSeconds
    self.keepFailedSnapshots = keepFailedSnapshots
    self.autoCompactRecovered = autoCompactRecovered
    self.minFreeDiskGB = minFreeDiskGB
    self.archiveMaxBytes = archiveMaxBytes
    self.archiveMaxAgeDays = archiveMaxAgeDays
    self.notifications = notifications
    self.experimental = experimental
  }
}

public struct SettingsNotifications: Equatable {
  public var show: Bool
  public var previewChars: Int
  public var webhook: String
  public var webhookSigningSecret: String

  public init(
    show: Bool = true,
    previewChars: Int = 80,
    webhook: String = "",
    webhookSigningSecret: String = ""
  ) {
    self.show = show
    self.previewChars = previewChars
    self.webhook = webhook
    self.webhookSigningSecret = webhookSigningSecret
  }

  /// True when the webhook URL would carry recovered message text over
  /// cleartext HTTP. The Settings pane warns on this; it is a warning, not a
  /// hard block, because localhost/dev endpoints are legitimate.
  public static func isInsecureWebhookURL(_ raw: String) -> Bool {
    raw.trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
      .hasPrefix("http://")
  }
}

public struct SettingsExperimental: Equatable {
  /// Read-only mirror of the daemon's `experimental.restore_mode`. The GUI
  /// surfaces this as a status indicator only; toggling it from the UI is
  /// gated behind the consent flow tracked in issue #16.
  public var restoreMode: Bool

  public init(restoreMode: Bool = false) {
    self.restoreMode = restoreMode
  }
}

/// Allowed values for `archive_retention` exposed in the dropdown UI.
public let settingsRetentionChoices: [Int] = [10, 25, 50, 100, 250, 1000]
