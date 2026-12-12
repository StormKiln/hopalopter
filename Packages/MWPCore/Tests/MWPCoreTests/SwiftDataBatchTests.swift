import Foundation
import Testing

@testable import MWPCore

/// Battery (#116): a batch is one SQLite transaction, however many places or ops it holds.
@Suite struct SwiftDataBatchTests {
  private func place(_ profile: String, _ pos: Double) -> EpisodeProgress {
    EpisodeProgress(
      profileId: profile, episodeId: "e1", positionSec: pos, updatedAt: t(pos), deviceId: "d")
  }

  @Test func aBatchOfOpsIsOneSave() async throws {
    let box = try SwiftDataOutbox.make(inMemory: true)
    let saves = await box.countSaves()
    try await box.append(contentsOf: ["p1", "p2", "p3"].map { .progress(place($0, 10)) })
    #expect(saves.count == 1)
    try await box.append(.progress(place("p1", 20)))
    #expect(saves.count == 2)
    try await box.append(contentsOf: [])
    #expect(saves.count == 2)  // nothing to write: no save
    #expect(try await box.pending(limit: 10).count == 3)  // p1 compacted to its latest
  }

  @Test func aBatchOfPlacesIsOneSave() async throws {
    let store = try SwiftDataFamilyStore.make(inMemory: true)
    let saves = await store.countSaves()
    try await store.upsert(["p1", "p2", "p3"].map { place($0, 10) })
    #expect(saves.count == 1)
    try await store.upsert(place("p1", 20))
    #expect(saves.count == 2)
    try await store.upsert([place("p1", 5)])  // older: nothing changes, nothing saved
    #expect(saves.count == 2)
    #expect(try await store.progress(profileId: "p2", episodeId: "e1")?.positionSec == 10)
  }
}
