import Foundation
import MWPCore
import Testing

typealias OutboxFactory = @Sendable () throws -> any SyncOutbox

let outboxFactories: [OutboxFactory] = [
  { InMemoryOutbox() },
  { try SwiftDataOutbox.make(inMemory: true) },
]

private let listenId = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!

private func stateOp(_ n: Int, dev: String = "old") -> SyncOp {
  .state(
    ProfileState(profileId: "p\(n)", lastEpisodeId: "e", updatedAt: t(Double(n)), deviceId: dev))
}

private func allOps(dev: String) -> [SyncOp] {
  [
    .profile(
      Profile(
        id: "p1", name: "Ada", avatar: Avatar(symbol: "star", colorHex: "#FFAA00"), sortOrder: 0,
        updatedAt: t(1), deviceId: dev, deleted: false)),
    .progress(
      EpisodeProgress(
        profileId: "p1", episodeId: "e1", positionSec: 12, updatedAt: t(2), deviceId: dev)),
    stateOp(3, dev: dev),
    .listen(
      ListenEvent(
        id: listenId, profileId: "p1", episodeId: "e1", completedAt: t(4), deviceId: dev)),
    .favourite(
      Favourite(
        profileId: "p1", episodeId: "e1", isFavourite: true, updatedAt: t(5), deviceId: dev)),
  ]
}

@Suite struct OutboxContractTests {
  @Test(arguments: outboxFactories)
  func quarantineExcludesFromPendingAndSurvivesAck(_ make: OutboxFactory) async throws {
    let box = try make()
    for n in 1...3 { try await box.append(stateOp(n)) }
    try await box.quarantine(seq: 2)
    #expect(try await box.pending(limit: 10).map(\.seq) == [1, 3])
    #expect(try await box.quarantinedCount() == 1)
    try await box.acknowledge(through: 1_000)
    #expect(try await box.pending(limit: 10).isEmpty)
    #expect(try await box.quarantinedCount() == 1)
  }

  @Test(arguments: outboxFactories)
  func quarantineUnknownOrRepeatedIsNoOp(_ make: OutboxFactory) async throws {
    let box = try make()
    try await box.append(stateOp(1))
    try await box.quarantine(seq: 42)
    #expect(try await box.quarantinedCount() == 0)
    try await box.quarantine(seq: 1)
    try await box.quarantine(seq: 1)
    #expect(try await box.quarantinedCount() == 1)
  }

  @Test(arguments: outboxFactories)
  func rewriteChangesEveryOpKindAndKeepsOrderAndListenId(_ make: OutboxFactory) async throws {
    let box = try make()
    for op in allOps(dev: "old") { try await box.append(op) }
    #expect(try await box.rewriteDeviceId(to: "new") == 5)
    let rows = try await box.pending(limit: 10)
    #expect(rows.map(\.seq) == [1, 2, 3, 4, 5])
    #expect(rows.map(\.op) == allOps(dev: "new"))
    guard case .listen(let l) = rows[3].op else {
      Issue.record("expected listen")
      return
    }
    #expect(l.id == listenId)
  }

