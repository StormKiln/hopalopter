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

  /// "Start bedtime" on Home while a Cast session exists: the Continue story goes to the speaker
  /// through the engine's own play (so the session model's hold and rejoin apply), and the
  /// speaker's queue carries the stop after story 2.
  @Test func startBedtimeWhileCastingPlaysOnTheSpeakerWithTheStop() async throws {
    let rig = try await Rig()
    await rig.playLocally(at: 100)
    await rig.send(.started(deviceName: "Living Room"))
    await rig.h.engine.pause()
    let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
    let selection = ListenerSelection(defaults: defaults)
    selection.toggle(a)
    let home = HomeModel(
      catalog: rig.h.catalog, engine: rig.h.engine, store: rig.h.store,
      profiles: ProfileService(
        store: rig.h.store, outbox: rig.h.outbox, deviceId: "dev", clock: TickingClock()),
      favourites: FavouritesService(
        store: rig.h.store, outbox: rig.h.outbox, deviceId: "dev", clock: TickingClock()),
      selection: selection, defaults: defaults)
    let loads = rig.remote.loads.count

    let outcome = await home.startBedtime(
      play: { await rig.h.engine.play(episodeId: $0, listeners: [a], reason: .userSelected) },
      setTimer: { rig.h.engine.sleepTimer.set($0) })
    await rig.h.engine.flush()

    #expect(outcome == .started)
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(rig.h.engine.current?.id == e01)
    #expect(rig.remote.loads.count > loads)  // it was sent to the speaker, not played here
    #expect(rig.h.engine.sleepTimer.mode == .stories(2))
    #expect(rig.h.engine.sleepTimer.storiesStarted == 1)
    #expect(rig.remote.queues.last?.map(\.episodeId) == [e01, e02, s2e01, t01])
    #expect(rig.remote.queues.last?.map(\.autoplay) == [true, true, false, true])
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

  // MARK: Changing the count and going back on the speaker

  @Test func changingTheCountWhileCastingMovesTheStopInTheSpeakersQueue() async throws {
    let rig = try await castingWithStories(3)
    #expect(rig.remote.queues.last?.map(\.autoplay) == [true, true, true, false])
    rig.h.engine.sleepTimer.set(.stories(2))
    await rig.h.engine.flush()
    #expect(rig.h.engine.sleepTimer.storiesStarted == 1)
    #expect(rig.remote.queues.last?.map(\.autoplay) == [true, true, false, true])
    // Reselecting the same count sends the speaker nothing.
    let queues = rig.remote.queues.count
    rig.h.engine.sleepTimer.set(.stories(2))
    await rig.h.engine.flush()
    #expect(rig.remote.queues.count == queues)
  }

  /// The speaker's own "previous" in a run: the count stays where it was, so the story it went
  /// back to is the run's last one, and the speaker's queue must stop after it.
  @Test func theSpeakerGoingBackGetsTheStopMovedToFollowTheEngine() async throws {
    let rig = try await castingWithStories(3)
    await rig.report(.itemFinished, item: rig.own(e01, 1))
    await rig.report(.playing(0), item: rig.own(e02, 2))
    await rig.report(.itemFinished, item: rig.own(e02, 2))
    await rig.report(.playing(0), item: rig.own(s2e01, 3))
    #expect(rig.h.engine.sleepTimer.storiesStarted == 3)
    let queues = rig.remote.queues.count

    await rig.report(.playing(0), item: rig.own(e02, 2))  // back to story 2
    #expect(rig.h.engine.current?.id == e02)
    #expect(rig.h.engine.sleepTimer.storiesStarted == 3)  // going back adds nothing
    #expect(rig.remote.queues.count == queues + 1)
    #expect(rig.remote.queues.last?.map(\.episodeId) == [e02, s2e01, t01])
    #expect(rig.remote.queues.last?.map(\.autoplay) == [true, false, true])
  }

  // MARK: The app relaunched mid-run

  /// What the receiver reports after a relaunch, for an item of the queue the first launch sent.
  func resumed(
    _ rig: Rig, _ id: String, _ itemId: Int, _ status: RemoteStatus, nonce: String?,
    url: URL
  ) -> CastSessionModel.Event {
    let item = RemoteItem(episodeId: id, itemId: itemId, nonce: nonce)
    return .started(
      deviceName: "Living Room", receiver: ReceiverMedia(url: url, status: status, item: item),
      resumed: true)
  }

  /// The first launch: casting with `.stories(n)`, the speaker gone on to story 2, then killed.
  func firstLaunch(
    _ n: Int, store: FakeBedtimeStore, clock: HandClock
  ) async throws -> (nonce: String, rig: Rig) {
    let rig = try await Rig(bedtimeStore: store, bedtimeNow: { clock.date })
    await rig.playLocally(at: 300)
    await rig.send(.started(deviceName: "Living Room"))
    await rig.report(.playing(880), item: rig.own(e01, 1))
    rig.h.engine.sleepTimer.set(.stories(n))
    await rig.h.engine.flush()
    await rig.report(.itemFinished, item: rig.own(e01, 1))
    await rig.report(.playing(0), item: rig.own(e02, 2))
    let nonce = try #require(rig.remote.nonces.last)
    #expect(store.run?.queueNonce == nonce)
    #expect(store.run?.storiesStarted == 2)
    return (nonce, rig)
  }

  @Test func relaunchingMidRunTakesOverTheSpeakersQueueWithoutReloadingIt() async throws {
    let store = FakeBedtimeStore()
    let clock = HandClock()
    let (nonce, _) = try await firstLaunch(2, store: store, clock: clock)

    let rig = try await Rig(bedtimeStore: store, bedtimeNow: { clock.date })
    // The launch alone arms nothing: the run is pending until the session resumes onto it.
    #expect(rig.h.engine.sleepTimer.mode == .off)
    #expect(rig.h.engine.sleepTimer.pendingRun != nil)
    await rig.send(
      resumed(rig, e02, 2, .playing(120), nonce: nonce, url: e02CDN))
    await rig.h.engine.flush()

    // The speaker keeps the queue it has, with its stop; nothing is sent to it.
    #expect(rig.remote.queues.isEmpty)
    #expect(rig.remote.playCount == 0)
    #expect(rig.remote.adoptions.count == 1)
    #expect(rig.h.engine.current?.id == e02)
    #expect(rig.h.engine.isPlaying)
    #expect(rig.h.engine.position == 120)
    #expect(rig.h.engine.sleepTimer.mode == .stories(2))
    #expect(rig.h.engine.sleepTimer.storiesStarted == 2)
    #expect(store.run?.queueNonce == nonce)

    // And the phone follows it to the stop, as if it had never gone away.
    await rig.report(.itemFinished, item: RemoteItem(episodeId: e02, itemId: 2, nonce: nonce))
    await rig.report(.paused(0), item: RemoteItem(episodeId: s2e01, itemId: 3, nonce: nonce))
    #expect(rig.h.engine.sleepTimer.mode == .off)
    #expect(store.run == nil)
    #expect(rig.h.engine.current?.id == s2e01)
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.remote.loads.last?.url == s2e01CDN)
    #expect(rig.remote.loads.last?.autoplay == false)
    #expect(try await rig.h.listens(a, e02) == 1)
  }

  @Test func relaunchingMidRunPausedOnTheSpeakerAdoptsItPausedWithoutReloading() async throws {
    let store = FakeBedtimeStore()
    let clock = HandClock()
    let (nonce, _) = try await firstLaunch(2, store: store, clock: clock)
    let rig = try await Rig(bedtimeStore: store, bedtimeNow: { clock.date })
    await rig.send(resumed(rig, e02, 2, .paused(300), nonce: nonce, url: e02CDN))
    await rig.h.engine.flush()
    #expect(rig.remote.queues.isEmpty)
    #expect(rig.h.engine.current?.id == e02)
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.h.engine.sleepTimer.storiesStarted == 2)
    // Play plays it on the speaker, with nothing loaded.
    await rig.h.engine.togglePlayPause()
    #expect(rig.h.engine.isPlaying)
    #expect(rig.remote.queues.isEmpty)
  }

  /// Another sender's queue of the same stories isn't ours to take over: ours goes on the
  /// speaker, and it still carries the run's stop.
  @Test func relaunchingOntoAnotherSendersQueueLoadsOursWithTheRunsStop() async throws {
    let store = FakeBedtimeStore()
    let clock = HandClock()
    _ = try await firstLaunch(2, store: store, clock: clock)
    let marker = FakeResumeMarker()
    marker.nonce = "ours-before"
    let rig = try await Rig(resumeMarker: marker, bedtimeStore: store, bedtimeNow: { clock.date })
    await rig.send(resumed(rig, e02, 2, .playing(120), nonce: "someone-else", url: e02CDN))
    await rig.h.engine.flush()
    // Left alone: nothing loaded over it, nothing adopted, and the run is over.
    #expect(rig.remote.queues.isEmpty)
    #expect(rig.remote.adoptions.isEmpty)
    #expect(rig.h.engine.current == nil)
    #expect(rig.h.engine.sleepTimer.mode == .off)
  }

  /// A queue with no tag we know (another sender's, or one that lost it) that holds the run's
  /// stories is replaced by ours, built from the restored count, so it still has the stop.
  @Test func relaunchingOntoAQueueWithNoTagStillSendsTheStop() async throws {
    let store = FakeBedtimeStore()
    let clock = HandClock()
    _ = try await firstLaunch(2, store: store, clock: clock)
    let marker = FakeResumeMarker()
    marker.nonce = "ours-before"
    let rig = try await Rig(resumeMarker: marker, bedtimeStore: store, bedtimeNow: { clock.date })
    await rig.send(resumed(rig, e02, 2, .playing(120), nonce: nil, url: e02CDN))
    await rig.h.engine.flush()
    #expect(rig.remote.queues.isEmpty)
    #expect(rig.h.engine.current == nil)
    #expect(rig.h.engine.sleepTimer.mode == .off)
  }

  // MARK: Stale runs: a saved run never stops an unrelated session

  /// Killed while casting, and the receiver timed out: no session resumes. An hour later someone
  /// plays a story on the phone for a sibling: nothing stops it after story 2.
  @Test func aRunWhoseSpeakerNeverResumedDoesNotStopALaterLocalSession() async throws {
    let store = FakeBedtimeStore()
    let clock = HandClock()
    _ = try await firstLaunch(2, store: store, clock: clock)
    clock.advance(hours: 1)
    let rig = try await Rig(bedtimeStore: store, bedtimeNow: { clock.date })
    await rig.h.engine.play(episodeId: e02, listeners: [a], reason: .userSelected)
    #expect(rig.h.engine.sleepTimer.mode == .off)
    #expect(store.run == nil)
    await rig.h.send(.ended)
    #expect(rig.h.engine.current?.id == s2e01)
    #expect(rig.h.engine.isPlaying)
  }

  /// The grace passed with no session: a session that resumes later is somebody else's.
  @Test func aSessionResumingAfterTheGraceDoesNotTakeUpTheSavedRun() async throws {
    let store = FakeBedtimeStore()
    let clock = HandClock()
    let (nonce, _) = try await firstLaunch(2, store: store, clock: clock)
    let marker = FakeResumeMarker()
    marker.nonce = nonce
    let rig = try await Rig(resumeMarker: marker, bedtimeStore: store, bedtimeNow: { clock.date })
    await rig.h.scheduler.fireLast()
    await rig.send(resumed(rig, e02, 2, .playing(120), nonce: nonce, url: e02CDN))
    await rig.h.engine.flush()
    #expect(rig.h.engine.sleepTimer.mode == .off)
    #expect(rig.remote.queues.last?.map(\.autoplay).allSatisfy { $0 } == true)
  }

  /// A session resumes onto another story than the run's queue holds (the story before it, with
  /// another sender's tag): unrelated, so the run is forgotten and plain playback goes on.
  @Test func aSessionOnAStoryOutsideTheRunsQueueForgetsTheSavedRun() async throws {
    let store = FakeBedtimeStore()
    let clock = HandClock()
    _ = try await firstLaunch(2, store: store, clock: clock)
    let rig = try await Rig(bedtimeStore: store, bedtimeNow: { clock.date })
    let e01CDN = audioCDN.url(for: "legends/s1/e01.m4a")
    await rig.send(resumed(rig, e01, 1, .playing(30), nonce: "someone-else", url: e01CDN))
    await rig.h.engine.flush()
    #expect(rig.h.engine.sleepTimer.mode == .off)
    #expect(rig.h.engine.sleepTimer.pendingRun == nil)
    #expect(store.run == nil)
    #expect(rig.remote.queues.isEmpty)  // not our queue: left alone
  }

  // MARK: The app relaunched mid-run, casting a play list

  let t01CDN = audioCDN.url(for: "tales/s1/e01.m4a")
  let e01CDN = audioCDN.url(for: "legends/s1/e01.m4a")
  let ghost = "left-the-catalog"

  /// The first launch: `list` playing on a speaker with `.stories(n)`, the speaker on its first
  /// story, then the app is killed.
  func listFirstLaunch(
    _ list: [String], _ n: Int, store: FakeBedtimeStore, clock: HandClock
  ) async throws -> String {
    let rig = try await Rig(bedtimeStore: store, bedtimeNow: { clock.date })
    await rig.h.engine.play(list: list, shuffled: false, listeners: [a])
    await rig.h.send(.time(100))
    await rig.send(.started(deviceName: "Living Room"))
    #expect(rig.h.engine.sleepTimer.set(.stories(n)))
    await rig.h.engine.flush()
    let nonce = try #require(rig.remote.nonces.last)
    #expect(store.run?.queueNonce == nonce)
    #expect(store.run?.listIds == list)
    #expect(store.run?.storiesStarted == 1)
    return nonce
  }

  /// What the relaunched app sees on its own list queue.
  func ours(_ id: String, _ itemId: Int, _ nonce: String) -> RemoteItem {
    RemoteItem(episodeId: id, itemId: itemId, nonce: nonce)
  }

  /// Library order puts e02 between e01 and s2e01; the list does not. The engine must follow
  /// the list the speaker's queue was built from, so e02 is neither credited nor counted.
  @Test func relaunchingMidListFollowsTheListNotLibraryOrder() async throws {
    let store = FakeBedtimeStore()
    let clock = HandClock()
    let nonce = try await listFirstLaunch([e01, s2e01], 3, store: store, clock: clock)

    let rig = try await Rig(bedtimeStore: store, bedtimeNow: { clock.date })
    await rig.send(resumed(rig, e01, 1, .playing(100), nonce: nonce, url: e01CDN))
    await rig.h.engine.flush()
    // The speaker's queue is taken over as it is, and the list is back.
    #expect(rig.remote.queues.isEmpty)
    #expect(rig.remote.adoptions.count == 1)
    #expect(rig.h.engine.current?.id == e01)
    #expect(rig.h.engine.playList?.ids == [e01, s2e01])
    #expect(rig.h.engine.sleepTimer.mode == .stories(3))
    #expect(rig.h.engine.sleepTimer.storiesStarted == 1)

    await rig.report(.itemFinished, item: ours(e01, 1, nonce))
    await rig.report(.playing(0), item: ours(s2e01, 2, nonce))
    #expect(rig.h.engine.current?.id == s2e01)
    #expect(rig.h.engine.sleepTimer.storiesStarted == 2)
    #expect(rig.h.engine.sleepTimer.mode == .stories(3))
    #expect(try await rig.h.listens(a, e01) == 1)
    #expect(try await rig.h.listens(a, e02) == 0)
    #expect(try await rig.h.listens(a, s2e01) == 0)
    #expect(store.run?.listIds == [e01, s2e01])
    #expect(rig.remote.queues.isEmpty)
  }

  /// A list that goes against library order: the phone must follow the speaker through it to the
  /// stop, crediting each story once, and the timer must not stay armed.
  @Test func relaunchingMidListStopsWhereTheListsQueueStops() async throws {
    let store = FakeBedtimeStore()
    let clock = HandClock()
    let nonce = try await listFirstLaunch([t01, e02, e01], 2, store: store, clock: clock)

    let rig = try await Rig(bedtimeStore: store, bedtimeNow: { clock.date })
    await rig.send(resumed(rig, t01, 1, .playing(100), nonce: nonce, url: t01CDN))
    await rig.h.engine.flush()
    #expect(rig.remote.queues.isEmpty)
    #expect(rig.h.engine.playList?.ids == [t01, e02, e01])

    await rig.report(.itemFinished, item: ours(t01, 1, nonce))
    await rig.report(.playing(0), item: ours(e02, 2, nonce))
    #expect(rig.h.engine.current?.id == e02)
    #expect(rig.h.engine.sleepTimer.storiesStarted == 2)
    #expect(try await rig.h.listens(a, t01) == 1)

    // The speaker stops on e01, the item after the second story.
    await rig.report(.itemFinished, item: ours(e02, 2, nonce))
    await rig.report(.paused(0), item: ours(e01, 3, nonce))
    #expect(rig.h.engine.sleepTimer.mode == .off)
    // The run is over, but the list is still the speaker's queue (e01 waits paused at its end).
    #expect(store.run?.stories == nil)
    #expect(store.run?.listIds == [t01, e02, e01])
    #expect(rig.h.engine.current?.id == e01)
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.remote.loads.last?.url == e01CDN)
    #expect(rig.remote.loads.last?.autoplay == false)
    #expect(try await rig.h.listens(a, t01) == 1)
    #expect(try await rig.h.listens(a, e02) == 1)
    #expect(try await rig.h.listens(a, e01) == 0)
  }

  /// The saved list names a story that has left the catalog: it is not guessed at. The queue is
  /// not taken over by its tag; library order is used from the story the speaker is on, the
  /// queue is loaded again with the stop where library order puts it, and nobody gets a listen
  /// for stories that did not play.
  @Test func aSavedListThatCannotBeRestoredFallsBackToLibraryOrderKeepingTheStop() async throws {
    let store = FakeBedtimeStore()
    let clock = HandClock()
    let nonce = try await listFirstLaunch([e01, t01, e02], 2, store: store, clock: clock)
    store.run?.listIds = [e01, t01, ghost]

    let rig = try await Rig(bedtimeStore: store, bedtimeNow: { clock.date })
    await rig.send(resumed(rig, e01, 1, .playing(100), nonce: nonce, url: e01CDN))
    await rig.h.engine.flush()
    #expect(rig.h.engine.playList == nil)
    #expect(rig.h.engine.current?.id == e01)
    #expect(rig.h.engine.sleepTimer.mode == .stories(2))
    #expect(rig.h.engine.sleepTimer.storiesStarted == 1)
    // Loaded again, in library order, with the stop on the item after the second story.
    #expect(rig.remote.adoptions.isEmpty)
    #expect(rig.remote.queues.count == 1)
    #expect(rig.remote.queues.last?.map(\.episodeId) == [e01, e02, s2e01, t01])
    #expect(rig.remote.queues.last?.map(\.autoplay) == [true, true, false, true])
    #expect(store.run?.listIds == nil)
    #expect(store.run?.queueNonce == rig.remote.nonces.last)
    for id in [e01, e02, s2e01, t01] { #expect(try await rig.h.listens(a, id) == 0) }

    // And the phone follows library order from here.
    await rig.report(.itemFinished, item: rig.own(e01, 1))
    await rig.report(.playing(0), item: rig.own(e02, 2))
    #expect(rig.h.engine.current?.id == e02)
    #expect(rig.h.engine.sleepTimer.storiesStarted == 2)
    #expect(try await rig.h.listens(a, e01) == 1)
    #expect(try await rig.h.listens(a, e02) == 0)
  }

  /// The speaker is a story ahead of the run's story in a list that has lost a story, and library
  /// order puts the two the other way round: the run still counts the story as the list's next
  /// (the speaker's queue was the list's), so the count moves on and the reloaded queue stops
  /// where the count says, not a full run later.
  @Test func aSpeakerAheadInAListThatCannotBeRestoredIsCountedByTheSavedOrder() async throws {
    let store = FakeBedtimeStore()
    let clock = HandClock()
    let nonce = try await listFirstLaunch([s2e01, e01, e02], 3, store: store, clock: clock)
    store.run?.listIds = [s2e01, e01, ghost]

    let rig = try await Rig(bedtimeStore: store, bedtimeNow: { clock.date })
    await rig.send(resumed(rig, e01, 2, .playing(100), nonce: nonce, url: e01CDN))
    await rig.h.engine.flush()
    #expect(rig.h.engine.playList == nil)
    #expect(rig.h.engine.current?.id == e01)
    #expect(rig.h.engine.sleepTimer.mode == .stories(3))
    #expect(rig.h.engine.sleepTimer.storiesStarted == 2)  // e01 is the second story of the run
    // Story 3 is e02: the stop is the item after it, which library order makes s2e01. (Before
    // the count followed the saved order the run stayed on story 1 and played one story more.)
    #expect(rig.remote.adoptions.isEmpty)
    #expect(rig.remote.queues.last?.map(\.episodeId) == [e01, e02, s2e01, t01])
    #expect(rig.remote.queues.last?.map(\.autoplay) == [true, true, false, true])
    for id in [s2e01, e01, e02, t01] { #expect(try await rig.h.listens(a, id) == 0) }
  }

  /// The same, where the unrestorable list's order puts the speaker's story last in library
  /// order: the run must not read as "the speaker stopped long ago" and switch itself off.
  @Test func aSpeakerAheadInAListThatCannotBeRestoredKeepsTheRunArmed() async throws {
    let store = FakeBedtimeStore()
    let clock = HandClock()
    let nonce = try await listFirstLaunch([e01, t01, e02], 3, store: store, clock: clock)
    store.run?.listIds = [e01, t01, ghost]

    let rig = try await Rig(bedtimeStore: store, bedtimeNow: { clock.date })
    await rig.send(resumed(rig, t01, 2, .playing(100), nonce: nonce, url: t01CDN))
    await rig.h.engine.flush()
    #expect(rig.h.engine.current?.id == t01)
    #expect(rig.h.engine.sleepTimer.mode == .stories(3))
    #expect(rig.h.engine.sleepTimer.storiesStarted == 2)
    #expect(rig.remote.queues.last?.map(\.episodeId) == [t01])  // the library's last story
    #expect(try await rig.h.listens(a, e01) == 0)
  }

  /// And with room in the library for the stop: story 2 of 2 is on the speaker, so the reloaded
  /// queue stops on the item after it.
  @Test func aSpeakerAheadInAListThatCannotBeRestoredStillGetsTheStopInTheReloadedQueue()
    async throws
  {
    let store = FakeBedtimeStore()
    let clock = HandClock()
    let nonce = try await listFirstLaunch([e01, e02, t01], 2, store: store, clock: clock)
    store.run?.listIds = [e01, e02, ghost]

    let rig = try await Rig(bedtimeStore: store, bedtimeNow: { clock.date })
    await rig.send(resumed(rig, e02, 2, .playing(100), nonce: nonce, url: e02CDN))
    await rig.h.engine.flush()
    #expect(rig.h.engine.sleepTimer.mode == .stories(2))
    #expect(rig.h.engine.sleepTimer.storiesStarted == 2)
    #expect(rig.remote.queues.last?.map(\.episodeId) == [e02, s2e01, t01])
    #expect(rig.remote.queues.last?.map(\.autoplay) == [true, false, true])
  }

  /// A run saved before lists existed has no list in it: it is in library order.
  @Test func aRunSavedWithoutAListDecodesAsLibraryOrder() throws {
    let old = Data(
      """
      {"stories":2,"storiesStarted":1,"storyId":"legends-s1-e01","queueNonce":"n","savedAt":0}
      """.utf8)
    let run = try JSONDecoder().decode(SavedBedtimeRun.self, from: old)
    #expect(run.listIds == nil)
    #expect(run.queueNonce == "n")
    let withList = SavedBedtimeRun(
      stories: 2, storiesStarted: 1, storyId: e01, queueNonce: "n", listIds: [t01, e01],
      savedAt: Date(timeIntervalSince1970: 0))
    let again = try JSONDecoder().decode(
      SavedBedtimeRun.self, from: JSONEncoder().encode(withList))
    #expect(again == withList)
  }

  // MARK: Taking over a queue is one step

  /// No status can be taken for live between attaching and adopting: the first one that moves
  /// to a later item is reported as catching up (the app was away).
  @Test func attachingAQueueCatchesUpBeforeAnyLiveStatus() async throws {
    let remote = FakeRemoteMedia()
    let player = CastAudioPlayer(remote: remote, ticker: ManualTicker())
    let log = EventLog()
    let queue = (1...3).map { CastQueuePlayerTests.item($0) }
    player.attach(queue: queue, nonce: "tag", startAt: 100, playing: true, onEvent: log.sink)
    #expect(remote.adoptions.count == 1)
    #expect(remote.queues.isEmpty)  // nothing sent
    #expect(player.owns(RemoteItem(episodeId: "e1", nonce: "tag")))
    remote.report(.playing(0), item: RemoteItem(episodeId: "e2", itemId: 2, nonce: "tag"))
    #expect(
      log.events.contains(.itemChanged(episodeId: "e2", finished: true, catchingUp: true)))
  }
  /// The phone was dead through the run's end: the speaker is on the stop item, paused. The
  /// stop already happened, so the timer turns off and the story is adopted as it is.
  @Test func relaunchingAfterTheSpeakerStoppedAtTheStopItemEndsTheRun() async throws {
    let store = FakeBedtimeStore()
    let clock = HandClock()
    let (nonce, _) = try await firstLaunch(2, store: store, clock: clock)
    let rig = try await Rig(bedtimeStore: store, bedtimeNow: { clock.date })
    await rig.send(resumed(rig, s2e01, 3, .paused(0), nonce: nonce, url: s2e01CDN))
    await rig.h.engine.flush()
    #expect(rig.h.engine.sleepTimer.mode == .off)
    #expect(store.run == nil)
    #expect(rig.h.engine.current?.id == s2e01)
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.remote.queues.last?.map(\.autoplay).allSatisfy { $0 } == true)
    #expect(rig.remote.loads.last?.autoplay == false)
  }

  /// Still inside a longer run: the speaker went on to story 3 of 4 while the app was away.
  @Test func relaunchingFurtherOnInsideTheRunCountsTheStoriesTheSpeakerPlayed() async throws {
    let store = FakeBedtimeStore()
    let clock = HandClock()
    let (nonce, _) = try await firstLaunch(4, store: store, clock: clock)
    let rig = try await Rig(bedtimeStore: store, bedtimeNow: { clock.date })
    await rig.send(resumed(rig, s2e01, 3, .playing(10), nonce: nonce, url: s2e01CDN))
    await rig.h.engine.flush()
    #expect(rig.remote.queues.isEmpty)
    #expect(rig.h.engine.sleepTimer.mode == .stories(4))
    #expect(rig.h.engine.sleepTimer.storiesStarted == 3)
  }

  @Test func relaunchingAfterTheRunExpiredLoadsAPlainQueue() async throws {
    let store = FakeBedtimeStore()
    let clock = HandClock()
    let (nonce, _) = try await firstLaunch(2, store: store, clock: clock)
    clock.advance(hours: SleepTimer.savedRunLifetime / 3600 + 1)
    let marker = FakeResumeMarker()
    marker.nonce = nonce
    let rig = try await Rig(resumeMarker: marker, bedtimeStore: store, bedtimeNow: { clock.date })
    #expect(rig.h.engine.sleepTimer.mode == .off)
    await rig.send(resumed(rig, e02, 2, .playing(120), nonce: nonce, url: e02CDN))
    await rig.h.engine.flush()
    #expect(rig.remote.queues.last?.map(\.autoplay).allSatisfy { $0 } == true)
    #expect(rig.h.engine.sleepTimer.mode == .off)
  }

  // MARK: A long library keeps the speaker's queue

  static func item(_ n: Int, autoplay: Bool = true) -> AudioQueueItem {
    var item = CastQueuePlayerTests.item(n)
    item.autoplay = autoplay
    return item
  }

  /// A queue loaded at the 50-item cap runs out before the same library does from a later
  /// story: the sleep timer changing must not reload the speaker for that alone.
  @Test func aCappedQueueMovingOnIsNotReloadedForItsShorterTail() async throws {
    let remote = FakeRemoteMedia()
    let player = CastAudioPlayer(remote: remote, ticker: ManualTicker())
    let log = EventLog()
    let meta = AudioItemMetadata(
      title: "T", subtitle: "S", episodeId: "e1", upcoming: (2...50).map { Self.item($0) })
    try await player.load(Self.item(1).url, startAt: 0, metadata: meta, onEvent: log.sink)
    player.play()
    remote.report(.playing(5), item: RemoteItem(episodeId: "e1", itemId: 1))
    for n in 2...4 {
      remote.report(.playing(0), item: RemoteItem(episodeId: "e\(n)", itemId: n))
    }
    #expect(remote.queues.count == 1)
    // From e4 the library holds 49 more (e5 to e53); the speaker has e5 to e50.
    player.updateUpcoming((5...53).map { Self.item($0) }, after: "e4")
    #expect(remote.queues.count == 1)
    // A change in what is ahead does reload.
    player.updateUpcoming(
      (5...53).map { Self.item($0, autoplay: $0 != 6) }, after: "e4")
    #expect(remote.queues.count == 2)
  }

  @Test func anUncappedShorterQueueIsStillReloadedWhenTheTimerLetsItRunOn() async throws {
    let remote = FakeRemoteMedia()
    let player = CastAudioPlayer(remote: remote, ticker: ManualTicker())
    let log = EventLog()
    let meta = AudioItemMetadata(title: "T", subtitle: "S", episodeId: "e1", upcoming: [])
    try await player.load(Self.item(1).url, startAt: 0, metadata: meta, onEvent: log.sink)
    player.updateUpcoming([Self.item(2), Self.item(3)], after: "e1")
    #expect(remote.queues.count == 2)
  }
}
