import MWPKit
import SwiftUI

/// One line saying how this device's sync is going ("Synced just now", "Waiting for the
/// internet", …) with a matching symbol.
struct SyncStatusView: View {
  let status: SyncStatus
  let now: Date
  @Environment(\.palette) private var palette

  var body: some View {
    HStack(spacing: 14) {
      Group {
        if status == .syncing {
          ProgressView().tint(palette.inkSoft)
        } else {
          Image(systemName: symbol)
            .font(.system(size: 22, weight: .semibold))
            .foregroundStyle(tint)
        }
      }
      .frame(width: 40)
      .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(status.statusText(now: now))
          .font(.sans(17, .bold, .headline))
          .foregroundStyle(palette.ink)
          .accessibilityIdentifier("sync.status")
        if let detail {
          Text(detail)
            .font(.sans(14, .regular, .subheadline))
            .foregroundStyle(palette.inkSoft)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 12)
    .frame(minHeight: 68)
    .accessibilityElement(children: .combine)
  }

  private var symbol: String {
    switch status {
    case .unknown: "hourglass"
    case .notConnected: "link"
    case .idle: "checkmark.circle.fill"
    case .syncing: "arrow.triangle.2.circlepath"
    case .offline: "wifi.slash"
    case .disconnected: "exclamationmark.triangle.fill"
    case .error: "exclamationmark.circle.fill"
    }
  }

  private var tint: Color {
    switch status {
    case .idle: palette.firefly
    case .disconnected, .error: palette.berry
    default: palette.inkSoft
    }
  }

  private var detail: String? {
    switch status {
    case .notConnected: "Connect to share listeners and places with your family's other devices."
    case .disconnected: "Its listeners and places are still here. Reconnect with a new code."
    case .offline: "Changes are kept and sent when the internet is back."
    case .unknown: "Unlock this device to check."
    default: nil
    }
  }
}

/// The Family tab's sync section: status, then Connect (not paired), or Sync now / Add a
/// device / Disconnect (paired), or Reconnect / Disconnect (revoked). Changes need the
/// grown-up check; "Sync now" doesn't.
struct SyncSection: View {
  let unlocked: Bool
  let now: Date
  var connect: () -> Void
  var addDevice: () -> Void
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @State private var confirmDisconnect = false
  @State private var showingStuck = false
  /// Set by the stuck-change sheet; acted on once it has gone (one sheet at a time).
  @State private var reconnectAfterStuck = false

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      SectionHeader(title: "Family sync")
      VStack(spacing: 0) {
        if app.sync.stuckOp != nil {
          Button {
            showingStuck = true
          } label: {
            HStack(spacing: 0) {
              SyncStatusView(status: app.sync.status, now: now)
              Image(systemName: "chevron.right")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(palette.inkSoft)
                .padding(.trailing, 16)
                .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityHint("Shows how to reconnect this device")
          .accessibilityIdentifier("sync.stuck")
        } else {
          SyncStatusView(status: app.sync.status, now: now)
        }
        switch app.sync.status {
        case .notConnected:
          divider
          row("Connect this device", systemImage: "qrcode.viewfinder", gated: true, id: "connect") {
            connect()
          }
        case .disconnected:
          divider
          row("Reconnect", systemImage: "qrcode.viewfinder", gated: true, id: "reconnect") {
            connect()
          }
          divider
          disconnectRow
        case .unknown:
          divider
          syncNowRow
        case .idle, .syncing, .offline, .error:
          divider
          syncNowRow
          divider
          row("Add a device", systemImage: "plus.circle", gated: true, id: "addDevice") {
            addDevice()
          }
          divider
          disconnectRow
        }
      }
      .background(RoundedRectangle(cornerRadius: 24).fill(palette.surface))
      .clipShape(RoundedRectangle(cornerRadius: 24))
    }
    .sheet(isPresented: $showingStuck, onDismiss: reconnectIfAsked) {
      StuckChangeView(unlocked: unlocked) {
        reconnectAfterStuck = true
        showingStuck = false
      }
    }
    .confirmationDialog(
      "Disconnect this device?", isPresented: $confirmDisconnect, titleVisibility: .visible
    ) {
      Button("Disconnect", role: .destructive) {
        Task { await app.disconnectSync() }
      }
    } message: {
      Text(
        "This device stops syncing with your family. Its listeners and places stay here; the "
          + "family's other devices keep theirs. If this device then joins a different family, "
          + "they are removed from it first.")
    }
  }

