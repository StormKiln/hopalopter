import Foundation

/// The device id new writes are stamped with: the server-issued id once paired, otherwise the
/// local Keychain id. Read when a recorder or profile write is created, never cached by callers.
///
/// While the Keychain is unreadable (`.unavailable`) the last paired id seen in this process is
/// kept (so a transient failure cannot flip writes back to the local id), else the local id.
@MainActor public final class DeviceIdProvider {
  private let local: String
  private let credentials: any SyncCredentialsStoring
  private var lastPaired: String?

  public init(local: String, credentials: any SyncCredentialsStoring) {
    self.local = local
    self.credentials = credentials
  }

  /// Resolves the id now. A method, not a property: it refreshes the cached paired id.
  public func resolve() -> String {
    switch credentials.load() {
    case .paired(let c):
      lastPaired = c.deviceId
      return c.deviceId
    case .notPaired:
      lastPaired = nil
      return local
    case .unavailable:
      return lastPaired ?? local
    }
  }

  /// `SyncEngine.onPaired`: new writes use the server id immediately.
  public func didPair(deviceId: String) { lastPaired = deviceId }
}
