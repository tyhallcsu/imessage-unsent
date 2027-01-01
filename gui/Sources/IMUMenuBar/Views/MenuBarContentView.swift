import AppKit
import SwiftUI
import IMUMenuBarCore

struct MenuBarContentView: View {
  @ObservedObject var model: MenuBarModel
  @ObservedObject var updates: UpdateCheckModel
  // Direct scene routing: the imu:// URL round-trip goes through Launch
  // Services, which is a silent no-op in unbundled dev builds and can route
  // to the WRONG copy when two installs share the bundle id. The URL scheme
  // stays for external events (notification clicks, terminal).
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    VStack {
      Label(model.status.menuTitle, systemImage: statusImage)

      // Silent-failure guard: recovery being broken must be visible on the
      // primary surface, not buried in Settings (FDA loss is the #1 field
      // failure after a daemon rebuild changes its code identity).
      if model.status == .down {
        Button {
          openWindow(id: "doctor")
        } label: {
          Label("Daemon not running — run Health Check", systemImage: "exclamationmark.triangle.fill")
        }
      } else if model.fullDiskAccessDenied {
        Button {
          openWindow(id: "settings")
        } label: {
          Label("Full Disk Access needed — recovery is paused", systemImage: "lock.trianglebadge.exclamationmark")
        }
      }

      // Opening the release page is the only action: no download, no install.
      if let update = updates.availableUpdate {
        Button {
          NSWorkspace.shared.open(update.htmlURL)
        } label: {
          Label("Update available: \(update.displayVersion)", systemImage: "arrow.down.circle")
        }
      }

      Divider()

      if model.recentRecoveries.isEmpty {
        Text("No recent recoveries")
          .foregroundStyle(.secondary)
      } else {
        ForEach(model.recentRecoveries.prefix(5)) { recovery in
          Button {
            openWindow(id: "history")
          } label: {
            VStack(alignment: .leading) {
              Text(recovery.title)
                .lineLimit(1)
              Text(recovery.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
          }
          .contextMenu {
            Button("Reveal in Finder") {
              NSWorkspace.shared.open(recovery.archiveURL)
            }
          }
        }
      }

      Divider()

      Button("Open History") {
        openWindow(id: "history")
      }
      Button("Health Check…") {
        openWindow(id: "doctor")
      }
      Button("Open Settings") {
        openWindow(id: "settings")
      }
      .keyboardShortcut(",", modifiers: .command)

      Divider()

      Button("Check for Updates…") {
        Task { @MainActor in
          presentUpdateResult(await updates.checkNow())
        }
      }
      .disabled(updates.isChecking)
      Button("About iMessage Unsent…") {
        openWindow(id: "about")
      }
      Button("Quit") {
        NSApp.terminate(nil)
      }
      .keyboardShortcut("q", modifiers: .command)
    }
  }

  private func presentUpdateResult(_ result: ManualCheckResult) {
    NSApp.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.messageText = result.message
    if let release = result.release {
      alert.informativeText = "Open the release page to download it. Nothing is installed automatically."
      alert.addButton(withTitle: "Open Release Page")
      alert.addButton(withTitle: "Later")
      if alert.runModal() == .alertFirstButtonReturn {
        NSWorkspace.shared.open(release.htmlURL)
      }
    } else {
      if let hint = result.hint {
        alert.informativeText = hint
      }
      alert.addButton(withTitle: "OK")
      alert.runModal()
    }
  }

  private var statusImage: String {
    switch model.status {
    case .idle:
      return "circle"
    case .watching:
      return "checkmark.circle"
    case .detecting:
      return "arrow.triangle.2.circlepath.circle"
    case .down:
      return "xmark.octagon"
    }
  }
}
