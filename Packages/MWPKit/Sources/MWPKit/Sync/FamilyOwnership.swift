import Foundation
import MWPCore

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
  /// The Keychain cannot be read; `owner` is what the device recorded, if anything.
  case unreadable(owner: String?)

  /// Used for the "unreadable, nothing recorded" case.
  static func unreadable(_ owner: String?) -> LocalFamily { .unreadable(owner: owner) }

  enum Decision: Equatable {
    case keep
    case clear
    /// Cannot tell, so nothing is touched.
    case refuse
  }

  /// What joining `familyId` does to what is here. Only data known to be another family's is
  /// cleared; one that cannot be shown to be is never cleared on a guess.
  func decision(forJoining familyId: String) -> Decision {
    switch self {
    case .none: .keep
    case .family(let mine): mine == familyId ? .keep : .clear
    case .unreadable(let recorded): recorded == familyId ? .keep : .refuse
    }
  }
}

/// A device that was paired and disconnected before the owner was recorded has no record of whose
/// data it holds. If the store or the queue holds anything written under another device's id (the
/// id a family issued), it is a family's: the owner is set to a placeholder that matches no family,
/// so joining one asks first and then clears.
///
/// Runs once, on the first launch of the build that has it (`doneKey`), and only while this
/// device's own id says something (`DeviceIdentity.Standing.established`): on a phone restored from
/// a backup the Keychain id is new and the records carry the old phone's id, and with an id that
/// lives only in this process there is nothing to compare with. In both, what is on the device
/// is its own, and a wipe on the first pairing would lose it.
public enum FamilyOwnerMigration {
  public static let unknownFamily = "unknown-family"
  public static let doneKey = "mwp.sync.ownerMigrated"

  /// - Parameter localDeviceId: this device's own id (the one used while unpaired).
  /// - Returns: true when the placeholder owner was set.
  @MainActor @discardableResult
  public static func run(
    owner: any FamilyOwnerStoring, credentials: any SyncCredentialsStoring,
    store: any FamilyStore, outbox: any SyncOutbox, localDeviceId: String,
    standing: DeviceIdentity.Standing, defaults: UserDefaults
  ) async -> Bool {
    guard !defaults.bool(forKey: doneKey) else { return false }
    switch standing {
    case .unsettled: return false  // try again at a launch where the Keychain answers
    case .fresh:
      defaults.set(true, forKey: doneKey)
      return false
    case .established: break
    }
    switch credentials.load() {
    case .unavailable: return false
    case .paired:
      defaults.set(true, forKey: doneKey)
      return false
    case .notPaired: break
    }
    if owner.load() != nil {
      defaults.set(true, forKey: doneKey)
      return false
    }
    let profiles: [Profile]
    let queued: [(seq: Int, op: SyncOp)]
    do {
      profiles = try await store.profiles()
      queued = try await outbox.pending(limit: 1_000)
    } catch {
      return false  // not read: not decided
    }
    defaults.set(true, forKey: doneKey)
    let foreign =
      profiles.contains { $0.deviceId != localDeviceId }
      || queued.contains { $0.op.deviceId != localDeviceId }
    guard foreign else { return false }
    owner.save(unknownFamily)
    return true
  }
}

/// The per-family part of this device's `UserDefaults`, and what stays. The family store and the
/// queue are cleared by the engine; the files of downloaded stories and the app's settings are
/// not a family's.
@MainActor public enum FamilyLocalState {
  /// Who is listening, kid mode (and its "listener removed" notice), a running bedtime, a story
  /// resuming on a Cast speaker, and the household's own "After bedtime" link: all name or follow
  /// one family's listeners.
  public static let familyKeys = [
    ListenerSelection.defaultsKey, KidModeState.defaultsKey, KidModeState.removedNoticeKey,
    UserDefaultsBedtimeRunStore.defaultsKey, UserDefaultsCastResumeMarker.defaultsKey,
    UserDefaultsCastResumeMarker.nonceKey,
    HomeModel.bedtimeLinkKey,
  ]

  /// Forgets the family's part. `RereadForListenerKinds` is marked done: a family joined from the
  /// start reads everything anyway, and rewinding a cursor the new family has just begun would
  /// only repeat it. Everything else (mobile data, the next-stories window, removed downloads,
  /// bedtime story count, hearts shuffle) is the device's and stays.
  public static func clear(_ defaults: UserDefaults) {
    for key in familyKeys { defaults.removeObject(forKey: key) }
    defaults.set(true, forKey: RereadForListenerKinds.defaultsKey)
  }
}
