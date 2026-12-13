import Foundation

/// Which family the data on this device (listeners, places, hearts, listens, queued changes)
/// belongs to. The credentials say so while the device is paired; this is what still says so after
/// "Disconnect", when the credentials are gone but the data stays. Never contains a name: only the
/// family's id as the server issued it.
///
/// A device that never joined a family has none: what it holds joins the first family it pairs
/// with. One that held a family's data and pairs with a different one has that data cleared first
/// (`SyncEngine.pair`).
public protocol FamilyOwnerStoring: Sendable {
  func load() -> String?
  func save(_ familyId: String?)
}

/// For tests and previews.
public final class MemoryFamilyOwner: FamilyOwnerStoring, @unchecked Sendable {
  private let lock = NSLock()
  private var familyId: String?

  public init(_ familyId: String? = nil) { self.familyId = familyId }

  public func load() -> String? { lock.withLock { familyId } }
  public func save(_ familyId: String?) { lock.withLock { self.familyId = familyId } }
}

/// Kept in `UserDefaults`, beside the rest of this device's own state.
public struct DefaultsFamilyOwner: FamilyOwnerStoring, @unchecked Sendable {
  public static let defaultsKey = "mwp.sync.dataFamily"
  private let defaults: UserDefaults

  public init(defaults: UserDefaults) { self.defaults = defaults }

  public func load() -> String? {
    defaults.string(forKey: Self.defaultsKey).flatMap { $0.isEmpty ? nil : $0 }
  }

  public func save(_ familyId: String?) {
    if let familyId, !familyId.isEmpty {
      defaults.set(familyId, forKey: Self.defaultsKey)
    } else {
      defaults.removeObject(forKey: Self.defaultsKey)
    }
  }
}

/// What this device's data says about whose it is, as `SyncEngine.pair` reads it.
enum LocalFamily: Equatable {
  /// Nothing here belongs to a family yet.
  case none
  case family(String)
  /// The Keychain cannot be read and nothing else says: it may well be a family's.
  case unknown

  /// Whether pairing with `familyId` must first clear what is here: another family's data, or data
  /// that cannot be shown to be this one's.
  func mustClear(forJoining familyId: String) -> Bool {
    switch self {
    case .none: false
    case .family(let mine): mine != familyId
    case .unknown: true
    }
  }
}

/// The per-family part of this device's `UserDefaults`, and what stays. The family store and the
/// queue are cleared by the engine; the files of downloaded stories and the app's settings are
/// not a family's.
@MainActor public enum FamilyLocalState {
  /// Who is listening, kid mode (and its "listener removed" notice), a running bedtime, and a
  /// story resuming on a Cast speaker: all name or follow one family's listeners.
  public static let familyKeys = [
    ListenerSelection.defaultsKey, KidModeState.defaultsKey, KidModeState.removedNoticeKey,
    UserDefaultsBedtimeRunStore.defaultsKey, UserDefaultsCastResumeMarker.defaultsKey,
  ]

  /// Forgets the family's part. `RereadForListenerKinds` is marked done: a family joined from the
  /// start reads everything anyway, and rewinding a cursor the new family has just begun would
  /// only repeat it. Everything else (mobile data, the next-stories window, removed downloads,
  /// bedtime settings, hearts shuffle) is the device's and stays.
  public static func clear(_ defaults: UserDefaults) {
    for key in familyKeys { defaults.removeObject(forKey: key) }
    defaults.set(true, forKey: RereadForListenerKinds.defaultsKey)
  }
}
