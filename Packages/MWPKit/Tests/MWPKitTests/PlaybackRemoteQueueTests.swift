import Foundation
import MWPCore
import Testing

@testable import MWPKit

/// The engine with a receiver queue: what it asks the remote player to load, and how it
/// follows the receiver moving from one queue item to the next. `FakeAudioPlayer` stands in
/// for the Cast player (it can emit `.itemChanged`).
@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct PlaybackRemoteQueueTests {
  let e01 = "legends-s1-e01"
  let e02 = "legends-s1-e02"
  let s2e01 = "legends-s2-e01"
  /// The library's last story: the only one of the second (last) collection.
  let t01 = "tales-s1-e01"

  func listenOps(_ h: Harness) async throws -> Int {
    try await h.outbox.pending(limit: .max).filter {
      if case .listen = $0.op { true } else { false }
    }.count
  }

  func send(_ player: FakeAudioPlayer, _ events: AudioPlayerEvent...) async {
    for e in events { player.emit(e) }
    await player.drain()
  }

  /// Plays `e01` for `listeners` on this device, then hands it to a fake receiver.
  func casting(_ h: Harness, listeners: [String] = [a]) async -> FakeAudioPlayer {
    await h.engine.play(episodeId: e01, listeners: listeners, reason: .userSelected)
    let remote = FakeAudioPlayer()
    await h.engine.switchPlayer(to: remote, kind: .remote)
    return remote
  }

  // MARK: What is loaded

  @Test func theLocalPlayerGetsNoQueueTheRemoteOneGetsTheRestOfTheLibrary() async throws {
    let h = try await Harness()
    let remote = await casting(h)
    #expect(h.player.metadatas.last??.upcoming.isEmpty == true)
    #expect(h.player.metadatas.last??.episodeId == nil)

    let meta = try #require(remote.metadatas.last ?? nil)
    #expect(meta.episodeId == e01)
    // Crosses seasons, then into the next collection; stops after the library's last story.
    #expect(meta.upcoming.map(\.episodeId) == [e02, s2e01, t01])
    #expect(
      meta.upcoming.map(\.url) == [
        audioCDN.url(for: "legends/s1/e02.m4a"), audioCDN.url(for: "legends/s2/e01.mp3"),
        audioCDN.url(for: "tales/s1/e01.m4a"),
      ])
    #expect(
      meta.upcoming.map(\.title) == [
        "The Pumpkin of Magic Woods (Part II)", "Return", "A Tale",
      ])
    #expect(meta.upcoming[1].subtitle == "Legends of Magic Woods, season 2")
    #expect(meta.upcoming[1].artworkURL == audioCDN.url(for: "art/s2e01.jpg"))
  }

  /// The story in the next collection is shown as its own: its collection's name and artwork,
  /// not the legends it follows.
  @Test func theQueueIntoTheNextCollectionCarriesThatCollectionsSubtitleAndArtwork() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: s2e01, listeners: [a], reason: .userSelected)
    let remote = FakeAudioPlayer()
    await h.engine.switchPlayer(to: remote, kind: .remote)
    let meta = try #require(remote.metadatas.last ?? nil)
    #expect(meta.subtitle == "Legends of Magic Woods, season 2")
    let next = try #require(meta.upcoming.first)
    #expect(meta.upcoming.map(\.episodeId) == [t01])
    #expect(next.title == "A Tale")
    #expect(next.subtitle == "Tales, season 1")
    // Tales has no artwork, and the story has none: nothing, not the legends' picture.
    #expect(next.artworkURL == nil)
  }

  @Test func everyRemoteStartCarriesAQueueFromThatStory() async throws {
    let h = try await Harness()
    let remote = await casting(h)
    await h.engine.next()
    #expect(remote.metadatas.last??.episodeId == e02)
    #expect(remote.metadatas.last??.upcoming.map(\.episodeId) == [s2e01, t01])
    await h.engine.play(episodeId: s2e01, listeners: [a], reason: .startOver)
    #expect(remote.metadatas.last??.episodeId == s2e01)
    #expect(remote.metadatas.last??.upcoming.map(\.episodeId) == [t01])
    await h.engine.play(episodeId: t01, listeners: [a], reason: .startOver)
    #expect(remote.metadatas.last??.episodeId == t01)
    #expect(remote.metadatas.last??.upcoming.isEmpty == true)
  }

  @Test func downloadedFilesAreNeverQueuedForTheReceiver() async throws {
    let local = URL(fileURLWithPath: "/tmp/e02.m4a")
    let h = try await Harness(files: FakeFiles(files: [e02: local]))
    let remote = await casting(h)
    let queued = try #require(remote.metadatas.last ?? nil).upcoming
    #expect(queued.first?.url == audioCDN.url(for: "legends/s1/e02.m4a"))
  }

  // MARK: The receiver moves on

  @Test func anItemChangeIsASequentialAdvanceWithoutANewLoad() async throws {
    let h = try await Harness()
    try await h.seed(a, e02, 300)
    let remote = await casting(h)
    await send(remote, .time(100))
    let loads = remote.loads.count

    await send(remote, .itemChanged(episodeId: e02, finished: true))

    #expect(try await h.listens(a, e01) == 1)  // finished() on the previous recorder
    #expect(try await h.saved(a, e01) == 0)
    #expect(h.engine.current?.id == e02)
    #expect(h.engine.position == 0)
    #expect(try await h.saved(a, e02) == 0)  // starts at 0:00 and overwrites the saved place
    #expect(h.engine.isPlaying)
    #expect(h.engine.isLoaded)
    #expect(remote.loads.count == loads)  // no new load
    #expect(h.player.loads.count == 1)

    // The new recorder records the new story.
    await send(remote, .time(12))
    #expect(try await h.saved(a, e02) == 12)
    #expect(try await h.listens(a, e02) == 0)
    #expect(try await listenOps(h) == 1)
  }

  @Test func theNewStoryIsTheLastOneForTheListeners() async throws {
    let h = try await Harness()
    let remote = await casting(h)
    await send(remote, .itemChanged(episodeId: e02, finished: true))
    let state = try await h.store.state(profileId: a)
    #expect(state?.lastEpisodeId == e02)
  }

  @Test func theSameItemReportedAgainCreditsNothingMore() async throws {
    let h = try await Harness()
    let remote = await casting(h, listeners: [a, b])
    await send(remote, .itemChanged(episodeId: e02, finished: true))
    await send(remote, .time(5))
    await send(
      remote, .itemChanged(episodeId: e02, finished: true),
      .itemChanged(episodeId: e02, finished: true))
    #expect(try await h.listens(a, e01) == 1)
    #expect(try await h.listens(b, e01) == 1)
    #expect(try await h.listens(a, e02) == 0)
    #expect(try await listenOps(h) == 2)
    #expect(try await h.saved(a, e02) == 5)  // the second report did not start a new recorder
    #expect(remote.loads.count == 1)
  }

  @Test func chainedChangesCreditEachStoryOnce() async throws {
    let h = try await Harness()
    let remote = await casting(h)
    await send(
      remote, .itemChanged(episodeId: e02, finished: true), .time(10),
      .itemChanged(episodeId: s2e01, finished: true))
    #expect(try await h.listens(a, e01) == 1)
    #expect(try await h.listens(a, e02) == 1)
    #expect(try await h.listens(a, s2e01) == 0)
    #expect(h.engine.current?.id == s2e01)
    #expect(h.engine.hasNext)  // the next collection's first story
  }

  @Test func theReceiverCarriesOnFromACollectionsLastStoryIntoTheNextCollection() async throws {
    let h = try await Harness()
    let remote = await casting(h)
    await send(
      remote, .itemChanged(episodeId: e02, finished: true),
      .itemChanged(episodeId: s2e01, finished: true), .itemChanged(episodeId: t01, finished: true)
    )
    #expect(try await h.listens(a, e01) == 1)
    #expect(try await h.listens(a, e02) == 1)
    #expect(try await h.listens(a, s2e01) == 1)
    #expect(try await h.listens(a, t01) == 0)
    #expect(h.engine.current?.id == t01)
    #expect(!h.engine.hasNext)
    #expect(remote.loads.count == 1)  // the receiver's own queue, no new load
  }

  @Test func theLastStoryEndingStillCreditsOnceAndStops() async throws {
    let h = try await Harness()
    let remote = await casting(h)
    await send(
      remote, .itemChanged(episodeId: e02, finished: true),
      .itemChanged(episodeId: s2e01, finished: true), .itemChanged(episodeId: t01, finished: true)
    )
    await send(remote, .time(290), .ended)
    #expect(try await h.listens(a, t01) == 1)
    #expect(!h.engine.isLoaded)
    #expect(remote.loads.count == 1)  // the end of the library: nothing to load
    #expect(try await listenOps(h) == 4)
  }

  @Test func theLastStoryOfACollectionEndingOnTheReceiverLoadsTheNextCollection() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: s2e01, listeners: [a], reason: .userSelected)
    let remote = FakeAudioPlayer()
    await h.engine.switchPlayer(to: remote, kind: .remote)
    await send(remote, .time(590), .ended)
    #expect(try await h.listens(a, s2e01) == 1)
    #expect(h.engine.current?.id == t01)
    #expect(remote.loads.last == .init(url: audioCDN.url(for: "tales/s1/e01.m4a"), startAt: 0))
    #expect(remote.metadatas.last??.subtitle == "Tales, season 1")
  }

  @Test func aSkippedOverStoryIsCreditedForEveryListener() async throws {
    let h = try await Harness()
    let remote = await casting(h, listeners: [a, b])
    await send(remote, .itemChanged(episodeId: s2e01, finished: true))
    for story in [e01, e02] {
      #expect(try await h.listens(a, story) == 1)
      #expect(try await h.listens(b, story) == 1)
    }
    #expect(try await listenOps(h) == 4)
  }

  @Test func aStoryAlreadyCreditedBeforeTheChangeIsNotCreditedAgain() async throws {
    let h = try await Harness()
    let remote = await casting(h)
    await send(remote, .time(870))  // past 90%: credited by the recorder's tick
    #expect(try await h.listens(a, e01) == 1)
    await send(remote, .itemChanged(episodeId: e02, finished: true))
    #expect(try await h.listens(a, e01) == 1)
    #expect(try await listenOps(h) == 1)
  }

  @Test func aChangeToAnEarlierStoryLeavesWithoutCredit() async throws {
    let h = try await Harness()
    let remote = await casting(h)
    await send(remote, .itemChanged(episodeId: e02, finished: true), .time(100))
    let credited = try await listenOps(h)
    // Someone used "previous" on the speaker.
    await send(remote, .itemChanged(episodeId: e01, finished: true))
    #expect(h.engine.current?.id == e01)
    #expect(h.engine.position == 0)
    #expect(try await h.listens(a, e02) == 0)
    #expect(try await listenOps(h) == credited)
    #expect(try await h.saved(a, e02) == 100)
    #expect(try await h.saved(a, e01) == 0)
  }

  @Test func anItemTheCatalogDoesNotKnowIsIgnored() async throws {
    let h = try await Harness()
    let remote = await casting(h)
    await send(remote, .time(50), .itemChanged(episodeId: "no-such-story", finished: true))
    #expect(h.engine.current?.id == e01)
    #expect(h.engine.position == 50)
    #expect(try await listenOps(h) == 0)
  }

  @Test func eventsOfTheOldPlayerAfterAnItemChangeAreStillDropped() async throws {
    let h = try await Harness()
    let remote = await casting(h)
    // The replaced local item.
    await send(h.player, .itemChanged(episodeId: e02, finished: true), .ended)
    #expect(h.engine.current?.id == e01)
    await send(remote, .itemChanged(episodeId: e02, finished: true))
    await send(h.player, .ended)
    #expect(h.engine.current?.id == e02)
    #expect(try await h.listens(a, e01) == 1)
  }

  @Test func anEndOfStoryTimerStopsAtTheItemChangeOnTheNextStoryLoadedPaused() async throws {
    let h = try await Harness()
    let remote = await casting(h)
    h.engine.sleepTimer.set(.endOfStory)
    await send(remote, .itemChanged(episodeId: e02, finished: true))
    #expect(try await h.listens(a, e01) == 1)
    #expect(h.engine.sleepTimer.mode == .off)
    #expect(!h.engine.isPlaying)
    #expect(remote.pauseCount >= 1)
    // The speaker is told where it stands: the story it moved to, loaded paused at 0:00, with
    // the queue after it (no stop in it any more).
    #expect(remote.loads.last == .init(url: audioCDN.url(for: "legends/s1/e02.m4a"), startAt: 0))
    #expect(!remote.isPlaying)
    #expect(remote.metadatas.last??.upcoming.map(\.autoplay) == [true, true])
    #expect(h.engine.current?.id == e02)
    #expect(h.engine.isLoaded)
    #expect(try await h.saved(a, e02) == 0)
    // Play plays it there.
    let loads = remote.loads.count
    await h.engine.togglePlayPause()
    #expect(h.engine.isPlaying)
    #expect(remote.isPlaying)
    #expect(remote.loads.count == loads)
  }

  @Test func anEndOfStoryTimerReachingTheEndOnTheSpeakerAlsoSettlesOnTheNextStory() async throws {
    let h = try await Harness()
    let remote = await casting(h)
    h.engine.sleepTimer.set(.endOfStory)
    await send(remote, .time(100), .ended)
    #expect(try await h.listens(a, e01) == 1)
    #expect(h.engine.sleepTimer.mode == .off)
    #expect(remote.loads.last == .init(url: audioCDN.url(for: "legends/s1/e02.m4a"), startAt: 0))
    #expect(!remote.isPlaying)
    #expect(!h.engine.isPlaying)
    #expect(h.engine.current?.id == e02)
  }

  @Test func anEndOfStoryTimerAtTheLibrarysLastStoryOnTheSpeakerJustStops() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: t01, listeners: [a], reason: .startOver)
    let remote = FakeAudioPlayer()
    await h.engine.switchPlayer(to: remote, kind: .remote)
    h.engine.sleepTimer.set(.endOfStory)
    await send(remote, .ended)
    #expect(remote.loads.count == 1)
    #expect(!h.engine.isLoaded)
    #expect(!h.engine.isPlaying)
    #expect(h.engine.sleepTimer.mode == .off)
  }

  /// Here the timer leaves the story that ended loaded, as it always has.
  @Test func anEndOfStoryTimerHereLeavesTheEndedStory() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    h.engine.sleepTimer.set(.endOfStory)
    await send(h.player, .ended)
    #expect(h.engine.current?.id == e01)
    #expect(!h.engine.isLoaded)
    #expect(h.player.loads.count == 1)
  }

  @Test func theReceiverEndingWithoutAnItemChangeStillAdvancesByLoading() async throws {
    let h = try await Harness()
    let remote = await casting(h)
    await send(remote, .time(100), .ended)
    #expect(h.engine.current?.id == e02)
    #expect(remote.loads.last == .init(url: audioCDN.url(for: "legends/s1/e02.m4a"), startAt: 0))
    #expect(remote.metadatas.last??.upcoming.map(\.episodeId) == [s2e01, t01])
    #expect(try await h.listens(a, e01) == 1)
  }

  // MARK: Adopting what the speaker is already playing

  @Test func adoptingARemoteStoryLoadsItAtTheReceiversPlaceForTheGivenListeners() async throws {
    let h = try await Harness()
    let remote = FakeAudioPlayer()
    await h.engine.switchPlayer(to: remote, kind: .remote)  // relaunch: nothing loaded
    let adopted = await h.engine.adoptRemote(
      episodeId: e02, listeners: [a, b], position: 120, playing: true)
    #expect(adopted)
    #expect(h.engine.current?.id == e02)
    #expect(h.engine.listeners == [a, b])
    #expect(h.engine.position == 120)
    #expect(h.engine.isPlaying)
    #expect(remote.loads == [.init(url: audioCDN.url(for: "legends/s1/e02.m4a"), startAt: 120)])
    #expect(remote.metadatas.last??.upcoming.map(\.episodeId) == [s2e01, t01])
    #expect(try await h.saved(a, e02) == 120)
    #expect(try await listenOps(h) == 0)
  }

  @Test func adoptingAPausedReceiverStaysPaused() async throws {
    let h = try await Harness()
    let remote = FakeAudioPlayer()
    await h.engine.switchPlayer(to: remote, kind: .remote)
    await h.engine.adoptRemote(episodeId: e01, listeners: [a], position: 33, playing: false)
    #expect(h.engine.isLoaded)
    #expect(!h.engine.isPlaying)
    #expect(remote.playCount == 0)
    #expect(try await h.saved(a, e01) == 33)
  }

  @Test func adoptingNeedsListenersAndAKnownStory() async throws {
    let h = try await Harness()
    let remote = FakeAudioPlayer()
    await h.engine.switchPlayer(to: remote, kind: .remote)
    let noListeners = await h.engine.adoptRemote(
      episodeId: e01, listeners: [], position: 1, playing: true)
    let unknown = await h.engine.adoptRemote(
      episodeId: "nope", listeners: [a], position: 1, playing: true)
    #expect(!noListeners)
    #expect(!unknown)
    #expect(h.engine.current == nil)
    #expect(remote.loads.isEmpty)
  }

  // MARK: The session ends

  @Test func returningToThisDeviceAfterAPendingEndSettlesOnTheNextStoryPaused() async throws {
    let h = try await Harness()
    try await h.seed(a, e02, 300)
    let remote = await casting(h)
    await send(remote, .time(100))

    // The story ends on the speaker and, before the engine has handled it, the session ends.
    h.engine.noteRemoteSessionEnding()
    remote.emit(.ended)
    let returned = await h.engine.returnToLocalPlayer()

    #expect(returned)
    #expect(remote.loads.count == 1)  // nothing was sent to the speaker that is going away
    #expect(h.engine.activePlayerKind == .local)
    #expect(h.engine.current?.id == e02)
    #expect(!h.engine.isPlaying)
    #expect(h.engine.isLoaded)
    #expect(h.player.loads.last == .init(url: audioCDN.url(for: "legends/s1/e02.m4a"), startAt: 0))
    #expect(h.player.isPlaying == false)
    #expect(try await h.listens(a, e01) == 1)
    #expect(try await h.saved(a, e02) == 0)
    #expect(try await listenOps(h) == 1)
  }

  @Test func returningAfterTheReceiverReportedTheNextItemSettlesOnIt() async throws {
    let h = try await Harness()
    let remote = await casting(h)
    await send(remote, .time(100))
    remote.emit(.itemChanged(episodeId: e02, finished: true))  // reported, not yet handled
    remote.emit(.time(4))
    await h.engine.returnToLocalPlayer()
    #expect(h.engine.current?.id == e02)
    #expect(h.player.loads.last == .init(url: audioCDN.url(for: "legends/s1/e02.m4a"), startAt: 4))
    #expect(!h.engine.isPlaying)
    #expect(try await h.saved(a, e02) == 4)
    #expect(try await h.listens(a, e01) == 1)
  }

  @Test func returningNeverResumesEvenIfAnAdvanceStartedTheNextStoryOnTheSpeaker() async throws {
    let h = try await Harness()
    let remote = await casting(h)
    await send(remote, .time(890))
    remote.emit(.ended)  // no `noteRemoteSessionEnding`: the advance loads on the speaker
    await h.engine.returnToLocalPlayer()
    #expect(h.engine.current?.id == e02)
    #expect(!h.engine.isPlaying)
    #expect(h.player.playCount == 1)  // only the original start played here
    #expect(try await listenOps(h) == 1)
  }

  @Test func eventsFromTheSpeakerAfterReturningAreDropped() async throws {
    let h = try await Harness()
    let remote = await casting(h)
    await send(remote, .time(300))
    await h.engine.returnToLocalPlayer()
    await send(remote, .time(5), .itemChanged(episodeId: e02, finished: true), .ended)
    #expect(h.engine.current?.id == e01)
    #expect(h.engine.position == 300)
    #expect(try await listenOps(h) == 0)
  }

  @Test func noteRemoteSessionEndingIsForgottenOnceTheSessionIsGone() async throws {
    let h = try await Harness()
    var remote = await casting(h)
    h.engine.noteRemoteSessionEnding()
    await h.engine.returnToLocalPlayer()
    // A later session works as usual: a story ending advances by loading on the speaker.
    remote = FakeAudioPlayer()
    await h.engine.switchPlayer(to: remote, kind: .remote)
    await h.engine.resume()
    await send(remote, .time(890), .ended)
    #expect(remote.loads.last?.url == audioCDN.url(for: "legends/s1/e02.m4a"))
  }

  // MARK: Sleep timer

  @Test func theQueueRespectsTheSleepTimerFromTheStart() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    h.engine.sleepTimer.set(.endOfStory)
    let remote = FakeAudioPlayer()
    await h.engine.switchPlayer(to: remote, kind: .remote)
    #expect(remote.metadatas.last??.upcoming.map(\.autoplay) == [false, true, true])
    #expect(h.player.upcomingUpdates.isEmpty)

    h.engine.sleepTimer.set(.minutes(15))
    await h.engine.next()
    #expect(remote.metadatas.last??.upcoming.isEmpty == true)
  }

  @Test func settingOrClearingTheTimerWhileCastingUpdatesTheReceiversQueue() async throws {
    let h = try await Harness()
    let remote = await casting(h)
    #expect(remote.upcomingUpdates.isEmpty)

    h.engine.sleepTimer.set(.endOfStory)
    await h.engine.flush()
    #expect(remote.upcomingUpdates.last?.map(\.autoplay) == [false, true, true])
    #expect(remote.upcomingUpdates.last?.map(\.episodeId) == [e02, s2e01, t01])

    h.engine.sleepTimer.set(.minutes(30))
    await h.engine.flush()
    #expect(remote.upcomingUpdates.last?.isEmpty == true)

    h.engine.sleepTimer.set(.off)
    await h.engine.flush()
    #expect(remote.upcomingUpdates.last?.map(\.autoplay) == [true, true, true])
    #expect(remote.upcomingUpdates.count == 3)
  }

  @Test func theTimerFiringWhileCastingPausesAndRestoresTheQueue() async throws {
    let h = try await Harness()
    let remote = await casting(h)
    h.engine.sleepTimer.set(.minutes(15))
    await h.engine.flush()
    await h.scheduler.fireLast()
    await h.engine.flush()
    #expect(!h.engine.isPlaying)
    #expect(remote.pauseCount >= 1)
    #expect(remote.upcomingUpdates.last?.map(\.episodeId) == [e02, s2e01, t01])
    // Paused before the queue was updated: the update can't start playback.
    #expect(remote.playingAtUpdates.last == false)
  }

  @Test func theTimerChangingWhilePlayingHereOrWithNothingLoadedUpdatesNothing() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    h.engine.sleepTimer.set(.endOfStory)
    await h.engine.flush()
    #expect(h.player.upcomingUpdates.isEmpty)

    let idle = try await Harness()
    let remote = FakeAudioPlayer()
    await idle.engine.switchPlayer(to: remote, kind: .remote)
    idle.engine.sleepTimer.set(.endOfStory)
    await idle.engine.flush()
    #expect(remote.upcomingUpdates.isEmpty)
  }

  // MARK: Crediting matches the in-app Next

  @Test func nextOnTheSpeakerBeforeTheEndCreditsNothingForTheStoryLeft() async throws {
    let h = try await Harness()
    let remote = await casting(h)
    await send(remote, .time(100))
    await send(remote, .itemChanged(episodeId: e02, finished: false))
    #expect(try await h.listens(a, e01) == 0)
    #expect(try await h.saved(a, e01) == 100)  // left where it was, as in the app
    #expect(h.engine.current?.id == e02)
    #expect(try await h.saved(a, e02) == 0)
  }

  @Test func theReceiverMovingOnAfterNinetyPercentCreditsTheStory() async throws {
    let h = try await Harness()
    let remote = await casting(h)
    await send(remote, .time(840))
    await send(remote, .itemChanged(episodeId: e02, finished: false))
    #expect(try await h.listens(a, e01) == 1)
    #expect(try await h.saved(a, e01) == 0)
    #expect(try await listenOps(h) == 1)
  }

  @Test func storiesWhollySkippedOverAreCreditedEvenWhenTheReceiverDidNotSayFinished() async throws
  {
    let h = try await Harness()
    let remote = await casting(h)
    await send(remote, .time(100))
    await send(remote, .itemChanged(episodeId: s2e01, finished: false))
    #expect(try await h.listens(a, e01) == 0)  // the one we were on: left, not finished
    #expect(try await h.listens(a, e02) == 1)  // played through while we weren't listening
    #expect(h.engine.current?.id == s2e01)
  }

  // MARK: Adopting never credits

  @Test func adoptingPastNinetyPercentNeverCreditedGivesExactlyOneListen() async throws {
    // The engine before the relaunch was suspended with the phone locked: it never ticked to
    // 90%, so nobody was credited and nothing was saved.
    let h = try await Harness()
    let remote = FakeAudioPlayer()
    await h.engine.switchPlayer(to: remote, kind: .remote)
    await h.engine.adoptRemote(episodeId: e01, listeners: [a], position: 855, playing: true)
    await send(remote, .time(870), .ended)
    #expect(try await h.listens(a, e01) == 1)
    #expect(try await listenOps(h) == 1)
  }

  @Test func adoptingWithASavedPlacePastNinetyPercentAddsNoListen() async throws {
    // The tick that crossed 90% saved the place, so the earlier engine had credited them.
    let h = try await Harness()
    try await h.store.insert(
      ListenEvent(
        id: UUID(), profileId: a, episodeId: e01, completedAt: old, deviceId: "dev"))
    try await h.seed(a, e01, 830)  // 92%
    let remote = FakeAudioPlayer()
    await h.engine.switchPlayer(to: remote, kind: .remote)
    await h.engine.adoptRemote(episodeId: e01, listeners: [a], position: 850, playing: true)
    await send(remote, .time(860), .ended)
    #expect(try await h.listens(a, e01) == 1)  // the one already there
    #expect(try await listenOps(h) == 0)
  }

  @Test func adoptingCreditsOnlyThoseWhoseSavedPlaceIsPastNinetyPercent() async throws {
    let h = try await Harness()
    try await h.seed(a, e01, 830)
    let remote = FakeAudioPlayer()
    await h.engine.switchPlayer(to: remote, kind: .remote)
    await h.engine.adoptRemote(episodeId: e01, listeners: [a, b], position: 850, playing: true)
    #expect(try await h.listens(a, e01) == 0)  // credited earlier, not again
    #expect(try await h.listens(b, e01) == 1)  // heard it too: credited by the flush
    await send(remote, .ended)
    #expect(try await h.listens(b, e01) == 1)
  }

  @Test func adoptingBeforeNinetyPercentStillCreditsAtTheEnd() async throws {
    let h = try await Harness()
    let remote = FakeAudioPlayer()
    await h.engine.switchPlayer(to: remote, kind: .remote)
    await h.engine.adoptRemote(episodeId: e01, listeners: [a], position: 100, playing: true)
    await send(remote, .ended)
    #expect(try await h.listens(a, e01) == 1)
  }
}
