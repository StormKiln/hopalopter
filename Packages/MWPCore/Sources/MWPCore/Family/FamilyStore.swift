import Foundation

/// Pure last-writer-wins rule shared by every store and the sync client.
public enum Merge {
  /// Later `updatedAt` wins, compared at millisecond granularity (the sync wire
  /// format is ISO-8601 with milliseconds). Equal milliseconds fall back to the
  /// greater `deviceId` (lexicographic). Fully equal means the existing value stays.
  ///
  /// Invariant: a device never emits two different writes with an identical
  /// (millisecond timestamp, deviceId); otherwise which one wins is order-dependent.
  public static func wins(_ incoming: (Date, String), over existing: (Date, String)) -> Bool {
    let (i, e) = (epochMillis(incoming.0), epochMillis(existing.0))
    if i != e { return i > e }
    return incoming.1 > existing.1
  }
}

extension Merge {
  /// Whether `incoming` is the write `existing` already holds: the same millisecond and device.
  static func isSameWrite(_ incoming: Profile, _ existing: Profile) -> Bool {
    epochMillis(incoming.updatedAt) == epochMillis(existing.updatedAt)
      && incoming.deviceId == existing.deviceId
  }

  /// A profile written by a build from before kinds is read (from the family's changes) as a kid,
  /// and the app reads those changes again once after the upgrade. The same write then arrives
  /// with its kind: it is not newer, so it cannot win, but it fills the kind in. Only from the
  /// default upwards: a backend that dropped the kind sends the same write as a kid, which must
  /// not turn a grown-up back into one.
  static func fillsInKind(_ incoming: Profile, over existing: Profile) -> Bool {
    isSameWrite(incoming, existing) && existing.kind == .kid && incoming.kind != .kid
  }
}

public protocol FamilyStore: Sendable {
  /// Excludes deleted profiles, sorted by `sortOrder`.
  func profiles() async throws -> [Profile]
  func upsert(_ p: Profile) async throws
  func progress(profileId: String, episodeId: String) async throws -> EpisodeProgress?
  func upsert(_ p: EpisodeProgress) async throws
  /// Each place merged as `upsert(_:)` would one by one; a persistent store writes them in one
  /// transaction (the recorder saves every listener's place at once).
  func upsert(_ ps: [EpisodeProgress]) async throws
  func state(profileId: String) async throws -> ProfileState?
  func upsert(_ s: ProfileState) async throws
  /// The stored heart for one story, including a cleared one (`isFavourite == false`).
  func favourite(profileId: String, episodeId: String) async throws -> Favourite?
  /// Last-writer-wins by `(updatedAt, deviceId)` per profile and story, like progress.
  func setFavourite(_ f: Favourite) async throws
  /// The profile's hearted stories (`isFavourite == true`), sorted by `episodeId`; catalog
  /// order is the caller's job (`CatalogIndex.inLibraryOrder`). Empty for a deleted profile.
  func favourites(profileId: String) async throws -> [Favourite]
  /// Idempotent by `id`.
  func insert(_ e: ListenEvent) async throws
  func listenCount(profileId: String, episodeId: String) async throws -> Int
  /// When the profile last heard the story (the latest `completedAt`); nil if it never has.
  func lastListen(profileId: String, episodeId: String) async throws -> Date?
  /// Deletes everything the store holds (profiles with their tombstones, places, states,
  /// favourites and listen events), as one change where the store can. For a device that leaves
  /// one family for another: nothing of the old one may take part in a later merge.
  func removeAll() async throws
}

extension FamilyStore {
  public func upsert(_ ps: [EpisodeProgress]) async throws {
    for p in ps { try await upsert(p) }
  }

  /// Applies a remote or replayed `SyncOp` through the store's merge rules, so applying the
  /// same op twice is a no-op and an older op never overwrites a newer local write.
  /// The store never touches an outbox: applied ops are not re-queued.
  public func apply(_ op: SyncOp) async throws {
    switch op {
    case .profile(let v): try await upsert(v)
    case .progress(let v): try await upsert(v)
    case .state(let v): try await upsert(v)
    case .listen(let v): try await insert(v)
    case .favourite(let v): try await setFavourite(v)
    }
  }
}
