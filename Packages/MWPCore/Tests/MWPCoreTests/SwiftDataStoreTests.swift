import Foundation
import SwiftData
import Testing

@testable import MWPCore

@Suite(.serialized) struct SwiftDataOutboxTests {
  private func op(_ n: Int) -> SyncOp {
    .state(
      ProfileState(profileId: "p\(n)", lastEpisodeId: "e", updatedAt: t(Double(n)), deviceId: "a"))
  }

  @Test func outboxPreservesOrderAndAcks() async throws {
    let box = try SwiftDataOutbox.make(inMemory: true)
    for n in 1...3 { try await box.append(op(n)) }
    let all = try await box.pending(limit: 10)
    #expect(all.map(\.seq) == [1, 2, 3])
    #expect(all.map(\.op) == [op(1), op(2), op(3)])
    #expect(try await box.pending(limit: 2).map(\.seq) == [1, 2])
    try await box.acknowledge(through: 2)
    #expect(try await box.pending(limit: 10).map(\.seq) == [3])
  }

  @Test func seqContinuesAfterDrain() async throws {
    let box = try SwiftDataOutbox.make(inMemory: true)
    try await box.append(op(1))
    try await box.acknowledge(through: 1)
    try await box.append(op(1))
    #expect(try await box.pending(limit: 10).map(\.seq) == [2])
  }

  @Test func undecodablePayloadIsQuarantinedNotBlocking() async throws {
    let c = try SwiftDataStack.makeContainer(inMemory: true)
    let box = SwiftDataOutbox(modelContainer: c)
    try await box.append(op(1))
    let ctx = ModelContext(c)
    ctx.insert(OutboxRecord(seq: 99, payload: Data("garbage".utf8)))
    try ctx.save()
    try await box.append(op(3))
    #expect(try await box.pending(limit: 10).map(\.seq) == [1, 2])
    #expect(try await box.quarantinedCount() == 1)
    try await box.acknowledge(through: 100)
    #expect(try await box.quarantinedCount() == 1)
    #expect(try await box.pending(limit: 10).isEmpty)
  }

  @Test func quarantinedRowAtQueueHeadDoesNotBlock() async throws {
    let c = try SwiftDataStack.makeContainer(inMemory: true)
    let box = SwiftDataOutbox(modelContainer: c)
    let ctx = ModelContext(c)
    ctx.insert(OutboxRecord(seq: 0, payload: Data("garbage".utf8)))
    try ctx.save()
    try await box.append(op(1))
    try await box.append(op(2))
    let rows = try await box.pending(limit: 10)
    #expect(rows.map(\.op) == [op(1), op(2)])
    #expect(try await box.quarantinedCount() == 1)
  }

  @Test func pendingSkipsManyUndecodableRowsAndStillFillsTheLimit() async throws {
    let c = try SwiftDataStack.makeContainer(inMemory: true)
    let box = SwiftDataOutbox(modelContainer: c)
    let ctx = ModelContext(c)
    for n in -250..<0 { ctx.insert(OutboxRecord(seq: n, payload: Data("garbage".utf8))) }
    try ctx.save()
    for n in 1...5 { try await box.append(op(n)) }
    #expect(try await box.pending(limit: 3).map(\.op) == [op(1), op(2), op(3)])
    #expect(try await box.quarantinedCount() == 250)
    #expect(try await box.pending(limit: 10).map(\.seq) == [1, 2, 3, 4, 5])
  }

  /// Performance sanity: a large backlog is read a page at a time, not all at once.
  @Test func pendingOnTenThousandRowsIsQuick() async throws {
    let c = try SwiftDataStack.makeContainer(inMemory: true)
    let box = SwiftDataOutbox(modelContainer: c)
    let ctx = ModelContext(c)
    for n in 1...10_000 {
      let event = ListenEvent(
        id: UUID(), profileId: "p", episodeId: "e\(n)", completedAt: t(Double(n)), deviceId: "a")
      ctx.insert(OutboxRecord(seq: n, payload: try SyncOp.encoder.encode(SyncOp.listen(event))))
    }
    try ctx.save()
    let clock = ContinuousClock()
    var rows: [(seq: Int, op: SyncOp)] = []
    let elapsed = try await clock.measure {
      for _ in 0..<20 { rows = try await box.pending(limit: 100) }
    }
    #expect(rows.map(\.seq) == Array(1...100))
    #expect(elapsed < .seconds(5), "20 pages took \(elapsed)")
  }

