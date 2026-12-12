import Foundation

/// A build from before listeners had a kind read a profile's change, dropped the kind, and moved
/// its cursor past it. After the upgrade that profile is a kid whatever it is on the other
/// devices, and the change is never sent again.
///
/// So the first launch after the upgrade rewinds the cursor to the start, once, and the next
/// sync reads the family's changes again (applying them is idempotent). A profile arriving with
/// the same stamp as the stored one fills in its kind (`Merge.fillsInKind`).
public enum RereadForListenerKinds {
  public static let defaultsKey = "mwp.sync.rereadForListenerKinds"

  /// Rewinds the stored cursor to 0 unless this was done before. True when it rewound. Done
  /// (and not tried again) once the device is known to be unpaired, since pairing starts from
  /// the beginning, or once the cursor was saved. Tried again at the next launch when the
  /// Keychain could not be read or written.
  @discardableResult
  public static func runOnce(defaults: UserDefaults, credentials: any SyncCredentialsStoring)
    -> Bool
  {
    guard !defaults.bool(forKey: defaultsKey) else { return false }
    switch credentials.load() {
    case .unavailable:
      return false
    case .notPaired:
      defaults.set(true, forKey: defaultsKey)
      return false
    case .paired(var c):
      c.cursor = 0
      guard (try? credentials.save(c)) != nil else { return false }
      defaults.set(true, forKey: defaultsKey)
      return true
    }
  }
}
