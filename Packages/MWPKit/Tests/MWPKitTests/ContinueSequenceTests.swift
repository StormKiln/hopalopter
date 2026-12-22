import Foundation
import MWPCore
import Testing

@testable import MWPKit

private let e1 = "legends-s1-e01"
private let e2 = "legends-s1-e02"

/// Which story Continue offers when the listeners, or another device, change what was last played.
@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct ContinueSequenceTests {
  func dur(_ h: Harness, _ id: String) throws -> Double {
    let i = try #require(h.catalog.index)
    return try #require(i.episode(id)).durationSec
  }
  func at(_ h: Harness, _ t: Double) async {
    h.player.currentTime = t
    await h.send(.time(t))
  }
  func ipad(_ h: Harness, _ p: String, _ ep: String, plus: Double = 1) async throws {
    let s = try #require(await h.store.state(profileId: p)).updatedAt
    try await h.store.upsert(
      ProfileState(profileId: p, lastEpisodeId: ep, updatedAt: s + plus, deviceId: "ipad"))
  }

  /// Heard past 90%, then the listeners change: the finished story is not started again.
  @Test func aListenerChangeAfterTheCreditKeepsTheOtherDevicesStory() async throws {
    let h = try await Harness()
    let d = try dur(h, e1)
    h.engine.sleepTimer.set(.endOfStory)
    await h.engine.play(episodeId: e1, listeners: [a, b], reason: .userSelected)
    await at(h, d * 0.95)
    try await ipad(h, a, "tales-s1-e01")
    await h.engine.changeListeners([a])
    await h.send(.ended)
    #expect(await h.engine.continueTarget()?.episode.id == "tales-s1-e01")
  }

  /// The same for one who left after the credit and was added back.
  @Test func aCreditedListenerWhoLeavesAndComesBackIsNotOfferedTheStoryAgain() async throws {
    let h = try await Harness()
    let d = try dur(h, e1)
    h.engine.sleepTimer.set(.endOfStory)
    await h.engine.play(episodeId: e1, listeners: [a, b], reason: .userSelected)
    await at(h, d * 0.95)
    await h.engine.changeListeners([a])
    try await ipad(h, b, "tales-s1-e01")
    await h.engine.changeListeners([a, b])
    await h.send(.ended)
    #expect(await h.engine.continueTarget()?.episode.id == "tales-s1-e01")
  }

  /// The speaker went on to a story with a place past 90% from an old visit: that is no credit for
  /// this play-through, so finishing it counts.
  @Test func anOldPlacePastNinetyIsNotAListenOfTheStoryTheSpeakerIsOn() async throws {
    let h = try await Harness()
    let d = try dur(h, e2)
    try await h.store.insert(
      ListenEvent(id: UUID(), profileId: a, episodeId: e2, completedAt: old, deviceId: "dev"))
    try await h.seed(a, e2, d * 0.93)
    try await h.store.upsert(
      ProfileState(profileId: a, lastEpisodeId: e1, updatedAt: old + 100, deviceId: "dev"))
    let remote = FakeAudioPlayer()
    await h.engine.switchPlayer(to: remote, kind: .remote)
    await h.engine.adoptRemote(episodeId: e2, listeners: [a], position: 100, playing: true)
    remote.currentTime = d * 0.97
    remote.emit(.time(d * 0.97))
    await remote.drain()
    await h.engine.unload()
    let t = await h.engine.continueTarget()?.episode.id
    #expect(t != e2, "offered again: \(String(describing: t))")
  }

  /// Another device whose clock is ahead has the later state: resuming can't change it.
  @Test func resumingUnderANewerStateReportsNoChange() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: e1, listeners: [a], reason: .userSelected)
    h.player.currentTime = 40
    await h.engine.pause()
    try await ipad(h, a, e2, plus: 100_000)
    var changes = 0
    h.engine.onPlaceChanged = { changes += 1 }
    for _ in 0..<3 {
      await h.engine.resume()
      await h.engine.pause()
    }
    #expect(changes == 0, "reported changes with nothing changed")
  }

  /// Resuming over another device's story tells the downloader the place changed.
  @Test func resumingOverAnotherStoryReportsTheChange() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: e1, listeners: [a], reason: .userSelected)
    h.player.currentTime = 40
    await h.engine.pause()
    let state = try #require(await h.store.state(profileId: a))
    try await h.store.upsert(
      ProfileState(profileId: a, lastEpisodeId: e2, updatedAt: state.updatedAt, deviceId: "zzz"))
    #expect(try await h.store.state(profileId: a)?.lastEpisodeId == e2)
    var changes = 0
    h.engine.onPlaceChanged = { changes += 1 }
    try await Task.sleep(for: .milliseconds(20))
    await h.engine.resume()
    #expect(changes == 1)
  }

  /// One finished it, then the other started it and stopped at the start: both are offered it.
  @Test func aStoryAnotherSelectedListenerStartedSinceIsOffered() async throws {
    let h = try await Harness()
    h.engine.sleepTimer.set(.endOfStory)
    await h.engine.play(episodeId: e1, listeners: [a], reason: .userSelected)
    await h.send(.time(100), .ended)
    await h.engine.play(episodeId: e1, listeners: [b], reason: .startOver)
    h.player.currentTime = 0
    await h.engine.unload()
    await h.engine.changeListeners([a, b])
    #expect(await h.engine.continueTarget()?.episode.id == e1)
  }

  /// One finished it, the other is part way through.
  @Test func aStoryOneListenerIsPartWayThroughIsOffered() async throws {
    let h = try await Harness()
    try await h.seed(b, e1, 120)
    h.engine.sleepTimer.set(.endOfStory)
    await h.engine.play(episodeId: e1, listeners: [a], reason: .userSelected)
    await h.send(.time(100), .ended)
    await h.engine.unload()
    await h.engine.changeListeners([a, b])
    let t = await h.engine.continueTarget()
    #expect(t?.episode.id == e1)
  }
}
