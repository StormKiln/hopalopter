import Foundation

/// Why a sync was requested. Only `.manual` changes behaviour (it reports a locked Keychain and
/// retries a device the server has disconnected); the rest are for diagnostics.
public enum SyncReason: Sendable, Equatable {
  case launch, foreground, networkRegained, playing, savePoint, profileEdit, manual, paired
}

public enum SyncStatus: Sendable, Equatable {
  /// Not known yet: the Keychain could not be read (for example before first unlock).
  case unknown
  /// No credentials: this device has never been paired (or was disconnected locally).
  case notConnected
  /// Paired; `lastSyncedAt` is the last successful exchange with the server, if any.
  case idle(lastSyncedAt: Date?)
  case syncing
  /// Network unreachable after every retry; the next trigger tries again.
  case offline
  /// The server answered 401: the token was revoked. Local data is kept.
  case disconnected
  /// User-facing text.
  case error(String)

  public static let unreachableText = "Can't reach the family service"
  public static let failedText = "Couldn't sync with the family service"
  public static let lockedText = "Unlock this device to sync"
  /// The server refuses our own changes as another device's (`SyncEngine.stuckOp`): the
  /// connection must be renewed (disconnect, keeping local data, then connect again).
  public static let stuckText = "This device needs to reconnect. Tap to see details."
  public static let stuckDetailText =
    "This device's connection needs to be renewed. Your listeners and places are safe on this "
    + "device."

  /// The status line shown in the Family tab.
  public func statusText(now: Date) -> String {
    switch self {
    case .unknown: return "Checking…"
    case .notConnected: return "Not connected yet"
    case .syncing: return "Syncing…"
    case .offline: return "Waiting for the internet"
    case .disconnected: return "This device was disconnected"
    case .error(let text): return text
    case .idle(nil): return "Connected"
    case .idle(let date?):
      let secs = max(0, now.timeIntervalSince(date))
      let mins = Int(secs / 60)
      if mins < 1 { return "Synced just now" }
      if mins < 60 { return "Synced \(mins) min ago" }
      let hours = mins / 60
      if hours < 24 { return hours == 1 ? "Synced 1 hour ago" : "Synced \(hours) hours ago" }
      let days = hours / 24
      return days == 1 ? "Synced yesterday" : "Synced \(days) days ago"
    }
  }
}
