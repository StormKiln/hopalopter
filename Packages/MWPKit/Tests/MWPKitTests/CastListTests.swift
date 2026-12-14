import Foundation
import MWPCore
import Testing

@testable import MWPKit

/// A play list while casting: the speaker's queue is the list (not library order), it follows
/// the speaker moving on by itself, Next and Previous, the sleep timer's stop item, and the
/// catch-up after the phone was locked. The real `CastAudioPlayer` runs against
/// `FakeRemoteMedia`. Library order is e01, e02, s2e01, t01; the list is s2e01, e01, e02.
@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct CastListTests {
  typealias Rig = CastSessionModelTests.Rig
  let e01 = "legends-s1-e01"
  let e02 = "legends-s1-e02"
  let s2e01 = "legends-s2-e01"
  let t01 = "tales-s1-e01"
  let e01CDN = audioCDN.url(for: "legends/s1/e01.m4a")
  let e02CDN = audioCDN.url(for: "legends/s1/e02.m4a")
  let s2e01CDN = audioCDN.url(for: "legends/s2/e01.mp3")

  /// The list started on the phone, then moved to the speaker. Queue items 1, 2, 3.
  func castingList(_ ids: [String]? = nil) async throws -> Rig {
    let rig = try await Rig()
    await rig.h.engine.play(list: ids ?? [s2e01, e01, e02], shuffled: false, listeners: [a])
    await rig.h.send(.time(100))
    await rig.send(.started(deviceName: "Living Room"))
    return rig
  }

  // MARK: The queue the speaker is given

  @Test func theSpeakersQueueIsTheListAndNothingElse() async throws {
    let rig = try await castingList()
    let queue = try #require(rig.remote.queues.last)
    #expect(queue.map(\.episodeId) == [s2e01, e01, e02])
    #expect(queue.map(\.autoplay) == [true, true, true])
    #expect(rig.remote.loads.last?.startAt == 100)
  }

  @Test func startingAListWhileCastingSendsItsQueue() async throws {
    let rig = try await Rig()
    await rig.playLocally(at: 100)
    await rig.send(.started(deviceName: "Living Room"))
    #expect(rig.remote.queues.last?.map(\.episodeId) == [e01, e02, s2e01, t01])  // library order
    await rig.h.engine.play(list: [t01, e01], shuffled: false, listeners: [a])
    #expect(rig.remote.queues.last?.map(\.episodeId) == [t01, e01])
    #expect(rig.h.engine.current?.id == t01)
  }

  /// The Play favourites button while a Cast session exists: it is shown, and a tap sends the
  /// favourites (library order) to the speaker as its queue.
  @Test func playFavouritesWhileCastingSendsTheListToTheSpeaker() async throws {
    let rig = try await Rig()
    await rig.playLocally(at: 100)
    await rig.send(.started(deviceName: "Living Room"))
    let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
    let service = FavouritesService(
      store: rig.h.store, outbox: rig.h.outbox, deviceId: "dev", clock: TickingClock())
    let selection = ListenerSelection(defaults: defaults)
    selection.toggle(a)
    let home = HomeModel(
      catalog: rig.h.catalog, engine: rig.h.engine, store: rig.h.store,
      profiles: ProfileService(
        store: rig.h.store, outbox: rig.h.outbox, deviceId: "dev", clock: TickingClock()),
      favourites: service, selection: selection, defaults: defaults)
    try await service.set(true, episodeId: t01, for: [a])
    try await service.set(true, episodeId: e02, for: [a])

    #expect(home.playFavouritesButton != nil)
    let outcome = await home.playFavourites { ids, shuffled, listeners in
      await rig.h.engine.play(list: ids, shuffled: shuffled, listeners: listeners)
    }
    #expect(outcome == .started)
    #expect(rig.remote.queues.last?.map(\.episodeId) == [e02, t01])
    #expect(rig.h.engine.current?.id == e02)
    #expect(rig.h.engine.playList?.ids == [e02, t01])
    #expect(home.playFavouritesButton != nil)
  }

  @Test func aStoryChosenOutsideTheListGivesTheSpeakerLibraryOrderAgain() async throws {
    let rig = try await castingList([e02, s2e01])
    await rig.h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    #expect(rig.h.engine.playList == nil)
    #expect(rig.remote.queues.last?.map(\.episodeId) == [e01, e02, s2e01, t01])
  }

  @Test func nextAndPreviousLoadTheListsQueueFromThatStory() async throws {
    let rig = try await castingList()
    await rig.h.engine.next()
    #expect(rig.h.engine.current?.id == e01)
    #expect(rig.remote.queues.last?.map(\.episodeId) == [e01, e02])
    await rig.h.engine.next()
    #expect(rig.remote.queues.last?.map(\.episodeId) == [e02])
    #expect(!rig.h.engine.hasNext)
    let loads = rig.remote.loads.count
    await rig.h.engine.next()  // the list's last story: nothing starts
    #expect(rig.remote.loads.count == loads)
    #expect(rig.h.engine.lastError == nil)

    rig.remote.report(.playing(2), item: rig.own(e02, 1))
    await rig.h.engine.flush()
    await rig.h.engine.previous()
    #expect(rig.h.engine.current?.id == e01)
    #expect(rig.remote.queues.last?.map(\.episodeId) == [e01, e02])
  }

  // MARK: The speaker moves on by itself

  @Test func theSpeakerAdvancingThroughTheListMovesThePhoneAndCreditsEachStoryOnce() async throws {
    let rig = try await castingList()
    await rig.report(.itemFinished, item: rig.own(s2e01, 1))
    await rig.report(.playing(0), item: rig.own(e01, 2))
    #expect(rig.h.engine.current?.id == e01)
    #expect(try await rig.h.listens(a, s2e01) == 1)
    // The same report again credits nothing more.
    await rig.report(.playing(5), item: rig.own(e01, 2))
    #expect(try await rig.h.listens(a, s2e01) == 1)
    #expect(try await rig.h.listens(a, e01) == 0)
    #expect(rig.h.engine.playList?.ids == [s2e01, e01, e02])
  }

  @Test func theLastItemEndingStopsTheListWithoutStartingAnything() async throws {
    let rig = try await castingList()
    await rig.report(.itemFinished, item: rig.own(s2e01, 1))
    await rig.report(.itemFinished, item: rig.own(e01, 2))
    await rig.report(.playing(0), item: rig.own(e02, 3))
    #expect(rig.h.engine.current?.id == e02)
    let loads = rig.remote.loads.count
    await rig.report(.ended, item: rig.own(e02, 3))
    #expect(rig.remote.loads.count == loads)
    #expect(!rig.h.engine.isLoaded)
    #expect(!rig.h.engine.isPlaying)
    #expect(try await rig.h.listens(a, e02) == 1)
    #expect(rig.h.engine.current?.id == e02)  // not t01 or s2e01: library order is not used
  }

  // MARK: Sleep timer

  @Test func theStoriesTimerFlagsTheItemAfterTheNthOfTheList() async throws {
    let rig = try await castingList([s2e01, e01, e02, t01])
    #expect(rig.h.engine.sleepTimer.set(.stories(2)))
    await rig.h.engine.flush()
    let queue = try #require(rig.remote.queues.last)
    #expect(queue.map(\.episodeId) == [s2e01, e01, e02, t01])
    #expect(queue.map(\.autoplay) == [true, true, false, true])
  }

  @Test func theSpeakerStopsAtTheFlaggedListItemAndTheTimerTurnsOff() async throws {
    let rig = try await castingList([s2e01, e01, e02, t01])
    rig.h.engine.sleepTimer.set(.stories(2))
    await rig.h.engine.flush()
    await rig.report(.itemFinished, item: rig.own(s2e01, 1))
    await rig.report(.playing(0), item: rig.own(e01, 2))
    #expect(rig.h.engine.sleepTimer.storiesStarted == 2)
    await rig.report(.itemFinished, item: rig.own(e01, 2))
    await rig.report(.paused(0), item: rig.own(e02, 3))
    #expect(rig.h.engine.sleepTimer.mode == .off)
    #expect(rig.h.engine.current?.id == e02)
    #expect(rig.remote.loads.last?.autoplay == false)
    #expect(!rig.h.engine.isPlaying)
    #expect(try await rig.h.listens(a, s2e01) == 1)
    #expect(try await rig.h.listens(a, e01) == 1)
  }

  @Test func theTimerChangingMidListReshapesTheSpeakersQueueFromTheList() async throws {
    let rig = try await castingList()
    rig.h.engine.sleepTimer.set(.endOfStory)
    await rig.h.engine.flush()
    #expect(rig.remote.queues.last?.map(\.episodeId) == [s2e01, e01, e02])
    #expect(rig.remote.queues.last?.map(\.autoplay) == [true, false, true])
  }

  // MARK: Catching up after the app was suspended

  /// The phone was locked while the speaker played s2e01 and e01 and went on into e02: the app
  /// finds the speaker on its own queue (the list's) and follows it, without a reload, crediting
  /// the stories it played through. Under library order e02 is not after s2e01, so the queue
  /// would not have been recognised as ours and the story reloaded.
  @Test func catchingUpOnAListItemFollowsTheSpeakerWithoutReloading() async throws {
    let rig = try await castingList()
    await rig.send(.suspended)
    let loads = rig.remote.loads.count
    let pauses = rig.remote.pauseCount
    let playing = ReceiverMedia(url: e02CDN, status: .playing(120), item: rig.own(e02, 3))
    await rig.send(.started(deviceName: "Living Room", receiver: playing, resumed: true))
    await rig.h.engine.flush()

    #expect(rig.remote.loads.count == loads)
    #expect(rig.remote.pauseCount == pauses)
    #expect(rig.h.engine.current?.id == e02)
    #expect(rig.h.engine.isPlaying)
    #expect(rig.h.engine.position == 120)
    #expect(try await rig.h.listens(a, s2e01) == 1)
    #expect(try await rig.h.listens(a, e01) == 1)
    #expect(try await rig.h.listens(a, e02) == 0)
    #expect(rig.h.engine.playList?.ids == [s2e01, e01, e02])
  }

  @Test func catchingUpAfterTheStoriesTimerStoppedTheSpeakerOnTheFlaggedListItem() async throws {
    let rig = try await castingList([s2e01, e01, e02, t01])
    rig.h.engine.sleepTimer.set(.stories(2))
    await rig.h.engine.flush()
    await rig.send(.suspended)
    let loads = rig.remote.loads.count
    let paused = ReceiverMedia(url: e02CDN, status: .paused(0), item: rig.own(e02, 3))
    await rig.send(.started(deviceName: "Living Room", receiver: paused, resumed: true))
    await rig.h.engine.flush()

    #expect(rig.remote.loads.count == loads)
    #expect(rig.h.engine.sleepTimer.mode == .off)
    #expect(rig.h.engine.current?.id == e02)
    #expect(!rig.h.engine.isPlaying)
    #expect(try await rig.h.listens(a, s2e01) == 1)
    #expect(try await rig.h.listens(a, e01) == 1)
    #expect(try await rig.h.listens(a, e02) == 0)
  }

  // MARK: Back on the phone

  @Test func theListCarriesOnLocallyWhenThePhoneTakesTheStoryBack() async throws {
    let rig = try await castingList()
    await rig.report(.itemFinished, item: rig.own(s2e01, 1))
    await rig.report(.playing(0), item: rig.own(e01, 2))
    await rig.h.engine.returnToLocalPlayer()
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(rig.h.engine.current?.id == e01)
    #expect(rig.h.engine.playList?.ids == [s2e01, e01, e02])
    #expect(rig.h.engine.hasNext)
  }

  // MARK: The app relaunched with no timer

  let t01CDN = audioCDN.url(for: "tales/s1/e01.m4a")
  let ghost = "left-the-catalog"

  /// A relaunch: a fresh app (same store and clock) whose resumed session is on `id`.
  func relaunched(
    _ store: FakeBedtimeStore, _ clock: HandClock, on id: String, _ itemId: Int, at url: URL,
    nonce: String?, ourOldQueue: String? = nil, status: RemoteStatus = .playing(100)
  ) async throws -> Rig {
    // The tag of the queue the last launch sent is kept with the resume marker: `nonce` is ours
    // unless the test says the queue the last launch sent was another (`ourOldQueue`).
    let marker = FakeResumeMarker()
    marker.nonce = ourOldQueue ?? nonce
    let rig = try await Rig(resumeMarker: marker, bedtimeStore: store, bedtimeNow: { clock.date })
    let item = RemoteItem(episodeId: id, itemId: itemId, nonce: nonce)
    await rig.send(
      .started(
        deviceName: "Living Room", receiver: ReceiverMedia(url: url, status: status, item: item),
        resumed: true))
    await rig.h.engine.flush()
    return rig
  }

  /// The first launch: `list` cast with no timer, then the app is killed.
  func listFirstLaunch(
    _ list: [String], store: FakeBedtimeStore, clock: HandClock
  ) async throws -> String {
    let rig = try await Rig(bedtimeStore: store, bedtimeNow: { clock.date })
    await rig.h.engine.play(list: list, shuffled: false, listeners: [a])
    await rig.h.send(.time(100))
    await rig.send(.started(deviceName: "Living Room"))
    await rig.h.engine.flush()
    let nonce = try #require(rig.remote.nonces.last)
    #expect(store.run?.queueNonce == nonce)
    #expect(store.run?.listIds == list)
    #expect(store.run?.stories == nil)
    return nonce
  }

  @Test func relaunchingWithNoTimerRestoresTheListAndCreditsEachStoryOnce() async throws {
    let store = FakeBedtimeStore()
    let clock = HandClock()
    let nonce = try await listFirstLaunch([t01, e02, e01], store: store, clock: clock)

    let rig = try await relaunched(store, clock, on: t01, 1, at: t01CDN, nonce: nonce)
    // The speaker's queue is taken over as it is: nothing is sent and the list is back.
    #expect(rig.remote.queues.isEmpty)
    #expect(rig.remote.adoptions.count == 1)
    #expect(rig.h.engine.current?.id == t01)
    #expect(rig.h.engine.playList?.ids == [t01, e02, e01])
    #expect(rig.h.engine.isPlaying)
    #expect(rig.h.engine.sleepTimer.mode == .off)

    func ours(_ id: String, _ itemId: Int) -> RemoteItem {
      RemoteItem(episodeId: id, itemId: itemId, nonce: nonce)
    }
    await rig.report(.itemFinished, item: ours(t01, 1))
    await rig.report(.playing(0), item: ours(e02, 2))
    #expect(rig.h.engine.current?.id == e02)
    #expect(try await rig.h.listens(a, t01) == 1)
    // The same report again credits nothing more.
    await rig.report(.playing(5), item: ours(e02, 2))
    #expect(try await rig.h.listens(a, t01) == 1)
    #expect(try await rig.h.listens(a, e02) == 0)
    await rig.report(.itemFinished, item: ours(e02, 2))
    await rig.report(.playing(0), item: ours(e01, 3))
    #expect(rig.h.engine.current?.id == e01)
    #expect(try await rig.h.listens(a, e02) == 1)
    #expect(try await rig.h.listens(a, e01) == 0)
    #expect(rig.remote.queues.isEmpty)
    #expect(store.run?.listIds == [t01, e02, e01])
  }

  @Test func theListEndingForgetsTheSavedList() async throws {
    let store = FakeBedtimeStore()
    let clock = HandClock()
    let nonce = try await listFirstLaunch([e02, e01], store: store, clock: clock)
    let rig = try await relaunched(store, clock, on: e02, 1, at: e02CDN, nonce: nonce)
    await rig.report(.itemFinished, item: RemoteItem(episodeId: e02, itemId: 1, nonce: nonce))
    await rig.report(.playing(0), item: RemoteItem(episodeId: e01, itemId: 2, nonce: nonce))
    #expect(store.run?.listIds == [e02, e01])
    await rig.report(.ended, item: RemoteItem(episodeId: e01, itemId: 2, nonce: nonce))
    #expect(try await rig.h.listens(a, e01) == 1)
    #expect(store.run == nil)
  }

  @Test func aTimerChoiceKeepsTheListAndALaterOffStillDoes() async throws {
    let store = FakeBedtimeStore()
    let clock = HandClock()
    let rig = try await Rig(bedtimeStore: store, bedtimeNow: { clock.date })
    await rig.h.engine.play(list: [t01, e02, e01], shuffled: false, listeners: [a])
    await rig.h.send(.time(100))
    await rig.send(.started(deviceName: "Living Room"))
    #expect(rig.h.engine.sleepTimer.set(.minutes(15)))
    await rig.h.engine.flush()
    #expect(store.run?.listIds == [t01, e02, e01])
    #expect(store.run?.queueNonce == rig.remote.nonces.last)
    #expect(rig.h.engine.sleepTimer.set(.off))
    await rig.h.engine.flush()
    #expect(store.run?.listIds == [t01, e02, e01])
    #expect(store.run?.queueNonce == rig.remote.nonces.last)
  }

  /// End of story on a list: the queue has the stop on its second item. The list is kept, the
  /// speaker's queue is taken over with that stop in it, and the timer is armed again.
  @Test func relaunchingWithEndOfStoryRestoresTheListAndStillStopsAfterTheStory() async throws {
    let store = FakeBedtimeStore()
    let clock = HandClock()
    let first = try await Rig(bedtimeStore: store, bedtimeNow: { clock.date })
    await first.h.engine.play(list: [t01, e02, e01], shuffled: false, listeners: [a])
    await first.h.send(.time(100))
    await first.send(.started(deviceName: "Living Room"))
    #expect(first.h.engine.sleepTimer.set(.endOfStory))
    await first.h.engine.flush()
    let nonce = try #require(first.remote.nonces.last)
    #expect(first.remote.queues.last?.map(\.autoplay) == [true, false, true])
    #expect(store.run?.queueNonce == nonce)
    #expect(store.run?.listIds == [t01, e02, e01])
    #expect(store.run?.storyId == t01)

    let rig = try await relaunched(store, clock, on: t01, 1, at: t01CDN, nonce: nonce)
    // Taken over as it is, stop and all: nothing is sent and the list is back.
    #expect(rig.remote.queues.isEmpty)
    #expect(rig.remote.adoptions.count == 1)
    #expect(rig.h.engine.playList?.ids == [t01, e02, e01])
    #expect(rig.h.engine.current?.id == t01)
    #expect(rig.h.engine.sleepTimer.mode == .endOfStory)

    func ours(_ id: String, _ itemId: Int) -> RemoteItem {
      RemoteItem(episodeId: id, itemId: itemId, nonce: nonce)
    }
    await rig.report(.itemFinished, item: ours(t01, 1))
    await rig.report(.paused(0), item: ours(e02, 2))
    #expect(rig.h.engine.sleepTimer.mode == .off)
    #expect(rig.h.engine.current?.id == e02)
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.remote.loads.last?.url == e02CDN)
    #expect(rig.remote.loads.last?.autoplay == false)
    #expect(try await rig.h.listens(a, t01) == 1)
    #expect(try await rig.h.listens(a, e02) == 0)
    #expect(try await rig.h.listens(a, e01) == 0)
  }

  /// The first launch: `[t01, e02, e01]` cast, End of story set while t01 plays, then killed.
  func endOfStoryFirstLaunch(store: FakeBedtimeStore, clock: HandClock) async throws -> String {
    let first = try await Rig(bedtimeStore: store, bedtimeNow: { clock.date })
    await first.h.engine.play(list: [t01, e02, e01], shuffled: false, listeners: [a])
    await first.h.send(.time(100))
    await first.send(.started(deviceName: "Living Room"))
    first.h.engine.sleepTimer.set(.endOfStory)
    await first.h.engine.flush()
    return try #require(first.remote.nonces.last)
  }

  /// The speaker stopped on the flagged item while the app was away and was played again from
  /// its own controls: the stop already happened, so the timer stays off (the story would
  /// otherwise be stopped a second time). The speaker's queue is still ours, so it is adopted
  /// as it is: a speaker that is playing doesn't re-buffer.
  @Test func relaunchingAfterTheEndOfStoryStopDoesNotArmTheTimerAgainOrReload() async throws {
    let store = FakeBedtimeStore()
    let clock = HandClock()
    let nonce = try await endOfStoryFirstLaunch(store: store, clock: clock)

    let rig = try await relaunched(
      store, clock, on: e02, 2, at: e02CDN, nonce: nonce, status: .playing(200))
    #expect(rig.h.engine.sleepTimer.mode == .off)
    #expect(rig.h.engine.current?.id == e02)
    #expect(rig.h.engine.playList?.ids == [t01, e02, e01])
    #expect(rig.h.engine.isPlaying)
    #expect(rig.h.engine.position == 200)
    #expect(rig.remote.queues.isEmpty)
    #expect(rig.remote.adoptions.count == 1)
    #expect(store.run?.listIds == [t01, e02, e01])
    #expect(store.run?.endOfStory == nil)
  }

  /// Another sender's queue (or one with no tag) on the story End of story was set on: the stop
  /// is ours, so our list queue is sent in its place with the stop in it, as for After N stories.
  @Test func relaunchingOntoAnotherSendersQueueLoadsTheListWithTheEndOfStoryStop() async throws {
    let store = FakeBedtimeStore()
    let clock = HandClock()
    _ = try await endOfStoryFirstLaunch(store: store, clock: clock)

    let rig = try await relaunched(
      store, clock, on: t01, 1, at: t01CDN, nonce: "someone-else", ourOldQueue: "ours-before")
    // Not our queue: left alone (nothing adopted, nothing loaded over it), and the run is over.
    #expect(rig.remote.adoptions.isEmpty)
    #expect(rig.remote.queues.isEmpty)
    #expect(rig.h.engine.current == nil)
    #expect(rig.h.engine.sleepTimer.mode == .off)
  }

  @Test func relaunchingOntoAQueueWithNoTagLoadsTheListWithTheEndOfStoryStop() async throws {
    let store = FakeBedtimeStore()
    let clock = HandClock()
    _ = try await endOfStoryFirstLaunch(store: store, clock: clock)

    let rig = try await relaunched(
      store, clock, on: t01, 1, at: t01CDN, nonce: nil, ourOldQueue: "ours-before")
    #expect(rig.remote.adoptions.isEmpty)
    #expect(rig.remote.queues.isEmpty)
    #expect(rig.h.engine.current == nil)
    #expect(rig.h.engine.sleepTimer.mode == .off)
  }

  @Test func relaunchingAfterTheListWasLeftGivesLibraryOrder() async throws {
    let store = FakeBedtimeStore()
    let clock = HandClock()
    let rig = try await Rig(bedtimeStore: store, bedtimeNow: { clock.date })
    await rig.h.engine.play(list: [t01, e02, e01], shuffled: false, listeners: [a])
    await rig.h.send(.time(100))
    await rig.send(.started(deviceName: "Living Room"))
    #expect(store.run?.listIds == [t01, e02, e01])
    // A story outside the list: the speaker gets library order and nothing is kept.
    await rig.h.engine.play(episodeId: s2e01, listeners: [a], reason: .userSelected)
    #expect(rig.h.engine.playList == nil)
    #expect(store.run == nil)
    let nonce = try #require(rig.remote.nonces.last)

    let next = try await relaunched(store, clock, on: s2e01, 3, at: s2e01CDN, nonce: nonce)
    #expect(next.h.engine.playList == nil)
    #expect(next.h.engine.current?.id == s2e01)
    #expect(next.remote.adoptions.isEmpty)
    #expect(next.remote.queues.last?.map(\.episodeId) == [s2e01, t01])  // library order
  }

  @Test func aSavedListThatNamesAStoryOutOfTheCatalogFallsBackToLibraryOrder() async throws {
    let store = FakeBedtimeStore()
    let clock = HandClock()
    let nonce = try await listFirstLaunch([e01, t01, e02], store: store, clock: clock)
    store.run?.listIds = [e01, t01, ghost]

    let rig = try await relaunched(store, clock, on: e01, 1, at: e01CDN, nonce: nonce)
    #expect(rig.h.engine.playList == nil)
    #expect(rig.h.engine.current?.id == e01)
    #expect(rig.h.engine.sleepTimer.mode == .off)
    // Not taken over by its tag: loaded again in library order, and nothing is kept.
    #expect(rig.remote.adoptions.isEmpty)
    #expect(rig.remote.queues.last?.map(\.episodeId) == [e01, e02, s2e01, t01])
    #expect(store.run == nil)
    for id in [e01, e02, s2e01, t01] { #expect(try await rig.h.listens(a, id) == 0) }
  }

  @Test func aSavedListOlderThanSixHoursIsNotRestored() async throws {
    let store = FakeBedtimeStore()
    let clock = HandClock()
    let nonce = try await listFirstLaunch([t01, e02, e01], store: store, clock: clock)
    clock.advance(hours: SleepTimer.savedRunLifetime / 3600 + 1)

    let rig = try await relaunched(store, clock, on: t01, 1, at: t01CDN, nonce: nonce)
    #expect(rig.h.engine.playList == nil)
    #expect(rig.remote.adoptions.isEmpty)
    #expect(rig.remote.queues.last?.map(\.episodeId) == [t01])  // library order: t01 is last
    #expect(store.run == nil)
  }

  @Test func aSpeakerOnAnotherSendersQueueForgetsTheSavedList() async throws {
    let store = FakeBedtimeStore()
    let clock = HandClock()
    _ = try await listFirstLaunch([t01, e02, e01], store: store, clock: clock)
    let rig = try await relaunched(
      store, clock, on: t01, 1, at: t01CDN, nonce: "someone-else", ourOldQueue: "ours-before")
    #expect(rig.h.engine.playList == nil)
    #expect(rig.remote.adoptions.isEmpty)
    #expect(rig.remote.queues.isEmpty)  // left alone
    #expect(store.run == nil)
  }

  /// Saved before lists were kept without a timer: every field is there, `stories` is a number.
  @Test func aRunSavedByAnOlderBuildStillDecodes() throws {
    let old = Data(
      """
      {"stories":2,"storiesStarted":1,"storyId":"legends-s1-e01","queueNonce":"n",\
      "listIds":["tales-s1-e01"],"savedAt":0}
      """.utf8)
    let run = try JSONDecoder().decode(SavedBedtimeRun.self, from: old)
    #expect(run.stories == 2)
    #expect(run.listIds == ["tales-s1-e01"])
    let listOnly = SavedBedtimeRun(
      stories: nil, storiesStarted: 0, storyId: nil, queueNonce: "n", listIds: [t01, e01],
      savedAt: Date(timeIntervalSince1970: 0))
    let again = try JSONDecoder().decode(
      SavedBedtimeRun.self, from: JSONEncoder().encode(listOnly))
    #expect(again == listOnly)
  }
}
