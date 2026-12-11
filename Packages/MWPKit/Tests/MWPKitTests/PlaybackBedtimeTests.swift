import AVFoundation
import Foundation
import MWPCore
import MediaPlayer
import Testing

@testable import MWPKit

/// The "stop after N stories" sleep timer (`.stories(n)`) and the volume fade over the last
/// minute of its final story, locally and on a Cast speaker.
///
/// What the run counts: the story playing when the timer is set is story 1 (resuming it half
/// way, or choosing it again, changes nothing). Each later story that starts adds one: Next, an
/// auto-advance, or a story the listener picks. Previous (to the same story or an earlier one)
/// adds nothing. Whenever the story whose number has reached N plays to its natural end, the run
/// stops there and the timer turns itself off.
@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct PlaybackBedtimeTests {
  let e01 = "legends-s1-e01"  // 900 s
  let e02 = "legends-s1-e02"
  let s2e01 = "legends-s2-e01"
  /// The library's last story: 300 s.
  let t01 = "tales-s1-e01"

  // MARK: The timer itself

  @Test func countsOutsideOneToNineAreRejectedAndChangeNothing() async throws {
    let h = try await Harness()
    #expect(h.engine.sleepTimer.set(.minutes(15)))
    for n in [0, -1, 10, 99] {
      #expect(!h.engine.sleepTimer.set(.stories(n)))
      #expect(h.engine.sleepTimer.mode == .minutes(15))
    }
    #expect(h.scheduler.cancelled == 0)  // the minutes timer was never touched
    #expect(h.engine.sleepTimer.set(.stories(1)))
    #expect(h.engine.sleepTimer.set(.stories(9)))
    #expect(h.engine.sleepTimer.mode == .stories(9))
    #expect(SleepTimerMode.storyRange == 1...9)
  }

  @Test func theStoryPlayingWhenTheTimerIsSetIsStoryOne() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    h.engine.sleepTimer.set(.stories(2))
    await h.engine.flush()
    #expect(h.engine.sleepTimer.storiesStarted == 1)
  }

  @Test func settingItBeforeAnythingPlaysCountsTheFirstStoryStarted() async throws {
    let h = try await Harness()
    h.engine.sleepTimer.set(.stories(2))
    await h.engine.flush()
    #expect(h.engine.sleepTimer.storiesStarted == 0)
    await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    #expect(h.engine.sleepTimer.storiesStarted == 1)
  }

  @Test func anyOtherModeOrOffCancelsTheCount() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    for other: SleepTimerMode in [.off, .endOfStory, .minutes(15)] {
      h.engine.sleepTimer.set(.stories(3))
      await h.engine.flush()
      #expect(h.engine.sleepTimer.storiesStarted == 1)
      h.engine.sleepTimer.set(other)
      #expect(h.engine.sleepTimer.storiesStarted == 0)
    }
    // Setting it again starts a new run: the playing story is story 1 again.
    await h.engine.next()
    h.engine.sleepTimer.set(.stories(3))
    await h.engine.flush()
    #expect(h.engine.sleepTimer.storiesStarted == 1)
  }

  // MARK: Counting locally

  @Test func stopsAfterTheSecondStoryEndsAndNeverStartsTheThird() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    h.engine.sleepTimer.set(.stories(2))

    await h.send(.time(899), .ended)
    #expect(h.engine.current?.id == e02)
    #expect(h.engine.isPlaying)
    #expect(h.engine.sleepTimer.mode == .stories(2))
    #expect(h.engine.sleepTimer.storiesStarted == 2)

    await h.send(.time(840), .ended)
    #expect(h.engine.current?.id == e02)  // the story that ended stays current
    #expect(!h.engine.isPlaying)
    #expect(!h.engine.isLoaded)
    #expect(h.player.loads.count == 2)  // the third story was never loaded
    #expect(try await h.listens(a, e01) == 1)
    #expect(try await h.listens(a, e02) == 1)
    #expect(try await h.listens(a, s2e01) == 0)
    #expect(h.engine.sleepTimer.mode == .off)
    #expect(h.engine.sleepTimer.storiesStarted == 0)
  }

  @Test func nextDuringTheFirstStoryMakesTheNextOneStoryTwo() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    h.engine.sleepTimer.set(.stories(2))
    await h.send(.time(100))
    await h.engine.next()
    #expect(h.engine.current?.id == e02)
    #expect(h.engine.sleepTimer.storiesStarted == 2)

    await h.send(.time(840), .ended)
    #expect(h.engine.current?.id == e02)
    #expect(!h.engine.isPlaying)
    #expect(h.player.loads.count == 2)
    #expect(h.engine.sleepTimer.mode == .off)
    // Story 1 was left at 100 s, so it earned no listen; story 2 was heard to the end.
    #expect(try await h.listens(a, e01) == 0)
    #expect(try await h.listens(a, e02) == 1)
  }

  @Test func oneStoryBehavesLikeEndOfStory() async throws {
    struct Outcome: Equatable {
      var current: String?
      var loaded: Bool
      var playing: Bool
      var loads: Int
      var mode: SleepTimerMode
      var listens: Int
    }
    var outcomes: [Outcome] = []
    for mode: SleepTimerMode in [.endOfStory, .stories(1)] {
      let h = try await Harness()
      #expect(h.engine.sleepTimer.set(mode))
      await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
      await h.send(.ended)
      let listens = try await h.listens(a, e01)
      outcomes.append(
        Outcome(
          current: h.engine.current?.id, loaded: h.engine.isLoaded, playing: h.engine.isPlaying,
          loads: h.player.loads.count, mode: h.engine.sleepTimer.mode, listens: listens))
    }
    #expect(outcomes[0] == outcomes[1])
    #expect(
      outcomes[1]
        == Outcome(
          current: e01, loaded: false, playing: false, loads: 1, mode: .off, listens: 1))
  }

  @Test func runningOutOfStoriesBeforeTheCountStopsQuietlyAndTurnsTheTimerOff() async throws {
    let h = try await Harness()
    // s2e01 then t01 (the library's last): only two stories exist from here, the count is 3.
    await h.engine.play(episodeId: s2e01, listeners: [a], reason: .userSelected)
    h.engine.sleepTimer.set(.stories(3))
    await h.send(.ended)
    #expect(h.engine.current?.id == t01)
    #expect(h.engine.sleepTimer.storiesStarted == 2)
    await h.send(.ended)
    #expect(try await h.listens(a, s2e01) == 1)
    #expect(try await h.listens(a, t01) == 1)
    #expect(!h.engine.isPlaying)
    #expect(h.engine.lastError == nil)
    #expect(h.engine.errorCount == 0)
    // Left armed it would cut tomorrow's first story short.
    #expect(h.engine.sleepTimer.mode == .off)
  }

  @Test func timerSetOnAStoryPartWayStillCountsItAsOne() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    await h.engine.next()  // story e02 plays; the timer is set now
    await h.send(.time(400))
    h.engine.sleepTimer.set(.stories(2))
    await h.send(.time(840), .ended)
    #expect(h.engine.current?.id == s2e01)  // e02 was story 1, s2e01 is story 2
    await h.send(.ended)
    #expect(h.engine.current?.id == s2e01)
    #expect(!h.engine.isPlaying)
    #expect(h.player.loads.count == 3)
    #expect(h.engine.sleepTimer.mode == .off)
  }

  @Test func pausingResumingOrChoosingTheSameStoryAgainAddsNothing() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    h.engine.sleepTimer.set(.stories(2))
    await h.send(.time(300))
    await h.engine.togglePlayPause()
    await h.engine.togglePlayPause()
    await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    #expect(h.engine.sleepTimer.storiesStarted == 1)
    // And it is still the first of two: one more plays after it.
    await h.send(.ended)
    #expect(h.engine.current?.id == e02)
    #expect(h.engine.isPlaying)
  }

  // MARK: Previous and choosing another story

  /// Previous never adds a story, so going back and listening again ends the run at the end of
  /// the story it went back to (the count stays where it was).
  @Test func previousToAnEarlierStoryAddsNothingSoItsEndStopsTheRun() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    h.engine.sleepTimer.set(.stories(2))
    await h.send(.ended)
    #expect(h.engine.current?.id == e02)
    #expect(h.engine.sleepTimer.storiesStarted == 2)

    await h.engine.previous()  // at 0:00 of e02: back to e01
    #expect(h.engine.current?.id == e01)
    #expect(h.engine.sleepTimer.storiesStarted == 2)
    await h.send(.ended)
    #expect(h.engine.current?.id == e01)
    #expect(!h.engine.isPlaying)
    #expect(h.player.loads.count == 3)
    #expect(h.engine.sleepTimer.mode == .off)
  }

  @Test func previousRestartingTheSameStoryAddsNothing() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    h.engine.sleepTimer.set(.stories(2))
    await h.send(.time(100))
    await h.engine.previous()  // past 5 s: restarts e01
    #expect(h.engine.current?.id == e01)
    #expect(h.engine.sleepTimer.storiesStarted == 1)
    await h.send(.ended)
    #expect(h.engine.current?.id == e02)  // still one more to go
    #expect(h.engine.isPlaying)
  }

  @Test func afterTheRunEndsPlayingAgainIsNotLimited() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    h.engine.sleepTimer.set(.stories(2))
    await h.send(.ended)
    await h.send(.ended)  // e02 ended: the run is over
    #expect(h.engine.sleepTimer.mode == .off)
    // The timer is off now: Play on the ended story plays it, and the stories after it follow.
    await h.engine.togglePlayPause()
    #expect(h.engine.isPlaying)
    await h.send(.ended)
    #expect(h.engine.current?.id == s2e01)
    #expect(h.engine.isPlaying)
  }

  /// A story the listener picks is a story started, as with Next: the run follows what is heard.
  @Test func choosingAnotherStoryMidBedtimeCountsAsTheNextStory() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    h.engine.sleepTimer.set(.stories(2))
    await h.send(.time(100))
    await h.engine.play(episodeId: s2e01, listeners: [a], reason: .userSelected)
    #expect(h.engine.sleepTimer.storiesStarted == 2)
    #expect(h.engine.sleepTimer.mode == .stories(2))
    await h.send(.ended)
    #expect(h.engine.current?.id == s2e01)
    #expect(!h.engine.isPlaying)
    #expect(h.engine.sleepTimer.mode == .off)
    #expect(h.player.loads.count == 2)
  }

  @Test func nextAfterTheLastStoryOfTheRunStillStopsAtTheEndOfThatNextStory() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    h.engine.sleepTimer.set(.stories(1))
    await h.engine.next()  // the count passes N: the story that plays now is the last
    #expect(h.engine.sleepTimer.storiesStarted == 2)
    await h.send(.ended)
    #expect(h.engine.current?.id == e02)
    #expect(!h.engine.isPlaying)
    #expect(h.engine.sleepTimer.mode == .off)
  }

  // MARK: What the lock screen shows

  @Test func afterTheRunTheLockScreenShowsTheLastStoryPausedAtItsEnd() async throws {
    let rig = try await NowPlayingControllerTests.Rig()
    await rig.play()
    rig.h.engine.sleepTimer.set(.stories(2))
    await rig.h.send(.ended)
    rig.controller.refresh()
    #expect(rig.sink.string(MPMediaItemPropertyTitle) == "The Pumpkin of Magic Woods (Part II)")
    #expect(rig.sink.double(MPNowPlayingInfoPropertyPlaybackRate) == 1)
    await rig.h.send(.ended)
    rig.controller.refresh()
    #expect(rig.sink.string(MPMediaItemPropertyTitle) == "The Pumpkin of Magic Woods (Part II)")
    #expect(rig.sink.double(MPNowPlayingInfoPropertyPlaybackRate) == 0)
    #expect(rig.sink.double(MPNowPlayingInfoPropertyElapsedPlaybackTime) == 840.5)
  }

  // MARK: Fade curve

  @Test func theFadeIsLinearOverTheLastSixtySecondsOfWallTime() {
    func v(_ position: Double, rate: Float = 1) -> Float {
      BedtimeFade.volume(position: position, duration: 900, rate: rate)
    }
    #expect(v(0) == 1)
    #expect(v(839) == 1)
    #expect(v(840) == 1)  // 60 s left: about to fall
    #expect(v(870) == 0.5)  // 30 s left
    #expect(v(885) == 0.25)
    #expect(v(900) == 0)  // the end
    #expect(v(950) == 0)  // never below 0
    // At 1.5x, 60 s of wall time is 90 s of story.
    #expect(v(810, rate: 1.5) == 1)
    #expect(v(855, rate: 1.5) == 0.5)
    #expect(v(900, rate: 1.5) == 0)
    #expect(BedtimeFade.seconds == 60)
  }

  @Test func aStoryShorterThanTheFadeFadesOverItsWholeLength() {
    func v(_ position: Double, rate: Float = 1) -> Float {
      BedtimeFade.volume(position: position, duration: 40, rate: rate)
    }
    #expect(v(0) == 1)
    #expect(v(10) == 0.75)
    #expect(v(20) == 0.5)
    #expect(v(40) == 0)
    // At 2x it is 20 s of wall time: the same shape against the wall.
    #expect(BedtimeFade.volume(position: 20, duration: 40, rate: 2) == 0.5)
  }

  @Test func aStoryWithNoKnownLengthNeverFades() {
    #expect(BedtimeFade.volume(position: 50, duration: 0, rate: 1) == 1)
  }

  // MARK: Fade in the engine (local)

  @Test func theLastStoryFadesToZeroAndThePlayerIsFullVolumeAfterTheRun() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    h.engine.sleepTimer.set(.stories(1))
    await h.send(.time(780))
    #expect(h.player.volume == 1)
    await h.send(.time(840))  // 60 s left
    #expect(h.player.volume == 1)
    await h.send(.time(870))  // 30 s left
    #expect(h.player.volume == 0.5)
    await h.send(.time(900))  // the end
    #expect(h.player.volume == 0)

    await h.send(.ended)
    #expect(h.engine.sleepTimer.mode == .off)
    #expect(h.player.volume == 1)  // restored for the next play
    // Play again: full volume from the first moment.
    await h.engine.togglePlayPause()
    #expect(h.engine.isPlaying)
    #expect(h.player.volume == 1)
    await h.send(.time(870))
    #expect(h.player.volume == 1)  // no timer, no fade
  }

  @Test func theFadeShapeFollowsEachTickDownTheWholeLastMinute() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    h.engine.sleepTimer.set(.stories(1))
    for t in stride(from: 835.0, through: 900, by: 5) { await h.send(.time(t)) }
    let fade = h.player.volumes
    #expect(fade.count == 12)  // 845 ... 900: one value per tick once under a minute
    #expect(fade.first.map { $0 < 1 } == true)
    #expect(fade == fade.sorted(by: >))  // only ever falls
    #expect(fade.last == 0)
  }

  @Test func aStoryThatIsNotTheLastOfTheRunDoesNotFade() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    h.engine.sleepTimer.set(.stories(2))
    await h.send(.time(870), .time(899))
    #expect(h.player.volumes.isEmpty)
    #expect(h.player.volume == 1)
    // The second one is the last: now it fades.
    await h.send(.ended)
    await h.send(.time(700))
    #expect(h.player.volume == 1)
    await h.send(.time(840))  // e02 is 840.5 s long: 0.5 s left
    #expect(h.player.volume < 0.05)
  }

  @Test func theFadeOnlyBelongsToTheStoriesTimer() async throws {
    for mode: SleepTimerMode in [.off, .endOfStory, .minutes(15)] {
      let h = try await Harness()
      await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
      h.engine.sleepTimer.set(mode)
      await h.send(.time(870), .time(899))
      #expect(h.player.volumes.isEmpty)
    }
  }

  @Test func fadesInWallTimeNotStoryTimeAtHigherSpeed() async throws {
    let h = try await Harness()
    h.engine.setRate(1.5)
    await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    h.engine.sleepTimer.set(.stories(1))
    await h.send(.time(809))  // 91 story seconds = 60.7 s of wall time left
    #expect(h.player.volume == 1)
    await h.send(.time(810))  // 90 story seconds = 60 s of wall time left
    #expect(h.player.volume == 1)
    await h.send(.time(855))  // 45 story seconds = 30 s left
    #expect(h.player.volume == 0.5)
    await h.send(.time(900))
    #expect(h.player.volume == 0)
  }

  @Test func aStoryShorterThanAMinuteFadesOverItsOwnLength() async throws {
    let dir = tempDir()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try shortCatalog.write(
      to: dir.appendingPathComponent("catalog.json"), atomically: true, encoding: .utf8)
    let h = try await Harness(catalogDirectory: dir)
    await h.engine.play(episodeId: "kit-s1-e01", listeners: [a], reason: .userSelected)
    h.engine.sleepTimer.set(.stories(1))
    await h.send(.time(0))
    #expect(h.player.volume == 1)
    await h.send(.time(20))
    #expect(h.player.volume == 0.5)
    await h.send(.time(40))
    #expect(h.player.volume == 0)
  }

  @Test func theLastStoryOfTheLibraryFadesEvenWhenTheCountIsNotReached() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: t01, listeners: [a], reason: .userSelected)
    h.engine.sleepTimer.set(.stories(5))
    await h.send(.time(270))  // 300 s story: 30 s left
    #expect(h.player.volume == 0.5)
    await h.send(.ended)
    #expect(h.player.volume == 1)
    #expect(h.engine.sleepTimer.mode == .off)
  }

  @Test func pausingDuringTheFadeRestoresFullVolumeAtOnceAndResumingPicksTheFadeUp() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    h.engine.sleepTimer.set(.stories(1))
    await h.send(.time(870))
    #expect(h.player.volume == 0.5)
    await h.engine.pause()
    #expect(h.player.volume == 1)
    await h.send(.time(880))  // a stray tick while paused changes nothing
    #expect(h.player.volume == 1)
    // Resuming inside the last minute starts at the volume for that place, not at full.
    await h.engine.resume()
    #expect(h.player.volume == Float(20.0 / 60.0))  // the last tick heard was 880: 20 s left
  }

  @Test func seekingSkippingAndPreviousRestoreFullVolumeAtOnce() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    h.engine.sleepTimer.set(.stories(1))
    await h.send(.time(870))
    #expect(h.player.volume == 0.5)
    await h.engine.seek(to: 100)
    #expect(h.player.volume == 1)

    await h.send(.time(870))
    #expect(h.player.volume == 0.5)
    await h.engine.skip(by: -30)
    #expect(h.player.volume == 1)

    await h.send(.time(870))
    #expect(h.player.volume == 0.5)
    await h.engine.previous()  // past 5 s: restarts the story
    #expect(h.player.volume == 1)

    await h.send(.time(870))
    #expect(h.player.volume == 0.5)
    await h.engine.next()  // another story starts
    #expect(h.player.volume == 1)
  }

  @Test func changingOrCancellingTheTimerDuringTheFadeRestoresFullVolumeAtOnce() async throws {
    for change: SleepTimerMode in [.off, .endOfStory, .minutes(15)] {
      let h = try await Harness()
      await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
      h.engine.sleepTimer.set(.stories(1))
      await h.send(.time(870))
      #expect(h.player.volume == 0.5)
      h.engine.sleepTimer.set(change)
      #expect(h.player.volume == 1)
      await h.send(.time(880))
      #expect(h.player.volume == 1)
    }
  }

  @Test func stopAndUnloadRestoreFullVolume() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    h.engine.sleepTimer.set(.stories(1))
    await h.send(.time(870))
    #expect(h.player.volume == 0.5)
    await h.engine.stop()
    #expect(h.player.volume == 1)
  }

  @Test func movingToAnotherPlayerLeavesTheLocalOneAtFullVolume() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    h.engine.sleepTimer.set(.stories(1))
    await h.send(.time(870))
    #expect(h.player.volume == 0.5)
    let remote = FakeAudioPlayer()
    await h.engine.switchPlayer(to: remote, kind: .remote)
    #expect(h.player.volume == 1)
    #expect(remote.volumes.isEmpty)
  }

  @Test func theSpeakerIsNeverFadedHere() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    let remote = FakeAudioPlayer()
    await h.engine.switchPlayer(to: remote, kind: .remote)
    h.engine.sleepTimer.set(.stories(1))
    await h.engine.flush()
    remote.emit(.time(870))
    await remote.drain()
    #expect(remote.volumes.isEmpty)
    #expect(remote.volume == 1)
  }

  // MARK: Players

  @Test func theLocalPlayerSetsTheAVPlayerVolumeAndClampsIt() {
    let player = AVQueueAudioPlayer()
    #expect(player.volume == 1)
    player.volume = 0.25
    #expect(player.volume == 0.25)
    player.volume = -1
    #expect(player.volume == 0)
    player.volume = 3
    #expect(player.volume == 1)
  }

  @Test func theCastPlayerIgnoresVolumeHere() {
    let remote = FakeRemoteMedia()
    let player = CastAudioPlayer(remote: remote, ticker: ManualTicker())
    player.volume = 0.1
    #expect(player.volume == 1)
  }
}

/// One collection with one 40 s story and one 600 s story.
private let shortCatalog = """
  {
    "version": 1, "generatedBy": "x",
    "collections": [ { "id": "kit", "title": "Kit", "order": 1 } ],
    "seasons": [
      { "id": "kit-s1", "collectionId": "kit", "number": 1, "title": "Season 1", "order": 1, "sizeBytes": 1 }
    ],
    "episodes": [
      { "id": "kit-s1-e01", "seasonId": "kit-s1", "number": 1, "title": "Short", "durationSec": 40, "audioPath": "kit/s1/e01.m4a", "format": "m4a", "sizeBytes": 1, "sha256": "aa", "order": 1 },
      { "id": "kit-s1-e02", "seasonId": "kit-s1", "number": 2, "title": "Long", "durationSec": 600, "audioPath": "kit/s1/e02.m4a", "format": "m4a", "sizeBytes": 1, "sha256": "bb", "order": 2 }
    ]
  }
  """
