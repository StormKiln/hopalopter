import Foundation
import MWPCore
import Observation
import Testing

@testable import MWPKit

private final class TickClock: WallClock, @unchecked Sendable {
  private let lock = NSLock()
  private var t: Date
  init(_ t: Date = Date(timeIntervalSince1970: 1_800_000_000)) { self.t = t }
  func now() -> Date { lock.withLock { t } }
  func set(_ d: Date) { lock.withLock { t = d } }
}

private func episode(_ id: String, season: String, order: Int) -> Episode {
  Episode(
    id: id, seasonId: season, number: order, title: id, durationSec: 60, audioPath: "\(id).m4a",
    format: .m4a, sizeBytes: 1, sha256: "x", order: order)
}

/// Library order: a1, a2, b1 (season order, then episode order); `z9` is in no season.
private let index = CatalogIndex(
  Catalog(
    version: 1, collections: [StoryCollection(id: "c", title: "C", order: 1)],
    seasons: [
      Season(id: "sb", collectionId: "c", number: 2, title: "B", order: 2, sizeBytes: 1),
      Season(id: "sa", collectionId: "c", number: 1, title: "A", order: 1, sizeBytes: 1),
    ],
    episodes: [
      episode("b1", season: "sb", order: 1), episode("a2", season: "sa", order: 2),
      episode("a1", season: "sa", order: 1), episode("z9", season: "none", order: 1),
    ]))

@MainActor private struct Rig {
  let store = InMemoryFamilyStore()
  let outbox = InMemoryOutbox()
  let clock = TickClock()
  let service: FavouritesService

  init(device: String = "dev-1") {
    service = FavouritesService(store: store, outbox: outbox, deviceId: device, clock: clock)
  }

  func queued() async throws -> [Favourite] {
    try await outbox.pending(limit: 100).compactMap {
      if case .favourite(let f) = $0.op { f } else { nil }
    }
  }
}

@Suite @MainActor struct FavouritesServiceTests {
  @Test func heartingForSeveralListenersWritesEachAndQueuesOneOpPerListener() async throws {
    let rig = Rig()
    try await rig.service.set(true, episodeId: "a1", for: ["ivy", "theo"])
    for who in ["ivy", "theo"] {
      #expect(try await rig.store.favourites(profileId: who).map(\.episodeId) == ["a1"])
      #expect(rig.service.isFavourite("a1", for: who))
    }
    let ops = try await rig.queued()
    #expect(ops.map(\.profileId) == ["ivy", "theo"])
    #expect(ops.allSatisfy { $0.isFavourite && $0.deviceId == "dev-1" && $0.episodeId == "a1" })
  }

  @Test func clearingQueuesAFalseOpAndTheStoryLeavesTheList() async throws {
    let rig = Rig()
    try await rig.service.set(true, episodeId: "a1", for: ["ivy"])
    rig.clock.set(rig.clock.now().addingTimeInterval(10))
    try await rig.service.set(false, episodeId: "a1", for: ["ivy"])
    #expect(try await rig.store.favourites(profileId: "ivy").isEmpty)
    #expect(rig.service.favourites(for: "ivy", in: index).isEmpty)
    // Compaction keeps only the newest heart per listener and story: the clear.
    #expect(try await rig.queued().map(\.isFavourite) == [false])
  }

  @Test func heartIsFilledOnlyWhenEverySelectedListenerHasIt() async throws {
    let rig = Rig()
    try await rig.service.set(true, episodeId: "a1", for: ["ivy"])
    #expect(rig.service.isFavourite("a1", for: ["ivy"]))
    #expect(!rig.service.isFavourite("a1", for: ["ivy", "theo"]))
    #expect(!rig.service.isFavourite("a1", for: []))
    try await rig.service.set(true, episodeId: "a1", for: ["theo"])
    #expect(rig.service.isFavourite("a1", for: ["ivy", "theo"]))
  }

  @Test func toggleSetsForAllUnlessAllHaveItThenClearsForAll() async throws {
    let rig = Rig()
    try await rig.service.set(true, episodeId: "a1", for: ["ivy"])
    rig.clock.set(rig.clock.now().addingTimeInterval(1))
    // Only Ivy has it: a tap hearts it for both.
    #expect(try await rig.service.toggle("a1", for: ["ivy", "theo"]) == true)
    #expect(rig.service.isFavourite("a1", for: ["ivy", "theo"]))
    rig.clock.set(rig.clock.now().addingTimeInterval(1))
    // Both have it: the next tap clears it for both.
    #expect(try await rig.service.toggle("a1", for: ["ivy", "theo"]) == false)
    #expect(!rig.service.isFavourite("a1", for: "ivy"))
    #expect(!rig.service.isFavourite("a1", for: "theo"))
  }

