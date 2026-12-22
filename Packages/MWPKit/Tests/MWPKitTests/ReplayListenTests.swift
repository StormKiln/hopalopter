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
    await h.send(.time(4), .time(d * 0.95))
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
    await h.send(.time(4), .time(d * 0.95))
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
    await h.send(.time(4), .time(d * 0.95))
    #expect(try await h.listens(a, e1) == 2)
    #expect(try await h.listens(b, e1) == 2)
  }

  /// A listener change during the replay carries nothing over from the first time.
  @Test func aListenerChangeDuringTheReplayKeepsIt() async throws {
    let (h, d) = try await playing()
    await h.send(.time(d * 0.95))
    await h.engine.previous()
    await h.engine.changeListeners([a, b])
    await h.send(.time(4), .time(d * 0.95))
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

  /// Past 90% here, then moved to a speaker.
  func casting() async throws -> (
    h: Harness, remote: FakeRemoteMedia, ticker: ManualTicker, duration: Double
  ) {
    let (h, d) = try await playing()
    await h.send(.time(d * 0.95))
    let remote = FakeRemoteMedia()
    let ticker = ManualTicker()
    await h.engine.switchPlayer(to: CastAudioPlayer(remote: remote, ticker: ticker), kind: .remote)
    #expect(try await h.listens(a, e1) == 1)
    return (h, remote, ticker, d)
  }

  /// The speaker still reports the place of its load after Previous, then 0:00 (which says no
  /// position), and only then a place in the replay.
  @Test(arguments: [true, false]) func aSpeakersOldPlaceIsNotTheReplays(buffers: Bool) async throws
  {
    let (h, remote, ticker, d) = try await casting()
    await h.engine.previous()
    remote.position = d * 0.95
    remote.report(.paused(d * 0.95), item: remote.ours(e1))
    remote.position = 0
    remote.report(buffers ? .buffering : .playing(0), item: remote.ours(e1))
    await h.engine.pause()
    #expect(try await h.listens(a, e1) == 1)
    #expect(try await h.saved(a, e1) == 0)
    await h.engine.resume()
    remote.position = 3
    remote.report(.playing(3), item: remote.ours(e1))
    ticker.tick()
    await h.engine.flush()
    #expect(try await h.saved(a, e1) == 3)
    remote.position = d * 0.95
    remote.report(.playing(d * 0.95), item: remote.ours(e1))
    await h.engine.flush()
    #expect(try await h.listens(a, e1) == 2)
  }

  /// The replay was heard on the speaker while the app was suspended: it counts.
  @Test func aReplayHeardWhileTheAppSleptCounts() async throws {
    let clock = ReplayClock()
    let h = try await Harness(clock: clock)
    let index = try #require(h.catalog.index)
    let d = try #require(index.episode(e1)).durationSec
    await h.engine.play(episodeId: e1, listeners: [a], reason: .userSelected)
    await h.send(.time(d * 0.95))
    clock.advance(1)
    await h.engine.previous()
    await h.send(.time(d * 0.95))
    #expect(try await h.listens(a, e1) == 1)
    clock.advance(d)
    await h.send(.time(d * 0.95))
    #expect(try await h.listens(a, e1) == 2)
  }

  /// The story ends just as Previous is tapped.
  @Test func theOldEndIsNotTheReplays() async throws {
    let (h, d) = try await playing()
    await h.send(.time(d - 0.2))
    h.player.onSeek = { h.emit(.ended) }
    await h.engine.previous()
    h.player.onSeek = nil
    await h.drain()
    #expect(try await h.listens(a, e1) == 1)
  }

  /// The same on a speaker, which goes on to its next story.
  @Test func theSpeakersMoveAtTheOldEndIsNotTheReplays() async throws {
    let (h, d) = try await playing()
    h.engine.sleepTimer.set(.off)
    let remote = FakeAudioPlayer()
    await h.engine.switchPlayer(to: remote, kind: .remote)
    remote.emit(.time(d - 0.2))
    await remote.drain()
    remote.onSeek = {
      remote.emit(.itemChanged(episodeId: "legends-s1-e02", finished: true, catchingUp: false))
    }
    await h.engine.previous()
    remote.onSeek = nil
    await remote.drain()
    #expect(h.engine.current?.id == "legends-s1-e02")
    #expect(try await h.listens(a, e1) == 1)
  }

  /// The place is saved with the listen, so an app closed straight after knows it was counted.
  @Test func thePlaceIsSavedWhenTheListenIsCounted() async throws {
    let h = try await Harness(clock: ReplayClock())
    let index = try #require(h.catalog.index)
    let d = try #require(index.episode(e1)).durationSec
    await h.engine.play(episodeId: e1, listeners: [a], reason: .userSelected)
    await h.send(.time(d * 0.9 - 5), .time(d * 0.9 + 1))
    #expect(try await h.listens(a, e1) == 1)
    #expect(try await h.saved(a, e1) == d * 0.9 + 1)
    await h.send(.time(d * 0.9 + 3))
    #expect(try await h.saved(a, e1) == d * 0.9 + 1)  // once, not on every tick after
  }

  /// One heard it past 90%, the other is half way: starting from half way is no replay.
  @Test func joiningAnotherListenersPlaceIsNotAReplay() async throws {
    let h = try await Harness()
    let index = try #require(h.catalog.index)
    let d = try #require(index.episode(e1)).durationSec
    try await h.store.upsert(
      ProfileState(profileId: a, lastEpisodeId: e1, updatedAt: old, deviceId: "dev"))
    try await h.store.insert(
      ListenEvent(id: UUID(), profileId: a, episodeId: e1, completedAt: old + 50, deviceId: "dev"))
    try await h.seed(a, e1, d * 0.95)
    try await h.seed(b, e1, d * 0.5)
    await h.engine.play(episodeId: e1, listeners: [a, b], reason: .userSelected)
    #expect(h.player.loads.last?.startAt == d * 0.5)
    await h.send(.time(d * 0.96))
    #expect(try await h.listens(a, e1) == 1)
    #expect(try await h.listens(b, e1) == 1)
  }

  /// Past 90%, back part of the way, and the app was closed there: still the same listen, also
  /// when it is carried on from a speaker.
  @Test(arguments: [true, false]) func backPartOfTheWayAndRelaunchedIsTheSameListen(
    onASpeaker: Bool
  ) async throws {
    let h = try await Harness()
    let index = try #require(h.catalog.index)
    let d = try #require(index.episode(e1)).durationSec
    try await h.store.upsert(
      ProfileState(profileId: a, lastEpisodeId: e1, updatedAt: old, deviceId: "dev"))
    try await h.store.insert(
      ListenEvent(id: UUID(), profileId: a, episodeId: e1, completedAt: old + 50, deviceId: "dev"))
    try await h.seed(a, e1, d * 0.85)
    var player = h.player
    if onASpeaker {
      player = FakeAudioPlayer()
      await h.engine.switchPlayer(to: player, kind: .remote)
      await h.engine.adoptRemote(
        episodeId: e1, listeners: [a], position: d * 0.85, playing: true)
    } else {
      await h.engine.play(episodeId: e1, listeners: [a], reason: .userSelected)
    }
    #expect(player.loads.last?.startAt == d * 0.85)
    player.emit(.time(d * 0.95))
    await player.drain()
    #expect(try await h.listens(a, e1) == 1)
  }

  /// A replay was under way when the app was closed: carrying it on past 90% counts it.
  @Test func aReplayCarriedOnAfterARelaunchCounts() async throws {
    let h = try await Harness()
    let index = try #require(h.catalog.index)
    let d = try #require(index.episode(e1)).durationSec
    try await h.store.insert(
      ListenEvent(id: UUID(), profileId: a, episodeId: e1, completedAt: old, deviceId: "dev"))
    try await h.store.upsert(
      ProfileState(profileId: a, lastEpisodeId: e1, updatedAt: old + 50, deviceId: "dev"))
    try await h.seed(a, e1, d * 0.85)
    await h.engine.play(episodeId: e1, listeners: [a], reason: .userSelected)
    await h.send(.time(d * 0.95))
    #expect(try await h.listens(a, e1) == 2)
  }

  /// Previous, then on a little, while the speaker still reports the place of its load.
  @Test(arguments: [15.0, 450.0]) func movingOnAfterPreviousStillIgnoresTheOldPlace(to: Double)
    async throws
  {
    let (h, remote, _, d) = try await casting()
    await h.engine.previous()
    await h.engine.seek(to: to)
    remote.position = d * 0.95
    remote.report(.playing(d * 0.95), item: remote.ours(e1))
    await h.engine.flush()
    #expect(try await h.listens(a, e1) == 1)
    #expect(try await h.saved(a, e1) == to)
  }

  /// The speaker goes away, or fails, while it still reports the old place.
  @Test(arguments: [true, false]) func losingTheSpeakerKeepsTheReplaysPlace(fails: Bool)
    async throws
  {
    let (h, remote, _, d) = try await casting()
    await h.engine.previous()
    remote.position = d * 0.95
    remote.report(.paused(d * 0.95), item: remote.ours(e1))
    if fails {
      remote.report(.failed("x"), item: remote.ours(e1))
      await h.engine.flush()
    } else {
      await h.engine.returnToLocalPlayer()
      #expect(h.player.loads.last?.startAt == 0)
    }
    #expect(try await h.listens(a, e1) == 1)
    #expect(try await h.saved(a, e1) == 0)
  }
}

/// Moves only when told to.
private final class ReplayClock: WallClock, @unchecked Sendable {
  private let lock = NSLock()
  private var date = Date(timeIntervalSince1970: 1_800_000_000)
  func now() -> Date { lock.withLock { date } }
  func advance(_ seconds: TimeInterval) { lock.withLock { date.addTimeInterval(seconds) } }
}