  @Test(arguments: outboxFactories)
  func rewriteLeavesQuarantinedRowsUntouched(_ make: OutboxFactory) async throws {
    let box = try make()
    for n in 1...3 { try await box.append(stateOp(n)) }
    try await box.quarantine(seq: 2)
    #expect(try await box.rewriteDeviceId(to: "new") == 2)
    #expect(
      try await box.pending(limit: 10).map(\.op) == [
        stateOp(1, dev: "new"), stateOp(3, dev: "new"),
      ])
    #expect(try await box.quarantinedCount() == 1)
  }

  @Test(arguments: outboxFactories)
  func rewriteOnEmptyReturnsZero(_ make: OutboxFactory) async throws {
    let box = try make()
    #expect(try await box.rewriteDeviceId(to: "new") == 0)
  }

  // MARK: Compaction (LWW: only the latest write per key matters)

  private static func progressOp(_ ep: String, _ pos: Double, at: Double) -> SyncOp {
    .progress(
      EpisodeProgress(
        profileId: "p1", episodeId: ep, positionSec: pos, updatedAt: t(at), deviceId: "d"))
  }

  private static func profileOp(_ name: String, at: Double) -> SyncOp {
    .profile(
      Profile(
        id: "p1", name: name, avatar: Avatar(symbol: "star", colorHex: "#FFAA00"), sortOrder: 0,
        updatedAt: t(at), deviceId: "d", deleted: false))
  }

  private static func listenOp(_ n: Int) -> SyncOp {
    .listen(
      ListenEvent(
        id: UUID(), profileId: "p1", episodeId: "e1", completedAt: t(Double(n)), deviceId: "d"))
  }

  @Test(arguments: outboxFactories)
  func appendCompactsProgressStateAndProfileButNeverListens(_ make: OutboxFactory) async throws {
    let box = try make()
    let l1 = Self.listenOp(1)
    let l2 = Self.listenOp(2)
    try await box.append(Self.progressOp("e1", 10, at: 1))  // 1: superseded by 6
    try await box.append(Self.progressOp("e2", 20, at: 2))  // 2: kept (other episode)
    try await box.append(stateOp(1, dev: "d"))  // 3: superseded by 7
    try await box.append(Self.profileOp("Ada", at: 3))  // 4: superseded by 8
    try await box.append(l1)  // 5
    try await box.append(Self.progressOp("e1", 30, at: 6))  // 6
    try await box.append(
      .state(ProfileState(profileId: "p1", lastEpisodeId: "e9", updatedAt: t(7), deviceId: "d")))
    try await box.append(Self.profileOp("Ava", at: 8))  // 8
    try await box.append(l2)  // 9
    let rows = try await box.pending(limit: 100)
    #expect(rows.map(\.seq) == [2, 5, 6, 7, 8, 9])
    #expect(
      rows.map(\.op) == [
        Self.progressOp("e2", 20, at: 2), l1, Self.progressOp("e1", 30, at: 6),
        .state(ProfileState(profileId: "p1", lastEpisodeId: "e9", updatedAt: t(7), deviceId: "d")),
        Self.profileOp("Ava", at: 8), l2,
      ])
  }

  @Test(arguments: outboxFactories)
  func compactionNeverDropsAWriteThatWinsLWW(_ make: OutboxFactory) async throws {
    let box = try make()
    try await box.append(Self.progressOp("e1", 50, at: 9))
    try await box.append(Self.progressOp("e1", 10, at: 5))  // older clock: does not evict
    #expect(try await box.pending(limit: 10).map(\.seq) == [1, 2])
  }

  @Test(arguments: outboxFactories)
  func compactionLeavesQuarantinedRowsAlone(_ make: OutboxFactory) async throws {
    let box = try make()
    try await box.append(Self.progressOp("e1", 10, at: 1))
    try await box.quarantine(seq: 1)
    try await box.append(Self.progressOp("e1", 20, at: 2))
    #expect(try await box.quarantinedCount() == 1)
    #expect(try await box.pending(limit: 10).map(\.seq) == [2])
  }

  /// An in-flight batch may already carry the old row: the newer op gets a new seq, so the
  /// batch's acknowledge can never delete it.
  @Test(arguments: outboxFactories)
  func newerOpAppendedDuringAnInFlightBatchSurvivesItsAcknowledge(_ make: OutboxFactory)
    async throws
  {
    let box = try make()
    try await box.append(Self.listenOp(1))
    try await box.append(Self.progressOp("e1", 10, at: 1))
    let batch = try await box.pending(limit: 100)
    #expect(batch.map(\.seq) == [1, 2])
    try await box.append(Self.progressOp("e1", 20, at: 2))
    try await box.acknowledge(through: batch.last!.seq)
    let rest = try await box.pending(limit: 100)
    #expect(rest.map(\.seq) == [3])
    #expect(rest.map(\.op) == [Self.progressOp("e1", 20, at: 2)])
  }

  @Test(arguments: outboxFactories)
  func pendingHonoursLimitInSeqOrder(_ make: OutboxFactory) async throws {
    let box = try make()
    for n in 1...7 { try await box.append(stateOp(n)) }
    try await box.quarantine(seq: 2)
    #expect(try await box.pending(limit: 3).map(\.seq) == [1, 3, 4])
  }

  // MARK: Favourites: compaction and holding back

  private static func heartOp(_ ep: String, _ on: Bool, at: Double, profile: String = "p1")
    -> SyncOp
  {
    .favourite(
      Favourite(
        profileId: profile, episodeId: ep, isFavourite: on, updatedAt: t(at), deviceId: "d"))
  }

  @Test(arguments: outboxFactories)
  func appendCompactsFavouritesPerProfileAndStory(_ make: OutboxFactory) async throws {
    let box = try make()
    try await box.append(Self.heartOp("e1", true, at: 1))  // 1: superseded by 4
    try await box.append(Self.heartOp("e1", true, at: 2, profile: "p2"))  // 2: other profile
    try await box.append(Self.heartOp("e2", true, at: 3))  // 3: other story
    try await box.append(Self.heartOp("e1", false, at: 4))  // 4
    let rows = try await box.pending(limit: 10)
    #expect(rows.map(\.seq) == [2, 3, 4])
    #expect(rows.last?.op == Self.heartOp("e1", false, at: 4))
  }

  @Test(arguments: outboxFactories)
  func holdingBackAKindSkipsItWithoutLosingItOrStarvingTheRest(_ make: OutboxFactory)
    async throws
  {
    let box = try make()
    for n in 1...5 { try await box.append(Self.heartOp("e\(n)", true, at: Double(n))) }  // 1-5
    try await box.append(stateOp(6))  // 6
    try await box.append(Self.listenOp(7))  // 7
    let held: Set<String> = ["favourite"]
    // The limit counts only rows that can be sent, so held rows never crowd out the rest.
    let batch = try await box.pending(limit: 2, holding: held)
    #expect(batch.map(\.seq) == [6, 7])
    try await box.acknowledge(through: batch.last!.seq, holding: held)
    #expect(try await box.pending(limit: 10, holding: held).isEmpty)
    // The held hearts are still queued, in order, and go out once nothing is held.
    #expect(try await box.pending(limit: 10).map(\.seq) == [1, 2, 3, 4, 5])
    #expect(try await box.quarantinedCount() == 0)
  }

  @Test(arguments: outboxFactories)
  func aHeldHeartIsStillCompactedByANewerOne(_ make: OutboxFactory) async throws {
    let box = try make()
    try await box.append(Self.heartOp("e1", true, at: 1))
    try await box.append(Self.heartOp("e1", false, at: 2))
    #expect(try await box.pending(limit: 10).map(\.op) == [Self.heartOp("e1", false, at: 2)])
  }

  @Test(arguments: outboxFactories)
  func holdingNothingBehavesAsBefore(_ make: OutboxFactory) async throws {
    let box = try make()
    try await box.append(Self.heartOp("e1", true, at: 1))
    try await box.append(stateOp(2))
    #expect(try await box.pending(limit: 10, holding: []).map(\.seq) == [1, 2])
    try await box.acknowledge(through: 2, holding: [])
    #expect(try await box.pending(limit: 10).isEmpty)
  }

  // MARK: Batches (one write for every listener's place)

  private static func placeOp(_ profile: String, _ pos: Double, at: Double) -> SyncOp {
    .progress(
      EpisodeProgress(
        profileId: profile, episodeId: "e1", positionSec: pos, updatedAt: t(at), deviceId: "d"))
  }

  @Test(arguments: outboxFactories)
  func aBatchIsQueuedInOrderAndCompactedLikeSingleAppends(_ make: OutboxFactory) async throws {
    let box = try make()
    try await box.append(Self.placeOp("p1", 10, at: 1))  // 1, superseded below
    try await box.append(stateOp(9))  // 2
    try await box.append(contentsOf: [
      Self.placeOp("p1", 30, at: 3), Self.placeOp("p2", 30, at: 3),
    ])  // 3, 4
    let pending = try await box.pending(limit: 10)
    #expect(pending.map(\.seq) == [2, 3, 4])
    #expect(
      pending.map(\.op) == [
        stateOp(9), Self.placeOp("p1", 30, at: 3), Self.placeOp("p2", 30, at: 3),
      ])
    // A later single append goes on numbering after the batch.
    try await box.append(stateOp(10))
    #expect(try await box.pending(limit: 10).map(\.seq) == [2, 3, 4, 5])
  }

  @Test(arguments: outboxFactories)
  func anEmptyBatchQueuesNothing(_ make: OutboxFactory) async throws {
    let box = try make()
    try await box.append(contentsOf: [SyncOp]())
    #expect(try await box.pending(limit: 10).isEmpty)
  }

  // MARK: Removing everything (switching family)

  @Test(arguments: outboxFactories)
  func removeAllDropsPendingAndQuarantinedRowsButSeqKeepsCounting(_ make: OutboxFactory)
    async throws
  {
    let box = try make()
    for n in 1...3 { try await box.append(stateOp(n)) }
    try await box.quarantine(seq: 2)

    try await box.removeAll()

    #expect(try await box.pending(limit: 10).isEmpty)
    #expect(try await box.pending(limit: 10, holding: ["state"]).isEmpty)
    #expect(try await box.quarantinedCount() == 0)
    #expect(try await box.rewriteDeviceId(to: "new") == 0)
    // An ack still in flight for the old rows can never take a new row: seq is not reused.
    try await box.append(stateOp(4))
    #expect(try await box.pending(limit: 10).map(\.seq) == [4])
  }
}