  @Test func seqSurvivesRelaunchOnDisk() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("mwp.store")
    do {
      let box = SwiftDataOutbox(modelContainer: try SwiftDataStack.makeContainer(url: url))
      try await box.append(op(1))
      try await box.append(op(2))
    }
    let box2 = SwiftDataOutbox(modelContainer: try SwiftDataStack.makeContainer(url: url))
    try await box2.append(op(3))
    #expect(try await box2.pending(limit: 10).map(\.seq) == [1, 2, 3])
    try await box2.acknowledge(through: 3)
    let box3 = SwiftDataOutbox(modelContainer: try SwiftDataStack.makeContainer(url: url))
    try await box3.append(op(4))
    #expect(try await box3.pending(limit: 10).map(\.seq) == [4])
  }

  @Test func familyStoreAndOutboxShareOneContainer() async throws {
    let c = try SwiftDataStack.makeContainer(inMemory: true)
    let store = SwiftDataFamilyStore(modelContainer: c)
    let box = SwiftDataOutbox(modelContainer: c)
    try await store.upsert(
      ProfileState(profileId: "p", lastEpisodeId: "e", updatedAt: t(1), deviceId: "a"))
    try await box.append(op(1))
    #expect(try await store.state(profileId: "p")?.lastEpisodeId == "e")
    #expect(try await box.pending(limit: 5).count == 1)
  }

  @Test func familyDataSurvivesRelaunchOnDisk() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("mwp.store")
    do {
      let s = SwiftDataFamilyStore(modelContainer: try SwiftDataStack.makeContainer(url: url))
      try await s.upsert(
        Profile(
          id: "p1", name: "Ada", avatar: Avatar(symbol: "star", colorHex: "#FFAA00"), sortOrder: 0,
          updatedAt: t(1), deviceId: "a", deleted: false))
    }
    let s2 = SwiftDataFamilyStore(modelContainer: try SwiftDataStack.makeContainer(url: url))
    let ps = try await s2.profiles()
    #expect(ps.first?.avatar == Avatar(symbol: "star", colorHex: "#FFAA00"))
  }

  @Test func stackMakePairSharesOneContainerOnDisk() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("mwp.store")
    do {
      let pair = try SwiftDataStack.make(url: url)
      try await pair.store.upsert(
        ProfileState(profileId: "p", lastEpisodeId: "e", updatedAt: t(1), deviceId: "a"))
      try await pair.outbox.append(op(1))
    }
    let reopened = try SwiftDataStack.make(url: url)
    #expect(try await reopened.store.state(profileId: "p")?.lastEpisodeId == "e")
    #expect(try await reopened.outbox.pending(limit: 5).map(\.seq) == [1])
    let mem = try SwiftDataStack.make(url: nil)
    #expect(try await mem.store.state(profileId: "p") == nil)
  }
}

@Suite(.serialized) struct SwiftDataOutboxRewriteTests {
  @Test func rewriteQuarantinesUndecodableRowsAndSkipsThem() async throws {
    let c = try SwiftDataStack.makeContainer(inMemory: true)
    let box = SwiftDataOutbox(modelContainer: c)
    let ctx = ModelContext(c)
    ctx.insert(OutboxRecord(seq: 0, payload: Data("garbage".utf8)))
    try ctx.save()
    try await box.append(
      .state(ProfileState(profileId: "p", lastEpisodeId: "e", updatedAt: t(1), deviceId: "old")))
    #expect(try await box.rewriteDeviceId(to: "new") == 1)
    #expect(try await box.quarantinedCount() == 1)
    let rows = try await box.pending(limit: 10)
    #expect(
      rows.map(\.op) == [
        .state(ProfileState(profileId: "p", lastEpisodeId: "e", updatedAt: t(1), deviceId: "new"))
      ])
  }

}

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
    #expect(rows.map(\.kind).sorted() == ["kid", "kid"])
    #expect(opened.map(\.kind) == [.kid, .kid])
    #expect(try await pair.store.progress(profileId: "p1", episodeId: "e1")?.positionSec == 42)
    #expect(try await pair.store.favourites(profileId: "p1").map(\.episodeId) == ["e1"])
    var bo = try #require(opened.last)
    bo.kind = .grownUp
    bo.updatedAt = t(9)
    try await pair.store.upsert(bo)
    let reopened = try SwiftDataStack.make(url: url)
    #expect(try await reopened.store.profiles().map(\.kind) == [.kid, .grownUp])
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
    #expect(try await pair.store.profiles().map(\.kind) == [.kid])  // what the upgrade leaves
    let replay = Profile(
      id: "p1", name: "Mum", avatar: Avatar(symbol: "owl", colorHex: "#3366CC"), sortOrder: 0,
      updatedAt: t(7), deviceId: "dev-a", deleted: false, kind: .grownUp)
    try await pair.store.apply(.profile(replay))
    #expect(try await pair.store.profiles().map(\.kind) == [.grownUp])
    #expect(try await SwiftDataStack.make(url: url).store.profiles().map(\.kind) == [.grownUp])
  }
}
