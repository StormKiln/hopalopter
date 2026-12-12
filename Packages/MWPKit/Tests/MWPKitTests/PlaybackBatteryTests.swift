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
}
