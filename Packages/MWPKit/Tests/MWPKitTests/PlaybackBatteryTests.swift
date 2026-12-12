import Foundation
import MWPCore
import Observation
import Testing

@testable import MWPKit

/// A wall clock tests move by hand (the recorder's save cadence follows it).
final class HandWallClock: WallClock, @unchecked Sendable {
  private let lock = NSLock()
  private var t = Date(timeIntervalSince1970: 1_800_000_000)
  func now() -> Date { lock.withLock { t } }
  func advance(_ seconds: Double) { lock.withLock { t += seconds } }
}

/// Counts the changes of `engine.position` an observer is told about (a view showing progress
/// re-renders on each).
@MainActor final class PositionWatcher {
  private(set) var notified = 0
  private let engine: PlaybackEngine

  init(_ engine: PlaybackEngine) {
    self.engine = engine
    arm()
  }

  private func arm() {
    withObservationTracking {
      _ = engine.position
    } onChange: { [weak self] in
      Task { @MainActor in
        self?.notified += 1
        self?.arm()
      }
    }
  }
}

/// Battery (#116): what a story playing in the background costs the app per minute.
@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct PlaybackBatteryTests {
  /// Plays `seconds` of story at one tick a second (the player's periodic time observer), the
  /// wall clock moving with it.
  private func play(_ h: Harness, clock: HandWallClock, from start: Int = 1, seconds: Int) async {
    for second in start..<(start + seconds) {
      clock.advance(1)
      await h.send(.time(Double(second)))
      await settle()
    }
  }

  @Test func inTheBackgroundTicksDoNotWakePositionObservers() async throws {
    let clock = HandWallClock()
    let h = try await Harness(clock: clock)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    h.engine.livePosition = false
    let watcher = PositionWatcher(h.engine)
    await play(h, clock: clock, seconds: 29)
    #expect(watcher.notified == 0)
    #expect(h.engine.position == 29)  // always the real place for whoever reads it
    // Every `quietPositionStep` of story the observers hear once (the lock screen's drift check).
    await play(h, clock: clock, from: 30, seconds: 30)
    #expect(watcher.notified == 1)
    #expect(h.engine.position == 59)
  }

  @Test func inTheForegroundEveryTickReachesObservers() async throws {
    let clock = HandWallClock()
    let h = try await Harness(clock: clock)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    let watcher = PositionWatcher(h.engine)
    await play(h, clock: clock, seconds: 10)
    #expect(watcher.notified == 10)
  }

  @Test func seeksAndPausesReachObserversInTheBackground() async throws {
    let clock = HandWallClock()
    let h = try await Harness(clock: clock)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    h.engine.livePosition = false
    let watcher = PositionWatcher(h.engine)
    await h.engine.seek(to: 300)
    await settle()
    #expect(watcher.notified == 1)
    await play(h, clock: clock, from: 301, seconds: 5)
    #expect(watcher.notified == 1)
    await h.engine.pause()
    await settle()
    #expect(watcher.notified == 2)
    #expect(h.engine.position == 305)
  }

  @Test func comingBackToTheScreenAnnouncesThePlace() async throws {
    let clock = HandWallClock()
    let h = try await Harness(clock: clock)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    h.engine.livePosition = false
    let watcher = PositionWatcher(h.engine)
    await play(h, clock: clock, seconds: 12)
    #expect(watcher.notified == 0)
    h.engine.livePosition = true
    await settle()
    #expect(watcher.notified == 1)
    #expect(h.engine.position == 12)
  }

  /// With a tick every 5 s the last tick can be up to 5 s old: coming back to the screen tells
  /// the player's place now, so the scrubber doesn't jump on the next tick.
  @Test func comingBackToTheScreenAnnouncesThePlayersPlaceNow() async throws {
    let clock = HandWallClock()
    let h = try await Harness(clock: clock)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    h.engine.livePosition = false
    clock.advance(5)
    await h.send(.time(5))
    clock.advance(5)
    await h.send(.time(10))
    h.player.currentTime = 14  // played on since the last (quiet) tick
    let watcher = PositionWatcher(h.engine)
    h.engine.livePosition = true
    await settle()
    #expect(watcher.notified == 1)
    #expect(h.engine.position == 14)
  }

  /// A rate change in the background tells the place first, so the lock screen extrapolates at
  /// the new rate from where the story really is (not from a tick up to 5 s old).
  @Test func aRateChangeInTheBackgroundAnnouncesThePlayersPlaceNow() async throws {
    let clock = HandWallClock()
    let h = try await Harness(clock: clock)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    h.engine.livePosition = false
    clock.advance(5)
    await h.send(.time(5))
    clock.advance(5)
    await h.send(.time(10))
    h.player.currentTime = 13
    let watcher = PositionWatcher(h.engine)
    #expect(h.engine.setRate(1.5))
    await settle()
    #expect(watcher.notified == 1)
    #expect(h.engine.position == 13)
  }

  /// A seek is saved at once: with saves every 20 s, a seek followed by the app being killed
  /// would otherwise be lost.
  @Test func aSeekSavesThePlaceAtOnce() async throws {
    let clock = HandWallClock()
    let h = try await Harness(clock: clock)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(5))  // the first tick saves
    #expect(try await h.saved(a, "legends-s1-e01") == 5)
    await h.engine.seek(to: 300)  // the clock hasn't moved: a tick wouldn't be due
    #expect(try await h.saved(a, "legends-s1-e01") == 300)
  }

  /// A minute of a story playing in the background, for two listeners: three place saves (one
  /// outbox write each, for both listeners), one Now Playing publish at most, and two position
  /// notifications at most. It was 12 saves of 2 writes each, 12 publishes and 60 notifications.
  @Test func aMinuteInTheBackgroundCostsAFewWrites() async throws {
    let clock = HandWallClock()
    let h = try await Harness(clock: clock)
    let sink = FakeNowPlayingSink()
    final class Uptime { var t: TimeInterval = 1000 }
    let uptime = Uptime()
    let controller = NowPlayingController(
      engine: h.engine, catalog: h.catalog, sink: sink, commands: FakeRemoteCommands(),
      now: { uptime.t })
    controller.startObserving()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a, b], reason: .userSelected)
    h.engine.livePosition = false
    await h.send(.time(0))
    await settle()
    let writesBefore = await h.outbox.writes
    let publishesBefore = sink.writes
    let watcher = PositionWatcher(h.engine)
    for second in 1...60 {
      clock.advance(1)
      uptime.t += 1
      await h.send(.time(Double(second)))
      await settle()
    }
    #expect(await h.outbox.writes - writesBefore == 3)  // at 20, 40 and 60 s
    #expect(sink.writes - publishesBefore <= 1)
    #expect(watcher.notified <= 2)
    #expect(try await h.saved(a, "legends-s1-e01") == 60)
    #expect(try await h.saved(b, "legends-s1-e01") == 60)
  }

  // MARK: The lock screen after a stall (quiet position)

  /// A stall (buffering here, or a Cast speaker buffering) is followed by the place, at once:
  /// the lock screen would otherwise run on ahead for up to `quietPositionStep`.
  @Test func theFirstTickAfterAStallReachesObservers() async throws {
    let clock = HandWallClock()
    let h = try await Harness(clock: clock)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    h.engine.livePosition = false
    await play(h, clock: clock, seconds: 5)
    let watcher = PositionWatcher(h.engine)
    await h.send(.stalled)
    await settle()
    let afterStall = watcher.notified  // the stall saves (and tells) the place
    await h.send(.time(6))  // no wall time passed: not behind, but just after a stall
    await settle()
    #expect(watcher.notified == afterStall + 1)
    await play(h, clock: clock, from: 7, seconds: 5)
    #expect(watcher.notified == afterStall + 1)  // quiet again
  }

  /// Ticks that fall behind where the observers extrapolate the story (it played slower than
  /// the clock, or stalled without saying) are told, so the lock screen is put right.
  @Test func aTickBehindTheExtrapolatedPlaceReachesObservers() async throws {
    let clock = HandWallClock()
    let h = try await Harness(clock: clock)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    h.engine.livePosition = false
    let watcher = PositionWatcher(h.engine)
    await play(h, clock: clock, seconds: 5)
    #expect(watcher.notified == 0)
    clock.advance(10)  // ten seconds pass with the story stuck at 5
    await h.send(.time(6))
    await settle()
    #expect(watcher.notified == 1)
    #expect(h.engine.position == 6)
  }

  // MARK: Tick cadence

  @Test func theTicksSlowDownInTheBackgroundAndComeBackInFront() async throws {
    let h = try await Harness(clock: HandWallClock())
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    #expect(h.player.tickInterval == 1)
    h.engine.livePosition = false
    #expect(h.player.tickInterval == PlaybackEngine.quietTickInterval)
    h.engine.livePosition = true
    #expect(h.player.tickInterval == 1)
  }

  /// The bedtime fade sets the volume from the ticks: on the last story of a run they stay at
  /// one a second, in the background too.
  @Test func theTicksStayFastWhileTheFadeMayRun() async throws {
    let h = try await Harness(clock: HandWallClock())
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    h.engine.livePosition = false
    #expect(h.player.tickInterval == PlaybackEngine.quietTickInterval)
    h.engine.sleepTimer.set(.stories(1))  // this story is the run's last: the fade applies
    await settle()
    await h.drain()
    #expect(h.player.tickInterval == 1)
    h.engine.sleepTimer.set(.off)
    await settle()
    #expect(h.player.tickInterval == PlaybackEngine.quietTickInterval)
  }

  /// Resuming inside the run's last story ticks every second at once (the fade sets the volume
  /// from the ticks), not after the next quiet tick.
  @Test func aResumeWhereTheFadeMayRunTicksFastAtOnce() async throws {
    let h = try await Harness(clock: HandWallClock())
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    h.engine.livePosition = false
    await h.engine.pause()
    h.engine.sleepTimer.set(.stories(1))  // paused: no fade yet, so quiet ticks
    await settle()
    await h.drain()
    #expect(h.player.tickInterval == PlaybackEngine.quietTickInterval)
    await h.engine.resume()
    #expect(h.player.tickInterval == 1)
  }

  /// A new player (a speaker, or back to this device) gets the cadence the engine wants.
  @Test func aNewPlayerGetsTheQuietCadence() async throws {
    let h = try await Harness(clock: HandWallClock())
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    h.engine.livePosition = false
    let speaker = FakeAudioPlayer()
    await h.engine.switchPlayer(to: speaker, kind: .remote)
    #expect(speaker.tickInterval == PlaybackEngine.quietTickInterval)
  }

  /// With a tick every 5 s the place is still saved every 20 s, and the listen still counts at
  /// 90%.
  @Test func quietTicksKeepTheSaveCadenceAndTheListen() async throws {
    let clock = HandWallClock()
    let h = try await Harness(clock: clock)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a, b], reason: .userSelected)
    h.engine.livePosition = false
    await h.send(.time(0))
    let writesBefore = await h.outbox.writes
    for second in stride(from: 5, through: 60, by: 5) {
      clock.advance(5)
      await h.send(.time(Double(second)))
    }
    #expect(await h.outbox.writes - writesBefore == 3)  // at 20, 40 and 60 s
    #expect(try await h.saved(a, "legends-s1-e01") == 60)
    for second in stride(from: 805, through: 815, by: 5) {  // 90% of 900 s is 810
      clock.advance(5)
      await h.send(.time(Double(second)))
    }
    #expect(try await h.listens(a, "legends-s1-e01") == 1)
    #expect(try await h.listens(b, "legends-s1-e01") == 1)
  }
}
