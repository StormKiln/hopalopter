import Foundation
import SwiftData
import Testing

@testable import MWPCore

// The only suite that opens the frozen old-release schemas (`Pre*Schema.swift`). Those declare
// their own `@Model ProfileRecord` etc., so the same entity names exist twice in a process that
// has both them and the live models in use. `make core-test` therefore runs this suite in its
// own `swift test` process (`CORE_FROZEN_SCHEMA_SUITES` in the Makefile); keep every use of a
// `Pre*Schema` type in this file (`make core-frozen-guard` checks it).
@Suite(.serialized) struct SwiftDataMigrationTests {
  /// The store written by the last release has no favourites entity. Opening it with the
  /// current schema is an additive (lightweight) change: nothing is lost, hearts work. The old
  /// schema is a frozen copy (`PreFavouritesSchema`), so it cannot drift with today's models.
  @Test func storeFromThePreviousReleaseOpensWithFavouritesAdded() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("mwp.store")
    let previous = PreFavouritesSchema.schema
    #expect(
      Set(SwiftDataStack.schema.entities.map(\.name)).isSuperset(
        of: previous.entities.map(\.name)))
    #expect(SwiftDataStack.schema.entities.count == previous.entities.count + 1)
    do {
      let old = try ModelContainer(for: previous, configurations: ModelConfiguration(url: url))
      let ctx = ModelContext(old)
      ctx.insert(
        PreFavouritesSchema.ProfileRecord(
          id: "p1", name: "Ada", symbol: "star", colorHex: "#FFAA00", updatedAt: t(1)))
      ctx.insert(
        PreFavouritesSchema.ProgressRecord(
          profileId: "p1", episodeId: "e1", positionSec: 42, updatedAt: t(2)))
      ctx.insert(
        PreFavouritesSchema.ListenRecord(profileId: "p1", episodeId: "e1", completedAt: t(3)))
      let state = SyncOp.state(
        ProfileState(profileId: "p1", lastEpisodeId: "e1", updatedAt: t(4), deviceId: "a"))
      ctx.insert(
        PreFavouritesSchema.OutboxRecord(
          seq: 1, payload: try SyncOp.encoder.encode(state), compactionKey: state.compactionKey))
      ctx.insert(PreFavouritesSchema.OutboxCounterRecord(nextSeq: 2))
      try ctx.save()
    }
    let pair = try SwiftDataStack.make(url: url)
    #expect(try await pair.store.profiles().map(\.name) == ["Ada"])
    #expect(try await pair.store.progress(profileId: "p1", episodeId: "e1")?.positionSec == 42)
    #expect(try await pair.store.listenCount(profileId: "p1", episodeId: "e1") == 1)
    #expect(try await pair.outbox.pending(limit: 10).map(\.seq) == [1])
    #expect(try await pair.store.favourites(profileId: "p1").isEmpty)
    try await pair.store.setFavourite(
      Favourite(
        profileId: "p1", episodeId: "e1", isFavourite: true, updatedAt: t(5), deviceId: "a"))
    try await pair.outbox.append(
      .favourite(
        Favourite(
          profileId: "p1", episodeId: "e1", isFavourite: true, updatedAt: t(5), deviceId: "a")))
    #expect(try await pair.outbox.pending(limit: 10).map(\.seq) == [1, 2])  // counter carried on
    let reopened = try SwiftDataStack.make(url: url)
    #expect(try await reopened.store.favourites(profileId: "p1").map(\.episodeId) == ["e1"])
  }

  /// The store written by the last release has no kind on its listeners. Opening it with the
  /// current schema is a lightweight change (an attribute with a default): every listener is a
  /// kid, nothing else is lost, and a kind can then be set and survives a relaunch.
  @Test func storeFromThePreviousReleaseOpensWithEveryListenerAKid() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("mwp.store")
    let previous = PreListenerKindSchema.schema
    #expect(
      Set(SwiftDataStack.schema.entities.map(\.name))
        == Set(previous.entities.map(\.name)))
    do {
      let old = try ModelContainer(for: previous, configurations: ModelConfiguration(url: url))
      let ctx = ModelContext(old)
      ctx.insert(
        PreListenerKindSchema.ProfileRecord(
          id: "p1", name: "Ada", symbol: "star", colorHex: "#FFAA00", updatedAt: t(1)))
      ctx.insert(
        PreListenerKindSchema.ProfileRecord(
          id: "p2", name: "Bo", symbol: "owl", colorHex: "#3366CC", updatedAt: t(2)))
      ctx.insert(
        PreListenerKindSchema.ProgressRecord(
          profileId: "p1", episodeId: "e1", positionSec: 42, updatedAt: t(3)))
      ctx.insert(
        PreListenerKindSchema.FavouriteRecord(
          profileId: "p1", episodeId: "e1", isFavourite: true, updatedAt: t(4)))
      try ctx.save()
    }
    let pair = try SwiftDataStack.make(url: url)
    let opened = try await pair.store.profiles()
    #expect(opened.map(\.name) == ["Ada", "Bo"])
    // The default really was written to the migrated rows (not just read as a kid when empty).
    let rows = try ModelContext(pair.store.modelContainer).fetch(FetchDescriptor<ProfileRecord>())
    #expect(
      rows.map(\.kind).sorted() == ["kid", "kid"],
      "stored rows: \(rows.map { "\($0.id) kind=\($0.kind) ms=\(epochMillis($0.updatedAt)) dev=\($0.deviceId)" })"
    )
    #expect(opened.map(\.kind) == [.kid, .kid], "\(shown(opened))")
    #expect(try await pair.store.progress(profileId: "p1", episodeId: "e1")?.positionSec == 42)
    #expect(try await pair.store.favourites(profileId: "p1").map(\.episodeId) == ["e1"])
    var bo = try #require(opened.last)
    bo.kind = .grownUp
    bo.updatedAt = t(9)
    try await pair.store.upsert(bo)
    let reopened = try SwiftDataStack.make(url: url)
    let again = try await reopened.store.profiles()
    #expect(again.map(\.kind) == [.kid, .grownUp], "after a relaunch: \(shown(again))")
  }

  /// A device that synced a profile on the old build stored it without its kind and read past
  /// the op. After the upgrade the same op, replayed (the app reads the family's changes again
  /// once), has the same stamp as the stored profile: it fills the kind in.
  @Test func aReplayOfTheSameWriteRestoresTheKindAfterTheUpgrade() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("mwp.store")
    do {
      let old = try ModelContainer(
        for: PreListenerKindSchema.schema, configurations: ModelConfiguration(url: url))
      let ctx = ModelContext(old)
      let mum = PreListenerKindSchema.ProfileRecord(
        id: "p1", name: "Mum", symbol: "owl", colorHex: "#3366CC", updatedAt: t(7))
      mum.deviceId = "dev-a"
      ctx.insert(mum)
      try ctx.save()
    }
    let pair = try SwiftDataStack.make(url: url)
    let upgraded = try await pair.store.profiles()
    #expect(upgraded.map(\.kind) == [.kid], "what the upgrade leaves: \(shown(upgraded))")
    let replay = Profile(
      id: "p1", name: "Mum", avatar: Avatar(symbol: "owl", colorHex: "#3366CC"), sortOrder: 0,
      updatedAt: t(7), deviceId: "dev-a", deleted: false, kind: .grownUp)
    try await pair.store.apply(.profile(replay))
    let filled = try await pair.store.profiles()
    #expect(filled.map(\.kind) == [.grownUp], "after the replay: \(shown(filled))")
    let relaunched = try await SwiftDataStack.make(url: url).store.profiles()
    #expect(relaunched.map(\.kind) == [.grownUp], "after a relaunch: \(shown(relaunched))")
  }
}