  @Test func toggleReadsTheStoreNotAStaleCache() async throws {
    let rig = Rig()
    // A synced heart the service has not been refreshed for yet.
    try await rig.store.setFavourite(
      Favourite(
        profileId: "ivy", episodeId: "a1", isFavourite: true,
        updatedAt: rig.clock.now().addingTimeInterval(-5), deviceId: "other"))
    #expect(!rig.service.isFavourite("a1", for: "ivy"))
    #expect(try await rig.service.toggle("a1", for: ["ivy"]) == false)
    #expect(try await rig.store.favourites(profileId: "ivy").isEmpty)
  }

  @Test func listIsInCatalogOrderAndSkipsStoriesNotInTheCatalog() async throws {
    let rig = Rig()
    for id in ["b1", "gone", "a2", "a1", "z9"] {
      try await rig.service.set(true, episodeId: id, for: ["ivy"])
      rig.clock.set(rig.clock.now().addingTimeInterval(1))
    }
    #expect(rig.service.favourites(for: "ivy", in: index).map(\.id) == ["a1", "a2", "b1"])
    #expect(rig.service.favourites(for: "theo", in: index).isEmpty)
  }

  @Test func aLocalTapAlwaysBeatsAnEarlierStampEvenWithASkewedClock() async throws {
    let rig = Rig()
    let future = rig.clock.now().addingTimeInterval(3600)
    try await rig.store.setFavourite(
      Favourite(
        profileId: "ivy", episodeId: "a1", isFavourite: true, updatedAt: future, deviceId: "zzz"))
    try await rig.service.set(false, episodeId: "a1", for: ["ivy"])
    let stored = try #require(try await rig.store.favourite(profileId: "ivy", episodeId: "a1"))
    #expect(!stored.isFavourite)
    #expect(epochMillis(stored.updatedAt) == epochMillis(future) + 1)
  }

  @Test func stampsStrictlyIncreaseWithinOneMillisecond() async throws {
    let rig = Rig()
    try await rig.service.set(true, episodeId: "a1", for: ["ivy"])
    try await rig.service.set(false, episodeId: "a1", for: ["ivy"])
    try await rig.service.set(true, episodeId: "a1", for: ["ivy"])
    #expect(rig.service.isFavourite("a1", for: "ivy"))
    let stamp = try #require(
      try await rig.store.favourite(profileId: "ivy", episodeId: "a1")?.updatedAt)
    #expect(epochMillis(stamp) == epochMillis(rig.clock.now()) + 2)
  }

  @Test func noListenersIsAnErrorAndWritesNothing() async throws {
    let rig = Rig()
    await #expect(throws: FavouritesError.noListeners) {
      try await rig.service.set(true, episodeId: "a1", for: [])
    }
    await #expect(throws: FavouritesError.noListeners) {
      _ = try await rig.service.toggle("a1", for: [])
    }
    #expect(try await rig.queued().isEmpty)
  }

  @Test func duplicateListenerIdsWriteOnce() async throws {
    let rig = Rig()
    try await rig.service.set(true, episodeId: "a1", for: ["ivy", "ivy"])
    #expect(try await rig.queued().count == 1)
  }

  @Test func theDeviceIdIsReadForEveryWrite() async throws {
    nonisolated(unsafe) var id = "local"
    let store = InMemoryFamilyStore()
    let outbox = InMemoryOutbox()
    let service = FavouritesService(
      store: store, outbox: outbox, deviceId: { id }, clock: TickClock())
    try await service.set(true, episodeId: "a1", for: ["ivy"])
    id = "paired"
    try await service.set(true, episodeId: "a2", for: ["ivy"])
    let devices = try await outbox.pending(limit: 10).compactMap { row -> String? in
      if case .favourite(let f) = row.op { f.deviceId } else { nil }
    }
    #expect(devices == ["local", "paired"])
  }

  @Test func refreshPicksUpSyncedHeartsAndDropsDeletedProfiles() async throws {
    let rig = Rig()
    try await rig.store.upsert(
      Profile(
        id: "ivy", name: "Ivy", avatar: Avatar(symbol: "star", colorHex: "#FFAA00"), sortOrder: 0,
        updatedAt: Date(timeIntervalSince1970: 1), deviceId: "a", deleted: false))
    try await rig.store.apply(
      .favourite(
        Favourite(
          profileId: "ivy", episodeId: "a1", isFavourite: true,
          updatedAt: Date(timeIntervalSince1970: 2), deviceId: "other")))
    #expect(!rig.service.isFavourite("a1", for: "ivy"))
    try await rig.service.refresh()
    #expect(rig.service.isFavourite("a1", for: "ivy"))
    #expect(try await rig.queued().isEmpty)  // remote changes are never re-queued

    try await rig.store.upsert(
      Profile(
        id: "ivy", name: "Ivy", avatar: Avatar(symbol: "star", colorHex: "#FFAA00"), sortOrder: 0,
        updatedAt: Date(timeIntervalSince1970: 3), deviceId: "a", deleted: true))
    try await rig.service.refresh()
    #expect(!rig.service.isFavourite("a1", for: "ivy"))
    #expect(rig.service.favourites(for: "ivy", in: index).isEmpty)
  }

  @Test func aHeartSetWhileRefreshIsReadingIsNotOverwrittenByTheOlderSnapshot() async throws {
    let store = SlowProfilesStore(delay: .milliseconds(200))
    let outbox = InMemoryOutbox()
    let service = FavouritesService(
      store: store, outbox: outbox, deviceId: "dev-1", clock: TickClock())
    try await store.upsert(
      Profile(
        id: "ivy", name: "Ivy", avatar: Avatar(symbol: "star", colorHex: "#FFAA00"), sortOrder: 0,
        updatedAt: Date(timeIntervalSince1970: 1), deviceId: "a", deleted: false))
    let reading = Task { @MainActor in try await service.refresh() }
    try await Task.sleep(for: .milliseconds(50))  // the refresh is now inside the slow read
    try await service.set(true, episodeId: "a1", for: ["ivy"])
    try await reading.value
    #expect(service.isFavourite("a1", for: "ivy"))
    #expect(try await store.favourite(profileId: "ivy", episodeId: "a1")?.isFavourite == true)
  }

  @Test func changesAreObservable() async throws {
    let rig = Rig()
    let changed = Flag()
    withObservationTracking {
      _ = rig.service.isFavourite("a1", for: "ivy")
    } onChange: {
      changed.set()
    }
    try await rig.service.set(true, episodeId: "a1", for: ["ivy"])
    #expect(changed.value)
  }

  @Test func concurrentTapsApplyInOrder() async throws {
    let rig = Rig()
    async let first: Void = rig.service.set(true, episodeId: "a1", for: ["ivy"])
    async let second: Void = rig.service.set(false, episodeId: "a1", for: ["ivy"])
    _ = try await (first, second)
    // Whichever was submitted last wins, and the store, cache and outbox agree.
    let stored = try await rig.store.favourite(profileId: "ivy", episodeId: "a1")?.isFavourite
    #expect(rig.service.isFavourite("a1", for: "ivy") == stored)
    #expect(try await rig.queued().map(\.isFavourite) == [stored == true])
  }
}

