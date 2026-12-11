import Foundation
import MWPCore
import Testing

@testable import MWPKit

/// Play context: the engine is given a list of stories (ordered, or shuffled once by it) and
/// Next, Previous, auto-advance, the sleep timer and the lock screen follow it, ending at the
/// last story instead of carrying on through the library. Library order is
/// e01, e02, s2e01, t01; the lists below deliberately differ from it.
@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct PlaybackListTests {
  let e01 = "legends-s1-e01"  // 900 s
  let e02 = "legends-s1-e02"  // 840.5 s
  let s2e01 = "legends-s2-e01"  // 600 s
  let t01 = "tales-s1-e01"  // 300 s, the library's last story
  let ghost = "left-the-catalog"

  func start(_ h: Harness, _ ids: [String], shuffled: Bool = false, listeners: [String] = [a])
    async
  {
    await h.engine.play(list: ids, shuffled: shuffled, listeners: listeners)
  }

  // MARK: Following the list

  @Test func playsTheListInOrderFromZeroThenStopsAfterTheLastStory() async throws {
    let h = try await Harness()
    // Saved places don't matter after the first story: the rest of the list plays from 0:00.
    for id in [e01, e02] { try await h.seed(a, id, 300) }
    await start(h, [s2e01, e01, e02])
    #expect(h.engine.current?.id == s2e01)
    #expect(h.player.loads.last?.startAt == 0)
    #expect(h.engine.isPlaying)
    #expect(try await h.saved(a, s2e01) == nil)

    await h.send(.time(500), .ended)
    #expect(h.engine.current?.id == e01)
    #expect(h.player.loads.last?.startAt == 0)
    #expect(h.player.loads.last?.url == audioCDN.url(for: "legends/s1/e01.m4a"))
    #expect(try await h.saved(a, e01) == 0)

    await h.send(.time(800), .ended)
    #expect(h.engine.current?.id == e02)
    #expect(h.player.loads.last?.startAt == 0)
    #expect(h.engine.isPlaying)

    // The last story of the list ends: nothing else starts (library order would go on to s2e01).
    await h.send(.time(840), .ended)
    #expect(h.player.loads.count == 3)
    #expect(h.engine.current?.id == e02)
    #expect(!h.engine.isPlaying)
    #expect(!h.engine.isLoaded)
    #expect(h.engine.lastError == nil)
    for id in [s2e01, e01, e02] { #expect(try await h.listens(a, id) == 1) }
    #expect(try await h.listens(a, t01) == 0)
  }

  /// The first story is chosen like a story picked in the library: it resumes.
  @Test func aHalfHeardFirstStoryResumesWhereItWasLeft() async throws {
    let h = try await Harness()
    try await h.seed(a, s2e01, 300)
    try await h.seed(a, e01, 200)
    await start(h, [s2e01, e01, e02])
    #expect(h.engine.current?.id == s2e01)
    #expect(h.player.loads.last?.startAt == 300)
    #expect(h.engine.position == 300)
    #expect(try await h.saved(a, s2e01) == 300)  // not flushed back to 0:00

    // The next story still starts at 0:00, over its saved place.
    await h.engine.next()
    #expect(h.player.loads.last?.startAt == 0)
    #expect(try await h.saved(a, e01) == 0)
  }

  @Test func aFirstStoryHeardToItsEndStartsFromZeroAndTheEarliestListenerWins() async throws {
    let h = try await Harness()
    try await h.seed(a, s2e01, 598)  // within the finished threshold of its 600 s
    await start(h, [s2e01, e01])
    #expect(h.player.loads.last?.startAt == 0)

    let other = try await Harness()
    try await other.seed(a, s2e01, 400)
    try await other.seed(b, s2e01, 150)
    await start(other, [s2e01, e01], listeners: [a, b])
    #expect(other.player.loads.last?.startAt == 150)
  }

  @Test func nextOnTheLastItemStartsNothingAndShowsNoError() async throws {
    let h = try await Harness()
    await start(h, [s2e01, e01])
    #expect(h.engine.hasNext)
    await h.engine.next()
    #expect(h.engine.current?.id == e01)
    #expect(!h.engine.hasNext)  // e02 follows e01 in the library, but not in the list
    let loads = h.player.loads.count
    let errors = h.engine.errorCount
    await h.engine.next()
    #expect(h.engine.current?.id == e01)
    #expect(h.player.loads.count == loads)
    #expect(h.engine.lastError == nil)
    #expect(h.engine.errorCount == errors)
    #expect(h.engine.isPlaying)
  }

  @Test func nextFollowsTheListAndStartsAtZeroOverwritingTheSavedPlace() async throws {
    let h = try await Harness()
    try await h.seed(a, e01, 300)
    await start(h, [s2e01, e01, e02])
    await h.send(.time(100))
    await h.engine.next()
    #expect(h.engine.current?.id == e01)
    #expect(h.player.loads.last?.startAt == 0)
    #expect(try await h.saved(a, e01) == 0)
    // Left at 100 s of 600: no listen for the story skipped past.
    #expect(try await h.listens(a, s2e01) == 0)
  }

  @Test func previousWithinFiveSecondsPlaysThePreviousListItemAtFirstItemRestarts() async throws {
    let h = try await Harness()
    await start(h, [s2e01, e01, e02])
    await h.engine.next()
    await h.engine.next()
    #expect(h.engine.current?.id == e02)

    await h.send(.time(3))
    await h.engine.previous()
    #expect(h.engine.current?.id == e01)  // the previous list item, not e01's library neighbour
    #expect(h.player.loads.last?.startAt == 0)
    await h.engine.previous()
    #expect(h.engine.current?.id == s2e01)

    // First item: restarts instead of leaving the list.
    let loads = h.player.loads.count
    h.player.currentTime = 2
    await h.engine.previous()
    #expect(h.engine.current?.id == s2e01)
    #expect(h.player.loads.count == loads)
    #expect(h.player.seeks.last == 0)
    #expect(h.engine.lastError == nil)
  }

  @Test func previousPastFiveSecondsRestartsTheCurrentStory() async throws {
    let h = try await Harness()
    await start(h, [s2e01, e01])
    await h.engine.next()
    await h.send(.time(60))
    await h.engine.previous()
    #expect(h.engine.current?.id == e01)
    #expect(h.player.seeks.last == 0)
  }

  @Test func previousAfterTheListEndedReplaysTheLastStoryAndStaysInTheList() async throws {
    let h = try await Harness()
    await start(h, [e02, s2e01])
    await h.send(.ended)  // e02 -> s2e01
    await h.send(.ended)  // list over
    #expect(!h.engine.isLoaded)
    await h.engine.previous()
    #expect(h.engine.current?.id == s2e01)
    #expect(h.engine.isPlaying)
    await h.send(.time(2))
    await h.engine.previous()
    #expect(h.engine.current?.id == e02)  // still the list, not library order
  }

  @Test func shuffleOrderIsKeptForTheRunSoPreviousRetracesIt() async throws {
    let source = [e01, e02, s2e01, t01]
    let seed = try #require(
      (1...50 as ClosedRange<UInt64>).first { seed in
        var g = SeededGenerator(seed: seed)
        return source.shuffled(using: &g) != source
      })
    var g = SeededGenerator(seed: seed)
    let expected = source.shuffled(using: &g)

    let h = try await Harness(random: SeededGenerator(seed: seed))
    await start(h, source, shuffled: true)
    #expect(h.engine.playList?.ids == expected)
    #expect(h.engine.playList?.isShuffled == true)
    var played = [try #require(h.engine.current?.id)]
    for _ in 1..<source.count {
      await h.engine.next()
      played.append(try #require(h.engine.current?.id))
    }
    #expect(played == expected)
    for expectedId in expected.dropLast().reversed() {
      h.player.currentTime = 1
      await h.engine.previous()
      #expect(h.engine.current?.id == expectedId)
    }
    #expect(h.engine.playList?.ids == expected)  // never reshuffled
  }

  @Test func theSameSeedGivesTheSameShuffleAndOrderedListsAreNotShuffled() async throws {
    let source = [e01, e02, s2e01, t01]
    let one = try await Harness(random: SeededGenerator(seed: 11))
    let two = try await Harness(random: SeededGenerator(seed: 11))
    await start(one, source, shuffled: true)
    await start(two, source, shuffled: true)
    #expect(one.engine.playList?.ids == two.engine.playList?.ids)
    #expect(one.engine.current?.id == two.engine.current?.id)

    let ordered = try await Harness(random: SeededGenerator(seed: 11))
    await start(ordered, source)
    #expect(ordered.engine.playList?.ids == source)
    #expect(ordered.engine.playList?.isShuffled == false)
    #expect(ordered.engine.current?.id == e01)
  }

  // MARK: Leaving the list

  @Test func aStoryOutsideTheListClearsItAndLibraryOrderResumes() async throws {
    let h = try await Harness()
    await start(h, [e02, s2e01])
    #expect(h.engine.playList != nil)
    await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)  // not in the list
    #expect(h.engine.playList == nil)
    await h.send(.ended)
    #expect(h.engine.current?.id == e02)  // e01's library neighbour
    await h.send(.ended)
    #expect(h.engine.current?.id == s2e01)
    await h.send(.ended)
    #expect(h.engine.current?.id == t01)  // library order carries on, past the old list
  }

  @Test func aStoryInTheListKeepsTheListAndContinuesFromThere() async throws {
    let h = try await Harness()
    await start(h, [s2e01, e01, e02])
    await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    #expect(h.engine.playList?.ids == [s2e01, e01, e02])
    await h.send(.ended)
    #expect(h.engine.current?.id == e02)
    await h.send(.ended)
    #expect(!h.engine.isLoaded)
    #expect(h.player.loads.count == 3)
  }

  @Test func stopAndUnloadClearTheList() async throws {
    let h = try await Harness()
    await start(h, [s2e01, e01])
    await h.engine.stop()
    #expect(h.engine.playList == nil)
    #expect(!h.engine.hasNext)

    await start(h, [s2e01, e01])
    await h.engine.unload()
    #expect(h.engine.playList == nil)
  }

  @Test func aNewListReplacesTheOldOne() async throws {
    let h = try await Harness()
    await start(h, [s2e01, e01])
    await start(h, [t01, e02])
    #expect(h.engine.playList?.ids == [t01, e02])
    #expect(h.engine.current?.id == t01)
    await h.send(.ended)
    #expect(h.engine.current?.id == e02)
  }

  @Test func anEmptyOrUnknownListStartsNothingAndLeavesThePlayingStoryAlone() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    await start(h, [])
    #expect(h.engine.lastError == PlaybackEngine.noStoriesMessage)
    await start(h, [ghost])
    #expect(h.engine.current?.id == e01)
    #expect(h.engine.playList == nil)
    #expect(h.player.loads.count == 1)
    #expect(h.engine.isPlaying)
    await start(h, [e02], listeners: [])
    #expect(h.engine.lastError == PlaybackEngine.noListenersMessage)
    #expect(h.engine.current?.id == e01)
  }

  // MARK: What changes nothing

  @Test func listenCreditSavedPlacesAndOpsMatchPlayingTheSameStoriesFromTheLibrary() async throws {
    let list = try await Harness()
    await start(list, [e01, e02], listeners: [a, b])
    await list.send(.time(100), .time(850))  // past 90% of e01: the listen is credited
    #expect(try await list.listens(a, e01) == 1)
    await list.send(.ended)
    await list.send(.time(30))
    #expect(try await list.saved(a, e02) == 30)
    #expect(try await list.saved(b, e02) == 30)

    let library = try await Harness()
    await library.engine.play(episodeId: e01, listeners: [a, b], reason: .startOver)
    await library.send(.time(100), .time(850))
    await library.send(.ended)
    await library.send(.time(30))
    let listOps = try await list.outbox.pending(limit: .max).map(\.op)
    let libraryOps = try await library.outbox.pending(limit: .max).map(\.op)
    #expect(!listOps.isEmpty)
    #expect(listOps.count == libraryOps.count)
  }

  // MARK: Stories that left the catalog

  @Test func aStoryThatLeftTheCatalogIsSkippedGoingForwardAndBack() async throws {
    let h = try await Harness()
    await start(h, [e01, ghost, e02, ghost, s2e01])
    #expect(h.engine.current?.id == e01)
    await h.send(.ended)
    #expect(h.engine.current?.id == e02)
    await h.engine.next()
    #expect(h.engine.current?.id == s2e01)
    h.player.currentTime = 1
    await h.engine.previous()
    #expect(h.engine.current?.id == e02)
    h.player.currentTime = 1
    await h.engine.previous()
    #expect(h.engine.current?.id == e01)
  }

  @Test func aListThatStartsWithAMissingStoryStartsAtTheFirstOneThatExists() async throws {
    let h = try await Harness()
    await start(h, [ghost, s2e01, e01])
    #expect(h.engine.current?.id == s2e01)
    #expect(h.engine.playList?.ids == [s2e01, e01])
    #expect(h.engine.lastError == nil)
  }

  @Test func theListEndsWhenOnlyMissingStoriesAreLeft() async throws {
    let h = try await Harness()
    await start(h, [e01, ghost])
    #expect(!h.engine.hasNext)
    await h.send(.ended)
    #expect(h.player.loads.count == 1)
    #expect(!h.engine.isLoaded)
  }

  // MARK: Offline

  @Test func offlineAutoAdvanceSkipsStoriesThatAreNotDownloaded() async throws {
    let network = Network(online: true)
    let local = URL(fileURLWithPath: "/tmp/x.m4a")
    let h = try await Harness(
      files: FakeFiles(files: [s2e01: local, t01: local]), isOnline: { network.online })
    await start(h, [s2e01, e01, e02, t01])
    network.online = false
    await h.send(.ended)
    #expect(h.engine.current?.id == t01)  // e01 and e02 can't play offline
    #expect(h.player.loads.last?.url == local)
    #expect(h.engine.lastError == nil)
  }

  @Test func offlineANextThatHasNothingDownloadedAfterItSaysSo() async throws {
    let network = Network(online: true)
    let local = URL(fileURLWithPath: "/tmp/x.m4a")
    let h = try await Harness(
      files: FakeFiles(files: [s2e01: local]), isOnline: { network.online })
    await start(h, [s2e01, e01, e02])
    network.online = false
    await h.engine.next()
    #expect(h.engine.current?.id == s2e01)
    #expect(h.engine.lastError == PlaybackEngine.notDownloadedMessage)
    #expect(h.engine.isPlaying)
  }

  @Test func offlineTheListEndsQuietlyWhenNothingAfterTheStoryIsDownloaded() async throws {
    let network = Network(online: true)
    let local = URL(fileURLWithPath: "/tmp/x.m4a")
    let h = try await Harness(
      files: FakeFiles(files: [s2e01: local]), isOnline: { network.online })
    await start(h, [s2e01, e01, e02])
    network.online = false
    await h.send(.ended)
    #expect(h.player.loads.count == 1)
    #expect(!h.engine.isLoaded)
    #expect(h.engine.lastError == nil)
    #expect(try await h.listens(a, s2e01) == 1)
  }

  @Test func offlineStartingAListBeginsAtTheFirstDownloadedStory() async throws {
    let local = URL(fileURLWithPath: "/tmp/x.m4a")
    let h = try await Harness(files: FakeFiles(files: [e02: local]), isOnline: { false })
    await start(h, [s2e01, e01, e02])
    #expect(h.engine.current?.id == e02)
    #expect(h.engine.playList?.ids == [s2e01, e01, e02])
    #expect(h.engine.lastError == nil)
  }

  @Test func offlineAListWithNothingDownloadedDoesNotStart() async throws {
    let h = try await Harness(isOnline: { false })
    await start(h, [s2e01, e01])
    #expect(h.engine.current == nil)
    #expect(h.engine.playList == nil)
    #expect(h.engine.lastError == PlaybackEngine.notDownloadedMessage)
  }

  @Test func offlinePreviousSkipsUndownloadedAndAtTheEdgeRestarts() async throws {
    let network = Network(online: true)
    let local = URL(fileURLWithPath: "/tmp/x.m4a")
    let h = try await Harness(
      files: FakeFiles(files: [s2e01: local, t01: local]), isOnline: { network.online })
    await start(h, [s2e01, e01, e02, t01])
    network.online = true
    await h.engine.next()
    await h.engine.next()
    await h.engine.next()
    #expect(h.engine.current?.id == t01)
    network.online = false
    h.player.currentTime = 1
    await h.engine.previous()
    #expect(h.engine.current?.id == s2e01)  // e02 and e01 aren't downloaded
    let loads = h.player.loads.count
    h.player.currentTime = 1
    await h.engine.previous()
    #expect(h.player.loads.count == loads)
    #expect(h.player.seeks.last == 0)
  }

  // MARK: Sleep timer

  @Test func storiesTimerCountsAndStopsTheListWhereTheCountReaches() async throws {
    let h = try await Harness()
    await start(h, [s2e01, e01, e02, t01])
    h.engine.sleepTimer.set(.stories(2))
    await h.send(.ended)
    #expect(h.engine.current?.id == e01)
    #expect(h.engine.sleepTimer.storiesStarted == 2)
    await h.send(.ended)
    #expect(h.engine.current?.id == e01)  // the story that ended stays current
    #expect(!h.engine.isPlaying)
    #expect(h.player.loads.count == 2)  // e02 never loaded
    #expect(h.engine.sleepTimer.mode == .off)
    #expect(try await h.listens(a, s2e01) == 1)
    #expect(try await h.listens(a, e01) == 1)
  }

  @Test func endOfStoryStopsAListLikeTheLibrary() async throws {
    let h = try await Harness()
    await start(h, [s2e01, e01])
    h.engine.sleepTimer.set(.endOfStory)
    await h.send(.ended)
    #expect(h.player.loads.count == 1)
    #expect(!h.engine.isPlaying)
    #expect(h.engine.sleepTimer.mode == .off)
  }

  @Test func aStoriesRunLongerThanTheListStopsAtTheListsEndAndTurnsOff() async throws {
    let h = try await Harness()
    await start(h, [s2e01, e01])
    h.engine.sleepTimer.set(.stories(5))
    await h.send(.ended)
    await h.send(.ended)
    #expect(h.player.loads.count == 2)
    #expect(!h.engine.isLoaded)
    #expect(h.engine.sleepTimer.mode == .off)
  }

  @Test func previousInAListNeverAddsAStoryToTheRun() async throws {
    let h = try await Harness()
    await start(h, [s2e01, e01, e02])
    h.engine.sleepTimer.set(.stories(3))
    await h.engine.next()
    #expect(h.engine.sleepTimer.storiesStarted == 2)
    h.player.currentTime = 1
    await h.engine.previous()
    #expect(h.engine.current?.id == s2e01)
    #expect(h.engine.sleepTimer.storiesStarted == 2)
    // Going forward again is a story starting, as in library order.
    await h.engine.next()
    #expect(h.engine.sleepTimer.storiesStarted == 3)
  }

  @Test func theBedtimeFadeAppliesOnTheLastStoryOfTheList() async throws {
    let h = try await Harness()
    await start(h, [e02, s2e01])  // library order would carry on after s2e01
    h.engine.sleepTimer.set(.stories(9))
    await h.engine.flush()
    await h.send(.time(100))
    #expect(h.player.volumes.isEmpty)  // not the last story of the list
    await h.engine.next()
    #expect(h.engine.current?.id == s2e01)
    await h.send(.time(595))  // inside the last minute
    #expect(h.player.volumes.contains { $0 < 1 })
  }

  @Test func theFadeDoesNotApplyBeforeTheLastListStoryEvenAtTheLibrarysEnd() async throws {
    let h = try await Harness()
    await start(h, [t01, e01])  // t01 is the library's last story, but not the list's
    h.engine.sleepTimer.set(.stories(9))
    await h.engine.flush()
    await h.send(.time(295))
    #expect(h.player.volumes.isEmpty)
  }

  // MARK: Lock screen

  @Test func lockScreenNextAndPreviousFollowTheList() async throws {
    let rig = try await NowPlayingControllerTests.Rig()
    await rig.h.engine.play(list: [s2e01, e01], shuffled: false, listeners: [a])
    rig.controller.refresh()
    #expect(rig.commands.enabled[.nextTrack] == true)
    #expect(rig.commands.fire(.nextTrack) == .success)
    await settle()
    #expect(rig.h.engine.current?.id == e01)
    rig.controller.refresh()
    // e01 is the list's last story (e02 follows in the library): Next is no longer offered.
    #expect(rig.commands.enabled[.nextTrack] == false)
    #expect(rig.commands.fire(.nextTrack) == .noSuchContent)
    #expect(rig.commands.enabled[.previousTrack] == true)
  }
}
