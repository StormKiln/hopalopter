import Foundation
import MWPCore
import Testing

@testable import MWPKit

/// `.stories(n)` while casting. The speaker plays from its own queue, so with the phone locked
/// nothing here runs when story N ends: the queue itself must stop it. `RemoteQueue` flags the
/// first story after the Nth not to autoplay (as it flags the second for end of story), and the
/// engine follows the speaker from there, live or catching up after the app was suspended. The
/// real `CastAudioPlayer` runs against `FakeRemoteMedia`.
@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct CastBedtimeTests {
  typealias Rig = CastSessionModelTests.Rig
  let e01 = "legends-s1-e01"
  let e02 = "legends-s1-e02"
  let s2e01 = "legends-s2-e01"
  let t01 = "tales-s1-e01"
  let e02CDN = audioCDN.url(for: "legends/s1/e02.m4a")
  let s2e01CDN = audioCDN.url(for: "legends/s2/e01.mp3")

  /// Casting e01 (playing near its end) with `.stories(n)` set while it plays. The speaker's
  /// queue is e01, e02, s2e01, t01 (item ids 1 to 4).
  func castingWithStories(_ n: Int) async throws -> Rig {
    let rig = try await Rig()
    await rig.playLocally(at: 300)
    await rig.send(.started(deviceName: "Living Room"))
    await rig.report(.playing(880), item: rig.own(e01, 1))
    #expect(rig.h.engine.sleepTimer.set(.stories(n)))
    await rig.h.engine.flush()
    return rig
  }

  // MARK: The queue the speaker is given

  @Test func theSpeakerPlaysTwoStoriesAndStopsOnTheThirdWhichIsSentPaused() async throws {
    let rig = try await castingWithStories(2)
    let queue = try #require(rig.remote.queues.last)
    #expect(queue.map(\.episodeId) == [e01, e02, s2e01, t01])
    // Playing: the current story and the next; the third is flagged not to autoplay.
    #expect(queue.map(\.autoplay) == [true, true, false, true])
    #expect(queue.prefix { $0.autoplay }.count == 2)
  }

  @Test func oneStoryFlagsTheSecondItemJustLikeEndOfStory() async throws {
    let one = try await castingWithStories(1)
    let end = try await Rig()
    await end.playLocally(at: 300)
    await end.send(.started(deviceName: "Living Room"))
    await end.report(.playing(880), item: end.own(e01, 1))
    end.h.engine.sleepTimer.set(.endOfStory)
    await end.h.engine.flush()
    #expect(one.remote.queues.last?.map(\.autoplay) == [true, false, true, true])
    #expect(one.remote.queues.last == end.remote.queues.last)
  }

  @Test func theFlagFollowsTheCountWhenAStoryIsChosenOnThePhone() async throws {
    let rig = try await castingWithStories(3)
    #expect(rig.remote.queues.last?.map(\.autoplay) == [true, true, true, false])
    await rig.h.engine.next()  // e02 is story 2: the stop moves up to the item after s2e01
    #expect(rig.remote.queues.last?.map(\.episodeId) == [e02, s2e01, t01])
    #expect(rig.remote.queues.last?.map(\.autoplay) == [true, true, false])
    await rig.h.engine.next()  // s2e01 is story 3, the last: t01 is the stop
    #expect(rig.remote.queues.last?.map(\.autoplay) == [true, false])
  }

  @Test func turningTheTimerOffWhileCastingRemovesTheStop() async throws {
    let rig = try await castingWithStories(2)
    rig.h.engine.sleepTimer.set(.off)
    await rig.h.engine.flush()
    #expect(rig.remote.queues.last?.map(\.autoplay) == [true, true, true, true])
  }

  @Test func startingToCastMidRunKeepsTheCountForTheQueue() async throws {
    let rig = try await Rig()
    await rig.playLocally(at: 300)
    rig.h.engine.sleepTimer.set(.stories(3))
    await rig.h.send(.ended)  // e02 plays here as story 2
    #expect(rig.h.engine.current?.id == e02)
    await rig.send(.started(deviceName: "Living Room"))
    #expect(rig.remote.queues.last?.map(\.episodeId) == [e02, s2e01, t01])
    #expect(rig.remote.queues.last?.map(\.autoplay) == [true, true, false])
  }

  // MARK: Following the speaker while the app is awake

  @Test func theSpeakerMovingOnWithinTheRunDoesNotStopItAndTheStopItemDoes() async throws {
    let rig = try await castingWithStories(2)
    let loads = rig.remote.loads.count

    // Story 1 ends, the speaker goes on to story 2 by itself: the run continues.
    await rig.report(.itemFinished, item: rig.own(e01, 1))
    await rig.report(.playing(0), item: rig.own(e02, 2))
    #expect(rig.h.engine.current?.id == e02)
    #expect(rig.h.engine.isPlaying)
    #expect(rig.h.engine.sleepTimer.mode == .stories(2))
    #expect(rig.h.engine.sleepTimer.storiesStarted == 2)
    #expect(try await rig.h.listens(a, e01) == 1)
    #expect(rig.remote.loads.count == loads)

    // Story 2 ends and the speaker pauses on the flagged story 3: the phone follows it there.
    await rig.report(.itemFinished, item: rig.own(e02, 2))
    await rig.report(.paused(0), item: rig.own(s2e01, 3))
    #expect(try await rig.h.listens(a, e02) == 1)
    #expect(try await rig.h.listens(a, s2e01) == 0)
    #expect(rig.h.engine.sleepTimer.mode == .off)
    let load = try #require(rig.remote.loads.last)
    #expect(load.url == s2e01CDN)
    #expect(load.startAt == 0)
    #expect(load.autoplay == false)
    #expect(rig.h.engine.current?.id == s2e01)
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.h.engine.isLoaded)
    // The queue it was reloaded with has no stop in it any more.
    #expect(rig.remote.queues.last?.map(\.autoplay).allSatisfy { $0 } == true)
  }

  @Test func theSpeakerReportingTheEndOfTheLastStoryWithoutAnItemChangeStopsToo() async throws {
    let rig = try await castingWithStories(2)
    await rig.report(.itemFinished, item: rig.own(e01, 1))
    await rig.report(.playing(0), item: rig.own(e02, 2))
    await rig.report(.ended, item: rig.own(e02, 2))
    #expect(try await rig.h.listens(a, e02) == 1)
    #expect(rig.h.engine.sleepTimer.mode == .off)
    #expect(rig.remote.loads.last?.url == s2e01CDN)
    #expect(rig.remote.loads.last?.autoplay == false)
    #expect(rig.h.engine.current?.id == s2e01)
    #expect(!rig.h.engine.isPlaying)
  }

  // MARK: Catching up after the app was suspended (the phone locked through the run)

  /// The phone was locked through both stories: the speaker played e01, e02 and stopped paused
  /// on the flagged s2e01. When the app comes back it finds the speaker there: the stop already
  /// happened, so the timer only turns off, both stories are credited and nothing is reloaded
  /// or paused.
  @Test func catchingUpAfterTheSpeakerStoppedAtTheStopItem() async throws {
    let rig = try await castingWithStories(2)
    await rig.send(.suspended)
    let loads = rig.remote.loads.count
    let pauses = rig.remote.pauseCount
    let paused = ReceiverMedia(
      url: s2e01CDN, status: .paused(0), item: rig.own(s2e01, 3))
    await rig.send(.started(deviceName: "Living Room", receiver: paused, resumed: true))
    await rig.h.engine.flush()

    #expect(rig.remote.loads.count == loads)
    #expect(rig.remote.pauseCount == pauses)
    #expect(rig.h.engine.sleepTimer.mode == .off)
    #expect(rig.h.engine.current?.id == s2e01)
    #expect(!rig.h.engine.isPlaying)
    #expect(try await rig.h.listens(a, e01) == 1)
    #expect(try await rig.h.listens(a, e02) == 1)  // wholly skipped over: credited
    #expect(try await rig.h.listens(a, s2e01) == 0)
    // Play plays the story the speaker is on, there.
    await rig.h.engine.togglePlayPause()
    #expect(rig.h.engine.isPlaying)
    #expect(rig.remote.loads.count == loads)
  }

  /// Locked through the end of story 1 only, with three stories to play: the speaker went on to
  /// story 2 by itself and is still playing it. The run is not over: the timer stays, the count
  /// follows the speaker, and nothing is reloaded or paused.
  @Test func catchingUpInTheMiddleOfTheRunKeepsTheTimerAndCountsTheStories() async throws {
    let rig = try await castingWithStories(3)
    await rig.send(.suspended)
    let loads = rig.remote.loads.count
    let pauses = rig.remote.pauseCount
    let playing = ReceiverMedia(
      url: e02CDN, status: .playing(300), item: rig.own(e02, 2))
    await rig.send(.started(deviceName: "Living Room", receiver: playing, resumed: true))
    await rig.h.engine.flush()

    #expect(rig.remote.loads.count == loads)
    #expect(rig.remote.pauseCount == pauses)
    #expect(rig.h.engine.sleepTimer.mode == .stories(3))
    #expect(rig.h.engine.sleepTimer.storiesStarted == 2)
    #expect(rig.h.engine.current?.id == e02)
    #expect(rig.h.engine.isPlaying)
    #expect(try await rig.h.listens(a, e01) == 1)
    // From here it behaves as if the app had been awake: the third story is the last.
    await rig.report(.itemFinished, item: rig.own(e02, 2))
    await rig.report(.playing(0), item: rig.own(s2e01, 3))
    #expect(rig.h.engine.sleepTimer.storiesStarted == 3)
    await rig.report(.itemFinished, item: rig.own(s2e01, 3))
    await rig.report(.paused(0), item: rig.own(t01, 4))
    #expect(rig.h.engine.sleepTimer.mode == .off)
    #expect(rig.remote.loads.last?.autoplay == false)
    #expect(rig.h.engine.current?.id == t01)
  }

  /// Locked through the run, and someone then played the stop item from the speaker's own
  /// controls: the stop already happened; the phone follows what the speaker plays now.
  @Test func catchingUpAfterTheStopItemWasPlayedAgainFromTheSpeaker() async throws {
    let rig = try await castingWithStories(2)
    await rig.send(.suspended)
    let loads = rig.remote.loads.count
    let pauses = rig.remote.pauseCount
    let playing = ReceiverMedia(
      url: s2e01CDN, status: .playing(120), item: rig.own(s2e01, 3))
    await rig.send(.started(deviceName: "Living Room", receiver: playing, resumed: true))
    await rig.h.engine.flush()

    #expect(rig.remote.loads.count == loads)
    #expect(rig.remote.pauseCount == pauses)
    #expect(rig.h.engine.sleepTimer.mode == .off)
    #expect(rig.h.engine.current?.id == s2e01)
    #expect(rig.h.engine.isPlaying)
    #expect(rig.h.engine.position == 120)
    #expect(try await rig.h.listens(a, e01) == 1)
    #expect(try await rig.h.listens(a, e02) == 1)
  }

  /// Resumed with the speaker still on story 1 (it never moved): nothing is counted twice.
  @Test func catchingUpOnTheSameStoryChangesNothing() async throws {
    let rig = try await castingWithStories(2)
    await rig.send(.suspended)
    let loads = rig.remote.loads.count
    let playing = ReceiverMedia(
      url: audioCDN.url(for: "legends/s1/e01.m4a"), status: .playing(890),
      item: rig.own(e01, 1))
    await rig.send(.started(deviceName: "Living Room", receiver: playing, resumed: true))
    await rig.h.engine.flush()
    #expect(rig.remote.loads.count == loads)
    #expect(rig.h.engine.sleepTimer.mode == .stories(2))
    #expect(rig.h.engine.sleepTimer.storiesStarted == 1)
    #expect(rig.h.engine.current?.id == e01)
  }
}