private final class Flag: @unchecked Sendable {
  private let lock = NSLock()
  private var flag = false
  var value: Bool { lock.withLock { flag } }
  func set() { lock.withLock { flag = true } }
}

/// An `InMemoryFamilyStore` whose `favourites(profileId:)` answers with what it held when asked,
/// but late: a refresh is then holding an older snapshot while other writes land.
private actor SlowProfilesStore: FamilyStore {
  let inner = InMemoryFamilyStore()
  let delay: Duration
  init(delay: Duration) { self.delay = delay }

  func profiles() async throws -> [Profile] { try await inner.profiles() }
  func upsert(_ p: Profile) async throws { try await inner.upsert(p) }
  func progress(profileId: String, episodeId: String) async throws -> EpisodeProgress? {
    try await inner.progress(profileId: profileId, episodeId: episodeId)
  }
  func upsert(_ p: EpisodeProgress) async throws { try await inner.upsert(p) }
  func state(profileId: String) async throws -> ProfileState? {
    try await inner.state(profileId: profileId)
  }
  func upsert(_ s: ProfileState) async throws { try await inner.upsert(s) }
  func favourite(profileId: String, episodeId: String) async throws -> Favourite? {
    try await inner.favourite(profileId: profileId, episodeId: episodeId)
  }
  func setFavourite(_ f: Favourite) async throws { try await inner.setFavourite(f) }
  func favourites(profileId: String) async throws -> [Favourite] {
    let snapshot = try await inner.favourites(profileId: profileId)
    try await Task.sleep(for: delay)
    return snapshot
  }
  func insert(_ e: ListenEvent) async throws { try await inner.insert(e) }
  func listenCount(profileId: String, episodeId: String) async throws -> Int {
    try await inner.listenCount(profileId: profileId, episodeId: episodeId)
  }
  func lastListen(profileId: String, episodeId: String) async throws -> Date? {
    try await inner.lastListen(profileId: profileId, episodeId: episodeId)
  }
  func removeAll() async throws { try await inner.removeAll() }
}