  /// Renews the connection: forget the credentials (listeners, places and queued changes stay
  /// on the device), then Connect, whose pairing sends everything under the new device id.
  private func reconnectIfAsked() {
    guard reconnectAfterStuck else { return }
    reconnectAfterStuck = false
    Task {
      await app.disconnectSync()
      connect()
    }
  }

  private var syncNowRow: some View {
    row(
      "Sync now", systemImage: "arrow.triangle.2.circlepath", gated: false, id: "syncNow",
      disabled: app.sync.status == .syncing
    ) {
      Task { await app.sync.syncNow() }
    }
  }

  private var disconnectRow: some View {
    row(
      "Disconnect this device", systemImage: "xmark.circle", gated: true, id: "disconnect",
      destructive: true
    ) {
      confirmDisconnect = true
    }
  }

  private var divider: some View {
    Rectangle().fill(palette.line).frame(height: 1).padding(.leading, 16)
  }

  private func row(
    _ title: String, systemImage: String, gated: Bool, id: String, destructive: Bool = false,
    disabled: Bool = false, action: @escaping () -> Void
  ) -> some View {
    let enabled = (!gated || unlocked) && !disabled && !app.isPairing
    return Button(action: action) {
      Label(title, systemImage: systemImage)
        .font(.sans(17, .semibold))
        .foregroundStyle(destructive ? palette.berry : palette.ink)
        .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
        .padding(.horizontal, 16)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(!enabled)
    .opacity(enabled ? 1 : 0.5)
    .accessibilityIdentifier("sync.\(id)")
    .accessibilityHint(gated && !unlocked ? "Unlock changes above first" : "")
  }
}

/// Details for `SyncEngine.stuckOp`: the family service refuses this device's changes as
/// another device's, so none can be sent until the connection is renewed. A grown-up can
/// reconnect; local listeners, places and queued changes stay and are sent once connected.
struct StuckChangeView: View {
  let unlocked: Bool
  var reconnect: () -> Void
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 20) {
          Text("Reconnect this device")
            .font(.serif(30, .title))
            .foregroundStyle(palette.ink)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
          Text(SyncStatus.stuckDetailText)
            .font(.sans(17))
            .foregroundStyle(palette.inkSoft)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("stuck.detail")
          Text(
            "Your family's service no longer recognises this device's changes. Reconnect with "
              + "a new code from a connected phone; changes made here are sent once it's done.")
            .font(.sans(17))
            .foregroundStyle(palette.inkSoft)
            .fixedSize(horizontal: false, vertical: true)
          if let stuck = app.sync.stuckOp {
            Text("Refused with “\(stuck.code)”.")
              .font(.sans(14))
              .foregroundStyle(palette.inkSoft)
          }
          Button(action: reconnect) {
            PillLabel(title: "Reconnect this device", systemImage: "qrcode.viewfinder")
          }
          .buttonStyle(SquishButtonStyle())
          .disabled(!unlocked)
          .opacity(unlocked ? 1 : 0.5)
          .accessibilityIdentifier("stuck.reconnect")
          .accessibilityHint(unlocked ? "" : "Unlock changes in Family first")
          if !unlocked {
            Text("Unlock changes in Family first.")
              .font(.sans(15))
              .foregroundStyle(palette.inkSoft)
          }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
      }
      .background(palette.bg.ignoresSafeArea())
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Close") { dismiss() }
        }
      }
    }
  }
}
