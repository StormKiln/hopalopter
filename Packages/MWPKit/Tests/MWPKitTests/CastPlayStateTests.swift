import Foundation
import Testing

@testable import MWPKit

/// The phone's play state while casting must be the speaker's: Play/Pause (and the lock screen
/// and CarPlay, which read the same engine state) act on the story the speaker has, and never
/// start a story over unless it really ended. These reproduce a parent's report from a real
/// speaker: "I was casting and went to stop after the story, but there was only a Play button
/// although it was playing. I hit Play and it restarted the episode." The real `CastAudioPlayer`
/// runs against `FakeRemoteMedia`, as the Cast SDK bridge would drive it.
@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct CastPlayStateTests {
  typealias Rig = CastSessionModelTests.Rig
  let e01 = "legends-s1-e01"
  let e02 = "legends-s1-e02"
  let e01CDN = audioCDN.url(for: "legends/s1/e01.m4a")
  let e02CDN = audioCDN.url(for: "legends/s1/e02.m4a")

  /// Casting e01, playing, near its end, with "End of story" chosen while it plays (which
  /// reloads the speaker's queue with a stop before the next story).
  func castingWithEndOfStory() async throws -> Rig {
    let rig = try await Rig()
    await rig.playLocally(at: 300)
    await rig.send(.started(deviceName: "Living Room"))
    await rig.report(.playing(880), item: rig.own(e01, 1))
    rig.h.engine.sleepTimer.set(.endOfStory)
    await rig.h.engine.flush()
    #expect(rig.remote.queues.last?.dropFirst().first?.autoplay == false)
    return rig
  }

  /// What the parent saw: whatever the speaker did at the end of the story, the phone must not
  /// show Play over a playing speaker, and Play must not start the finished story again.
  func expectStoppedOnTheNextStoryPaused(_ rig: Rig) async throws {
    #expect(try await rig.h.listens(a, e01) == 1)
    #expect(rig.h.engine.sleepTimer.mode == .off)
    // The speaker is told exactly what to do: the next story, loaded paused at 0:00.
    let load = try #require(rig.remote.loads.last)
    #expect(load.url == e02CDN)
    #expect(load.startAt == 0)
    #expect(load.autoplay == false)
    #expect(rig.h.engine.current?.id == e02)
    #expect(rig.h.engine.isLoaded)
    #expect(!rig.h.engine.isPlaying)
    let loads = rig.remote.loads.count

    // The speaker confirms; Play plays it there, with no new load and no start over.
    await rig.report(.paused(0), item: rig.own(e02, 1))
    await rig.h.engine.togglePlayPause()
    #expect(rig.h.engine.isPlaying)
    #expect(rig.remote.playCount >= 1)
    #expect(rig.remote.loads.count == loads)
    #expect(rig.remote.loads.allSatisfy { $0.url != e01CDN || $0.startAt != 0 })
    // And Pause pauses it there.
    await rig.report(.playing(3), item: rig.own(e02, 1))
    await rig.h.engine.togglePlayPause()
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.remote.loads.count == loads)
  }

  /// The speaker reports the queue going on to the next item (FINISHED with more to come), and
  /// then plays it: it ignored the queue's "don't start this item" flag, or the phone's pause
  /// reached it while it was still loading the item.
  @Test func endOfStoryWhileCastingWhenTheSpeakerPlaysOnIntoTheNextStory() async throws {
    let rig = try await castingWithEndOfStory()
    let queue = try #require(rig.remote.loads.last?.itemToken)
    await rig.report(.itemFinished, item: rig.own(e01, 1))
    await rig.report(.buffering, item: rig.own(e02, 2))
    // Statuses of the queue it is playing on through, as the bridge passes them back.
    await reportForQueue(rig, queue, .playing(0))
    await reportForQueue(rig, queue, .playing(5))
    try await expectStoppedOnTheNextStoryPaused(rig)
  }

  /// A status the bridge passes back for the load `token` (the queue the speaker was given).
  func reportForQueue(_ rig: Rig, _ token: Int, _ status: RemoteStatus) async {
    rig.remote.report(status, token: token)
    await rig.h.engine.flush()
  }

  /// The speaker reports the end of the story without saying the queue goes on (its status
  /// carried no queue items), then plays the next story of its queue anyway.
  @Test func endOfStoryWhileCastingWhenTheSpeakerSaysEndedButGoesOn() async throws {
    let rig = try await castingWithEndOfStory()
    let queue = try #require(rig.remote.loads.last?.itemToken)
    await rig.report(.ended, item: rig.own(e01, 1))
    await reportForQueue(rig, queue, .playing(0))
    try await expectStoppedOnTheNextStoryPaused(rig)
  }

  /// The well-behaved speaker: it stops paused on the next story by itself.
  @Test func endOfStoryWhileCastingWhenTheSpeakerStopsByItself() async throws {
    let rig = try await castingWithEndOfStory()
    await rig.report(.itemFinished, item: rig.own(e01, 1))
    await rig.report(.paused(0), item: rig.own(e02, 2))
    try await expectStoppedOnTheNextStoryPaused(rig)
  }

  /// Without the timer the speaker carries on into the next story, and the phone shows it
  /// playing (Pause), however the end was reported.
  @Test func withoutTheTimerThePhoneShowsTheNextStoryPlaying() async throws {
    for finished in [RemoteStatus.itemFinished, .ended] {
      let rig = try await Rig()
      await rig.playLocally(at: 300)
      await rig.send(.started(deviceName: "Living Room"))
      await rig.report(.playing(880), item: rig.own(e01, 1))
      await rig.report(finished, item: rig.own(e01, 1))
      await rig.report(.playing(0), item: rig.own(e02, 2))
      #expect(rig.h.engine.current?.id == e02)
      #expect(rig.h.engine.isPlaying)
      #expect(rig.h.engine.isLoaded)
      #expect(try await rig.h.listens(a, e01) == 1)
    }
  }

  /// Turning the timer off after it stopped the story changes nothing more on the speaker: the
  /// queue it was given already has no stop in it.
  @Test func theTimerTurningItselfOffDoesNotReloadTheSpeakerAgain() async throws {
    let rig = try await castingWithEndOfStory()
    await rig.report(.itemFinished, item: rig.own(e01, 1))
    await rig.report(.paused(0), item: rig.own(e02, 2))
    await rig.h.engine.flush()
    let loads = rig.remote.loads.count
    await rig.h.engine.flush()  // the timer's change is queued behind the stop
    #expect(rig.remote.loads.count == loads)
    #expect(rig.remote.queues.last?.map(\.autoplay).allSatisfy { $0 } == true)
  }

  /// The phone was locked through the end of the story: the speaker stopped on e02 by itself,
  /// then someone played e02 from the speaker's own controls. When the app comes back it
  /// catches up with the speaker as it is: e02 playing at 10:00. The end-of-story stop already
  /// happened there, so the timer just turns off; nothing pauses the speaker or reloads e02 at
  /// 0:00 (which would lose the place).
  @Test func catchingUpAfterTheTimerStoppedTheSpeakerKeepsWhatItPlaysNow() async throws {
    let rig = try await castingWithEndOfStory()
    await rig.send(.suspended)
    let loads = rig.remote.loads.count
    let pauses = rig.remote.pauseCount
    let now = ReceiverMedia(
      url: e02CDN, status: .playing(600), item: rig.own(e02, 2))
    await rig.send(.started(deviceName: "Living Room", receiver: now, resumed: true))
    await rig.h.engine.flush()

    #expect(rig.remote.loads.count == loads)
    #expect(rig.remote.pauseCount == pauses)
    #expect(rig.h.engine.sleepTimer.mode == .off)
    #expect(rig.h.engine.current?.id == e02)
    #expect(rig.h.engine.isPlaying)
    #expect(rig.h.engine.position == 600)
    #expect(try await rig.h.listens(a, e01) == 1)
    #expect(try await rig.h.saved(a, e02) != 0)

    // The phone follows the speaker from here: Pause pauses it there.
    await rig.report(.playing(605), item: rig.own(e02, 2))
    await rig.h.engine.togglePlayPause()
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.remote.pauseCount == pauses + 1)
    #expect(rig.remote.loads.count == loads)
  }

  // MARK: Relaunch (the app was killed while the speaker played)

  /// After a relaunch the app adopts what the speaker plays (Pause shows), and Pause, Play and
  /// Stop casting act on the speaker.
  @Test func relaunchAdoptsThePlayingSpeakerAndCanPauseAndStopIt() async throws {
    let marker = FakeResumeMarker()
    marker.nonce = "our-queue"
    let rig = try await Rig(resumeMarker: marker)
    let playing = ReceiverMedia(
      url: e02CDN, status: .playing(120),
      item: RemoteItem(episodeId: e02, itemId: 2, nonce: "our-queue"))
    await rig.send(.started(deviceName: "Kitchen", receiver: playing, resumed: true))
    #expect(rig.h.engine.current?.id == e02)
    #expect(rig.h.engine.isPlaying)
    let loads = rig.remote.loads.count

    await rig.h.engine.togglePlayPause()
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.remote.pauseCount >= 1)
    #expect(rig.remote.loads.count == loads)

    await rig.send(.stopRequested)
    #expect(rig.stopCastingCalls == 1)
    await rig.send(.ending)
    await rig.send(.ended)
    #expect(rig.model.state == .idle)
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.h.engine.current?.id == e02)
  }

  /// A relaunch while the speaker sits paused on the next story after an end-of-story stop: the
  /// phone shows that story paused, and Play plays it on the speaker.
  @Test func relaunchAfterAnEndOfStoryStopPlaysTheNextStoryOnTheSpeaker() async throws {
    let marker = FakeResumeMarker()
    marker.nonce = "our-queue"
    let rig = try await Rig(resumeMarker: marker)
    let paused = ReceiverMedia(
      url: e02CDN, status: .paused(0),
      item: RemoteItem(episodeId: e02, itemId: 2, nonce: "our-queue"))
    await rig.send(.started(deviceName: "Kitchen", receiver: paused, resumed: true))
    #expect(rig.h.engine.current?.id == e02)
    #expect(!rig.h.engine.isPlaying)
    let loads = rig.remote.loads.count
    await rig.h.engine.togglePlayPause()
    #expect(rig.h.engine.isPlaying)
    #expect(rig.remote.loads.count == loads)
  }

  @Test func stopCastingIsOnlyAskedForWhileThereIsASession() async throws {
    let rig = try await Rig()
    await rig.send(.stopRequested)
    #expect(rig.stopCastingCalls == 0)
    await rig.send(.started(deviceName: "Kitchen"))
    await rig.send(.suspended)
    await rig.send(.stopRequested)  // reconnecting: stopping is still what the parent wants
    #expect(rig.stopCastingCalls == 1)
  }
}
