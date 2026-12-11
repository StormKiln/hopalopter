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
    let loads = rig.remote.loads.count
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
}
