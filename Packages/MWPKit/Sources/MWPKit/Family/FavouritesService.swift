import Foundation
import MWPCore
import Observation

public enum FavouritesError: Error, Equatable {
  case noListeners
}

/// Hearts on stories, per listener. A heart is set or cleared for every listener passed in (the
/// ones selected in "Who's listening?", as listens and places are credited), and each write goes
/// to the store and is mirrored as one `SyncOp.favourite` per listener in the outbox.
///
/// Writes are serialised, and one write's `updatedAt` is strictly greater than this service's
/// previous stamp and every stamp it replaces, so last-writer-wins never ties or loses to a
/// skewed older clock. The store write and the outbox append are not atomic (like
/// `ProfileService`).
///
/// Reads (`isFavourite`, `favourites(for:in:)`) come from an observable copy of the store, kept
/// current by this service's own writes and by `refresh()`, which the app calls after a sync.
@MainActor @Observable
public final class FavouritesService {
  /// Hearted story ids by profile id.
  private var hearted: [String: Set<String>] = [:]

  @ObservationIgnored private let store: any FamilyStore
  @ObservationIgnored private let outbox: any Outbox
  @ObservationIgnored private let deviceId: @MainActor () -> String
  @ObservationIgnored private let clock: any WallClock
  @ObservationIgnored private var lastStampMs: Int64?
  @ObservationIgnored private var tail: Task<Void, Never>?

  /// `deviceId` is read for every write, so a device that pairs stamps later writes with the
  /// server-issued id.
  public init(
    store: any FamilyStore, outbox: any Outbox, deviceId: @escaping @MainActor () -> String,
    clock: any WallClock
  ) {
    self.store = store
    self.outbox = outbox
    self.deviceId = deviceId
    self.clock = clock
  }

  /// A fixed device id (tests, previews).
  public convenience init(
    store: any FamilyStore, outbox: any Outbox, deviceId: String, clock: any WallClock
  ) {
    self.init(store: store, outbox: outbox, deviceId: { deviceId }, clock: clock)
  }

  // MARK: Reads

  public func isFavourite(_ episodeId: String, for profileId: String) -> Bool {
    hearted[profileId]?.contains(episodeId) ?? false
  }

  /// True when every one of `profileIds` has the story hearted (a heart that is filled only
  /// when all selected listeners have it); false for nobody.
  public func isFavourite(_ episodeId: String, for profileIds: [String]) -> Bool {
    !profileIds.isEmpty && profileIds.allSatisfy { isFavourite(episodeId, for: $0) }
  }

  /// The profile's hearted stories in library order. Ids missing from the catalog are skipped.
  public func favourites(for profileId: String, in index: CatalogIndex) -> [Episode] {
    index.inLibraryOrder(hearted[profileId] ?? [])
  }

  /// Reloads every live profile's hearts from the store (after a sync or a profile change).
  /// Runs in turn with the writes, so a heart set while it reads is never overwritten by the
  /// older snapshot.
  public func refresh() async throws {
    try await serialised {
      var next: [String: Set<String>] = [:]
      for profile in try await self.store.profiles() {
        let hearts = try await self.store.favourites(profileId: profile.id)
        next[profile.id] = Set(hearts.map(\.episodeId))
      }
      self.hearted = next
    }
  }

  // MARK: Writes

  /// Hearts the story for all `profileIds` unless every one of them already has it, in which
  /// case it is cleared for all. Returns the new state.
  @discardableResult
  public func toggle(_ episodeId: String, for profileIds: [String]) async throws -> Bool {
    try await serialised {
      let ids = try Self.unique(profileIds)
      var all = true
      for id in ids {
        let stored = try await self.store.favourite(profileId: id, episodeId: episodeId)
        if stored?.isFavourite != true { all = false }
      }
      let on = !all
      try await self.write(on, episodeId: episodeId, for: ids)
      return on
    }
  }

  /// Sets or clears the heart for all `profileIds`, queueing one op each.
  public func set(_ on: Bool, episodeId: String, for profileIds: [String]) async throws {
    try await serialised {
      try await self.write(on, episodeId: episodeId, for: try Self.unique(profileIds))
    }
  }

  private func write(_ on: Bool, episodeId: String, for ids: [String]) async throws {
    var floor: Date?
    for id in ids {
      guard let old = try await store.favourite(profileId: id, episodeId: episodeId) else {
        continue
      }
      floor = max(floor ?? old.updatedAt, old.updatedAt)
    }
    let stamp = nextStamp(after: floor)
    let device = deviceId()
    for id in ids {
      let heart = Favourite(
        profileId: id, episodeId: episodeId, isFavourite: on, updatedAt: stamp, deviceId: device)
      try await store.setFavourite(heart)
      try await outbox.append(.favourite(heart))
      var set = hearted[id] ?? []
      if on { set.insert(episodeId) } else { set.remove(episodeId) }
      hearted[id] = set
    }
  }

  private static func unique(_ ids: [String]) throws -> [String] {
    var seen = Set<String>()
    let out = ids.filter { seen.insert($0).inserted }
    guard !out.isEmpty else { throw FavouritesError.noListeners }
    return out
  }

  /// Runs `op` after every previously submitted write has finished.
  private func serialised<T: Sendable>(
    _ op: @escaping @MainActor () async throws -> T
  ) async throws -> T {
    let previous = tail
    let task = Task { @MainActor () async throws -> T in
      await previous?.value
      return try await op()
    }
    tail = Task { _ = try? await task.value }
    return try await task.value
  }

  private func nextStamp(after floor: Date?) -> Date {
    var ms = epochMillis(clock.now())
    if let last = lastStampMs { ms = max(ms, last + 1) }
    if let floor { ms = max(ms, epochMillis(floor) + 1) }
    lastStampMs = ms
    return Date(timeIntervalSince1970: Double(ms) / 1000)
  }
}
