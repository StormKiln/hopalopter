import Foundation
import MWPCore
import Testing

@testable import MWPKit

@MainActor final class ResumerClock {
  var now = Date(timeIntervalSince1970: 1_800_000_000)
}

@MainActor final class FakeResuming: DownloadResuming {
  var incomplete: Set<String> = []
  private(set) var asked: [String] = []
  private(set) var resumed: [String] = []
  private(set) var pendingRuns = 0
  /// Every call in order: "pending" for stories, the collection id for a collection.
  private(set) var calls: [String] = []
  /// While set, `resumePending` waits here once it has started.
  var hold: Gate?
  func resumePending(index: CatalogIndex) async {
    pendingRuns += 1
    calls.append("pending")
    await hold?.pass()
  }
  func resumeIfIncomplete(_ collectionId: String, index: CatalogIndex) async -> Bool {
    asked.append(collectionId)
    calls.append(collectionId)
    guard incomplete.contains(collectionId) else { return false }
    resumed.append(collectionId)
    return true
  }
}

@Suite(.serialized) @MainActor struct DownloadResumerTests {
  func index() async throws -> CatalogIndex {
    let fixtureDir = try #require(Bundle.module.url(forResource: "catalog", withExtension: "json"))
      .deletingLastPathComponent()
    let catalog = CatalogStore(
      provider: FixedProvider(endpoint: ContentEndpoint(cdnBase: fixtureDir, audioKey: "")),
      cacheDirectory: tempDir())
    await catalog.load()
    return try #require(catalog.index)
  }

  @Test func asksEveryCollectionAndResumesOnlyIncompleteOnes() async throws {
    let downloads = FakeResuming()
    downloads.incomplete = ["tales"]
    let clock = ResumerClock()
    let resumer = DownloadResumer(downloads: downloads, now: { clock.now })
    await resumer.resume(index: try await index())
    #expect(downloads.asked == ["legends", "tales"])
    #expect(downloads.resumed == ["tales"])
    #expect(downloads.pendingRuns == 1)  // stories that never finished are queued too
    #expect(downloads.calls == ["pending", "legends", "tales"])  // before any collection
  }

  @Test func becomingActiveRetriesAtMostEveryFiveMinutes() async throws {
    let downloads = FakeResuming()
    downloads.incomplete = ["legends"]
    let clock = ResumerClock()
    let resumer = DownloadResumer(downloads: downloads, now: { clock.now })
    let idx = try await index()
    await resumer.resume(index: idx)  // launch
    #expect(downloads.resumed == ["legends"])
    clock.now += 60
    await resumer.resumeIfDue(index: idx)
    #expect(downloads.resumed == ["legends"])  // too soon
    #expect(downloads.pendingRuns == 1)
    clock.now += 240
    await resumer.resumeIfDue(index: idx)
    #expect(downloads.resumed == ["legends", "legends"])
    #expect(downloads.pendingRuns == 2)
  }

  @Test func aKeyChangeWhileRunningQueuesOneFollowUpRun() async throws {
    let downloads = FakeResuming()
    let gate = Gate()
    downloads.hold = gate
    let resumer = DownloadResumer(downloads: downloads)
    let idx = try await index()
    let first = Task { await resumer.resume(index: idx) }
    try await waitUntil("running") { downloads.pendingRuns == 1 }

    await resumer.resume(index: idx)  // the audio key changed: not dropped
    await resumer.resume(index: idx)  // ...and two changes make one more run, not two
    #expect(downloads.pendingRuns == 1)  // it did not start a second run beside the first

    downloads.hold = nil
    await gate.release()
    await first.value
    #expect(downloads.pendingRuns == 2)
    #expect(downloads.calls == ["pending", "legends", "tales", "pending", "legends", "tales"])
  }

  @Test func theFollowUpRunUsesTheNewestCatalog() async throws {
    let downloads = FakeResuming()
    let gate = Gate()
    downloads.hold = gate
    let resumer = DownloadResumer(downloads: downloads)
    let idx = try await index()
    let first = Task { await resumer.resume(index: idx) }
    try await waitUntil("running") { downloads.pendingRuns == 1 }
    await resumer.resume(
      index: CatalogIndex(Catalog(version: 2, collections: [], seasons: [], episodes: [])))
    downloads.hold = nil
    await gate.release()
    await first.value
    #expect(downloads.calls == ["pending", "legends", "tales", "pending"])  // no collections left
  }

  @Test func collectionsAreLeftAloneWhenTheResumerOnlyFinishesStories() async throws {
    let downloads = FakeResuming()
    downloads.incomplete = ["legends"]
    let resumer = DownloadResumer(downloads: downloads, resumesCollections: false)
    await resumer.resume(index: try await index())
    #expect(downloads.calls == ["pending"])
  }
}
