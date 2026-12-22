import Foundation
import MWPCore
import Testing

@testable import MWPKit

private let e1 = "legends-s1-e01"

/// Playing a story again counts as another listen only if it had been heard past 90%.
@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct ReplayListenTests {
  func playing(_ listeners: [String] = [a]) async throws -> (h: Harness, duration: Double) {
    let h = try await Harness()
    let index = try #require(h.catalog.index)
    let duration = try #require(index.episode(e1)).durationSec
    h.engine.sleepTimer.set(.endOfStory)
    await h.engine.play(episodeId: e1, listeners: listeners, reason: .userSelected)
    return (h, duration)
  }

  @Test func previousPastNinetyStartsAnotherListen() async throws {
    let (h, d) = try await playing()
    await h.send(.time(d * 0.95))
    #expect(try await h.listens(a, e1) == 1)
    await h.engine.previous()
    #expect(try await h.listens(a, e1) == 1)  // not until it is heard again
    await h.send(.time(d * 0.5))
    #expect(try await h.listens(a, e1) == 1)
    await h.send(.time(d * 0.95), .ended)
    #expect(try await h.listens(a, e1) == 2)
    #expect(h.player.loads.count == 1)
  }

  /// The place counts, not when the last tick came.
  @Test func previousJustPastNinetyBeforeAnyTickCountsBoth() async throws {
    let (h, d) = try await playing()
    h.player.currentTime = d * 0.91
    await h.engine.previous()
    #expect(try await h.listens(a, e1) == 1)
    await h.send(.time(d * 0.95))
    #expect(try await h.listens(a, e1) == 2)
  }

  @Test func startingOverBeforeNinetyIsTheSameListen() async throws {
    let (h, d) = try await playing()
    await h.send(.time(d * 0.8))
    await h.engine.previous()
    await h.send(.time(d * 0.8))
    await h.engine.previous()
    await h.send(.time(d * 0.95), .ended)
    #expect(try await h.listens(a, e1) == 1)
  }

  @Test func draggingBackToTheStartIsAReplayButNotPartOfTheWay() async throws {
    let (h, d) = try await playing()
    await h.send(.time(d * 0.95))
    await h.engine.seek(to: d * 0.5)
    await h.send(.time(d * 0.95))
    #expect(try await h.listens(a, e1) == 1)
    await h.engine.seek(to: 2)
    await h.send(.time(d * 0.95))
    #expect(try await h.listens(a, e1) == 2)
  }

  /// A position from before the jump, handled after it, is not the replay's.
  @Test func aLatePositionFromBeforeTheJumpIsNotTheReplays() async throws {
    let (h, d) = try await playing()
    await h.send(.time(d * 0.95))
    h.player.onSeek = { h.emit(.time(d * 0.95)) }
    await h.engine.previous()
    h.player.onSeek = nil
    await h.drain()
    #expect(try await h.listens(a, e1) == 1)
    #expect(try await h.saved(a, e1) == 0)
    await h.send(.time(3), .time(d * 0.95))
    #expect(try await h.listens(a, e1) == 2)
  }

  /// Heard past 90%, taken back to its start and stopped there: it is still the one to continue.
  @Test func aReplayStoppedAtItsStartIsOffered() async throws {
    let (h, d) = try await playing()
    await h.send(.time(d * 0.95))
    await h.engine.previous()
    await h.engine.unload()
    #expect(await h.engine.continueTarget()?.episode.id == e1)
  }

  @Test func everyListenerGetsTheReplay() async throws {
    let (h, d) = try await playing([a, b])
    await h.send(.time(d * 0.95))
    await h.engine.previous()
    await h.send(.time(d * 0.95))
    #expect(try await h.listens(a, e1) == 2)
    #expect(try await h.listens(b, e1) == 2)
  }

  /// A listener change during the replay carries nothing over from the first time.
  @Test func aListenerChangeDuringTheReplayKeepsIt() async throws {
    let (h, d) = try await playing()
    await h.send(.time(d * 0.95))
    await h.engine.previous()
    await h.engine.changeListeners([a, b])
    await h.send(.time(d * 0.95))
    #expect(try await h.listens(a, e1) == 2)
    #expect(try await h.listens(b, e1) == 1)
  }

  /// The app was closed past 90%: carrying on from there is the same listen.
  @Test(arguments: [false, true]) func carryingOnPastNinetyAfterARelaunchIsTheSameListen(
    fromAList: Bool
  ) async throws {
    let h = try await Harness()
    let index = try #require(h.catalog.index)
    let d = try #require(index.episode(e1)).durationSec
    let heard = old + 50
    try await h.store.upsert(
      ProfileState(profileId: a, lastEpisodeId: e1, updatedAt: old, deviceId: "dev"))
    try await h.store.insert(
      ListenEvent(id: UUID(), profileId: a, episodeId: e1, completedAt: heard, deviceId: "dev"))
    try await h.seed(a, e1, d * 0.92)
    h.engine.sleepTimer.set(.endOfStory)
    if fromAList {
      await h.engine.play(list: [e1], shuffled: false, listeners: [a])
    } else {
      await h.engine.play(episodeId: e1, listeners: [a], reason: .userSelected)
    }
    #expect(h.player.loads.last?.startAt == d * 0.92)
    await h.send(.time(d * 0.95), .ended)
    #expect(try await h.listens(a, e1) == 1)
    #expect(await h.engine.continueTarget()?.episode.id != e1)
  }
}
