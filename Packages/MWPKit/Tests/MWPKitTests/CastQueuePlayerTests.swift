import Foundation
import Testing

@testable import MWPKit

/// `CastAudioPlayer` with a receiver queue: what it loads, and how it reports the receiver
/// moving from one queue item to the next.
@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct CastQueuePlayerTests {
  static func item(_ n: Int) -> AudioQueueItem {
    AudioQueueItem(
      episodeId: "e\(n)", url: URL(string: "https://cdn.example.com/s/e\(n).m4a?k=secret")!,
      title: "Story \(n)", subtitle: "Legends, season 1",
      artworkURL: URL(string: "https://cdn.example.com/art/e\(n).jpg?k=secret"))
  }

  let first = CastQueuePlayerTests.item(1)
  var meta: AudioItemMetadata {
    AudioItemMetadata(
      title: first.title, subtitle: first.subtitle, artworkURL: first.artworkURL, episodeId: "e1",
      upcoming: [Self.item(2), Self.item(3)])
  }

  func make() -> (CastAudioPlayer, FakeRemoteMedia, ManualTicker, EventLog) {
    let remote = FakeRemoteMedia()
    let ticker = ManualTicker()
    return (CastAudioPlayer(remote: remote, ticker: ticker), remote, ticker, EventLog())
  }

  @Test func loadSendsTheStoryThenTheUpcomingOnesAsOneQueue() async throws {
    let (player, remote, _, log) = make()
    try await player.load(first.url, startAt: 42, metadata: meta, onEvent: log.sink)
    #expect(remote.queues == [[first, Self.item(2), Self.item(3)]])
    #expect(remote.loads.count == 1)
    #expect(remote.loads.last?.startAt == 42)
    #expect(remote.loads.last?.autoplay == false)
  }

  @Test func loadWithoutUpcomingIsAQueueOfOne() async throws {
    let (player, remote, _, log) = make()
    let single = AudioItemMetadata(title: "T", subtitle: "S", episodeId: "e1")
    try await player.load(first.url, startAt: 0, metadata: single, onEvent: log.sink)
    #expect(remote.queues.count == 1)
    #expect(remote.queues[0].map(\.episodeId) == ["e1"])
  }

  @Test func theReceiverMovingToTheNextItemIsReportedOnceAndResetsThePlace() async throws {
    let (player, remote, ticker, log) = make()
    try await player.load(first.url, startAt: 0, metadata: meta, onEvent: log.sink)
    player.play()
    remote.report(.playing(850), item: RemoteItem(episodeId: "e1", itemId: 1))
    // The receiver goes on to the second item: a status for it, with no ended status between.
    remote.report(.playing(0), item: RemoteItem(episodeId: "e2", itemId: 2))
    #expect(log.events == [.time(850), .itemChanged(episodeId: "e2", finished: false), .time(0)])
    #expect(player.currentTime == 0)
    #expect(ticker.isRunning)

    // The same status again, and the next ones for that item: nothing more is reported.
    remote.report(.playing(0), item: RemoteItem(episodeId: "e2", itemId: 2))
    remote.report(.playing(3), item: RemoteItem(episodeId: "e2", itemId: 2))
    #expect(log.events.filter { if case .itemChanged = $0 { true } else { false } }.count == 1)
    #expect(player.currentTime == 3)
  }

  @Test func theReceiverGoingBackToAnEarlierItemIsReportedToo() async throws {
    let (player, remote, _, log) = make()
    try await player.load(first.url, startAt: 0, metadata: meta, onEvent: log.sink)
    player.play()
    remote.report(.playing(1), item: RemoteItem(episodeId: "e1", itemId: 1))
    remote.report(.playing(0), item: RemoteItem(episodeId: "e2", itemId: 2))
    remote.report(.playing(0), item: RemoteItem(episodeId: "e1", itemId: 1))  // "previous"
    #expect(
      log.events == [
        .time(1), .itemChanged(episodeId: "e2", finished: false), .time(0),
        .itemChanged(episodeId: "e1", finished: false),
        .time(0),
      ])
  }

  @Test func anItemOutsideTheQueueIsIgnored() async throws {
    let (player, remote, _, log) = make()
    try await player.load(first.url, startAt: 0, metadata: meta, onEvent: log.sink)
    player.play()
    remote.report(.playing(5), item: RemoteItem(episodeId: "other", itemId: 9))
    #expect(log.events.isEmpty)
    #expect(player.currentTime == 0)
  }

  @Test func statusesWithoutItemInformationBelongToTheCurrentItem() async throws {
    let (player, remote, _, log) = make()
    try await player.load(first.url, startAt: 0, metadata: meta, onEvent: log.sink)
    player.play()
    remote.report(.playing(5))
    #expect(log.events == [.time(5)])
  }

  @Test func theEndOfTheLastItemStillEndsThePlayer() async throws {
    let (player, remote, _, log) = make()
    try await player.load(first.url, startAt: 0, metadata: meta, onEvent: log.sink)
    player.play()
    remote.report(.playing(1), item: RemoteItem(episodeId: "e3", itemId: 3))
    remote.report(.ended, item: RemoteItem(episodeId: "e3", itemId: 3))
    #expect(log.events == [.itemChanged(episodeId: "e3", finished: false), .time(1), .ended])
  }

  @Test func adoptingAnotherQueueItemReportsTheChangeThenThePlace() async throws {
    let (player, remote, _, log) = make()
    try await player.load(first.url, startAt: 0, metadata: meta, onEvent: log.sink)
    player.play()
    remote.report(.playing(30), item: RemoteItem(episodeId: "e1", itemId: 1))
    log.events.removeAll()
    player.adopt(.playing(120), item: RemoteItem(episodeId: "e3", itemId: 3))
    #expect(
      log.events == [.itemChanged(episodeId: "e3", finished: true, catchingUp: true), .time(120)])
    #expect(player.currentTime == 120)
    #expect(remote.adoptions.count == 1)
  }

  @Test func adoptingTheCurrentItemReportsNoChange() async throws {
    let (player, _, _, log) = make()
    try await player.load(first.url, startAt: 0, metadata: meta, onEvent: log.sink)
    player.play()
    log.events.removeAll()
    player.adopt(.playing(120), item: RemoteItem(episodeId: "e1", itemId: 1))
    #expect(log.events == [.time(120)])
  }

  @Test func reloadSendsTheCurrentItemThenTheNewUpcomingOnes() async throws {
    let (player, remote, _, log) = make()
    try await player.load(first.url, startAt: 0, metadata: meta, onEvent: log.sink)
    player.play()
    remote.report(.playing(1), item: RemoteItem(episodeId: "e1", itemId: 1))
    remote.report(.playing(0), item: RemoteItem(episodeId: "e2", itemId: 2))
    remote.report(.playing(77), item: RemoteItem(episodeId: "e2", itemId: 2))

    let rekeyed = URL(string: "https://cdn.example.com/s/e2.m4a?k=new")!
    player.reload(url: rekeyed, artworkURL: nil, upcoming: [Self.item(3)])
    let queue = try #require(remote.queues.last)
    #expect(queue.map(\.episodeId) == ["e2", "e3"])
    #expect(queue.first?.url == rekeyed)
    #expect(queue.first?.title == "Story 2")  // the item the receiver is on, not the first load's
    #expect(remote.loads.last?.startAt == 77)
  }

  @Test func anItemWithoutAnEpisodeIdIsFoundByItsURLPath() async throws {
    let (player, remote, _, log) = make()
    try await player.load(first.url, startAt: 0, metadata: meta, onEvent: log.sink)
    player.play()
    remote.report(.playing(1), item: RemoteItem(episodeId: "e1"))
    let oldKey = URL(string: "https://cdn.example.com/s/e2.m4a?k=older")!
    remote.report(.playing(0), item: RemoteItem(episodeId: nil, itemId: 2, url: oldKey))
    #expect(log.events.contains(.itemChanged(episodeId: "e2", finished: false)))
    // A URL that isn't in the queue names no item of ours: no change is reported.
    let changes = log.events.count { if case .itemChanged = $0 { true } else { false } }
    let foreign = URL(string: "https://cdn.example.com/other/x.m4a?k=k")!
    remote.report(.playing(3), item: RemoteItem(episodeId: nil, url: foreign))
    #expect(log.events.count { if case .itemChanged = $0 { true } else { false } } == changes)
  }

  @Test func theChangeSaysFinishedOnlyWhenTheReceiverSaidTheItemFinished() async throws {
    let (player, remote, _, log) = make()
    try await player.load(first.url, startAt: 0, metadata: meta, onEvent: log.sink)
    player.play()
    remote.report(.playing(880), item: RemoteItem(episodeId: "e1"))
    remote.report(.itemFinished, item: RemoteItem(episodeId: "e1"))  // idle FINISHED, queue goes on
    remote.report(.playing(0), item: RemoteItem(episodeId: "e2"))
    // "next" on the speaker: no finished status.
    remote.report(.playing(50), item: RemoteItem(episodeId: "e2"))
    remote.report(.playing(0), item: RemoteItem(episodeId: "e3"))
    let changes = log.events.filter { if case .itemChanged = $0 { true } else { false } }
    #expect(
      changes == [
        .itemChanged(episodeId: "e2", finished: true),
        .itemChanged(episodeId: "e3", finished: false),
      ])
  }

  @Test func aFinishedStatusThatAlreadyNamesTheNextItemCountsForTheOneLeft() async throws {
    let (player, remote, _, log) = make()
    try await player.load(first.url, startAt: 0, metadata: meta, onEvent: log.sink)
    player.play()
    remote.report(.playing(5), item: RemoteItem(episodeId: "e1"))
    remote.report(.itemFinished, item: RemoteItem(episodeId: "e2"))
    #expect(log.events.contains(.itemChanged(episodeId: "e2", finished: true)))
    // It doesn't carry over to the item that was just entered.
    remote.report(.playing(0), item: RemoteItem(episodeId: "e3"))
    #expect(log.events.last != .itemChanged(episodeId: "e3", finished: true))
    #expect(log.events.contains(.itemChanged(episodeId: "e3", finished: false)))
  }

  @Test func whileTheSDKIsOnAnotherItemItsPositionIsNotOurs() async throws {
    let (player, remote, ticker, log) = make()
    try await player.load(first.url, startAt: 0, metadata: meta, onEvent: log.sink)
    player.play()
    remote.report(.playing(840), item: RemoteItem(episodeId: "e1"))
    log.events.removeAll()

    // The SDK has moved to item 2 (position near 0), the status for it hasn't reached us.
    remote.isPlaying = true
    remote.position = 1
    remote.currentItemAhead = RemoteItem(episodeId: "e2")
    ticker.tick()
    #expect(log.events.isEmpty)
    #expect(player.currentTime == 840)

    remote.report(.playing(1), item: RemoteItem(episodeId: "e2"))
    #expect(log.events == [.itemChanged(episodeId: "e2", finished: false), .time(1)])
    remote.position = 2
    ticker.tick()
    #expect(log.events.last == .time(2))
  }

  @Test func updatingTheUpcomingItemsReloadsTheQueueAtTheCurrentPlace() async throws {
    let (player, remote, _, log) = make()
    try await player.load(first.url, startAt: 0, metadata: meta, onEvent: log.sink)
    player.play()
    remote.report(.playing(300), item: RemoteItem(episodeId: "e1"))
    var paused = Self.item(2)
    paused.autoplay = false
    player.updateUpcoming([paused], after: "e1")
    let queue = try #require(remote.queues.last)
    #expect(queue.map(\.episodeId) == ["e1", "e2"])
    #expect(queue.map(\.autoplay) == [true, false])
    #expect(remote.loads.last?.startAt == 300)
    #expect(remote.loads.last?.autoplay == true)  // it was playing
  }

  @Test func updatingTheUpcomingItemsAfterTheReceiverMovedOnDoesNothing() async throws {
    let (player, remote, _, log) = make()
    try await player.load(first.url, startAt: 0, metadata: meta, onEvent: log.sink)
    player.play()
    remote.report(.playing(300), item: RemoteItem(episodeId: "e1"))
    remote.report(.playing(0), item: RemoteItem(episodeId: "e2"))
    player.updateUpcoming([Self.item(3)], after: "e1")  // computed for the story it was on
    #expect(remote.queues.count == 1)
    var paused = Self.item(3)
    paused.autoplay = false
    player.updateUpcoming([paused], after: "e2")
    #expect(remote.queues.last?.map(\.episodeId) == ["e2", "e3"])
    #expect(remote.queues.last?.map(\.autoplay) == [true, false])
  }

  /// Every reload is a moment where the speaker re-buffers and its statuses are dropped, so an
  /// update that changes nothing (e.g. the timer turning itself off after the queue it stopped
  /// was replaced) sends nothing.
  @Test func anUpdateThatChangesNothingSendsNothing() async throws {
    let (player, remote, _, log) = make()
    try await player.load(first.url, startAt: 0, metadata: meta, onEvent: log.sink)
    player.play()
    player.updateUpcoming([Self.item(2), Self.item(3)], after: "e1")
    #expect(remote.loads.count == 1)
    remote.report(.playing(0), item: RemoteItem(episodeId: "e2"))
    player.updateUpcoming([Self.item(3)], after: "e2")  // what follows e2 in the queue loaded
    #expect(remote.loads.count == 1)
  }

  @Test func anUpdateWhilePausedReloadsPaused() async throws {
    let (player, remote, _, log) = make()
    try await player.load(first.url, startAt: 0, metadata: meta, onEvent: log.sink)
    player.play()
    remote.report(.playing(300), item: RemoteItem(episodeId: "e1"))
    player.pause()
    player.updateUpcoming([Self.item(2)], after: "e1")
    #expect(remote.loads.last?.autoplay == false)
  }

  @Test func theLoadsNonceComesBackToTellOurQueueFromAnother() async throws {
    let (player, remote, _, log) = make()
    #expect(!player.owns(RemoteItem(episodeId: "e1", nonce: "x")))  // nothing loaded yet
    try await player.load(first.url, startAt: 0, metadata: meta, onEvent: log.sink)
    let nonce = try #require(remote.nonces.last)
    #expect(player.owns(RemoteItem(episodeId: "e1", nonce: nonce)))
    #expect(!player.owns(RemoteItem(episodeId: "e1", nonce: "someone else's")))
    #expect(!player.owns(RemoteItem(episodeId: "e1", nonce: nil)))
    #expect(!player.owns(nil))
    // Each load has its own.
    try await player.load(first.url, startAt: 0, metadata: meta, onEvent: log.sink)
    #expect(remote.nonces.count == 2)
    #expect(Set(remote.nonces).count == 2)
  }

  @Test func afterAdoptingEveryMoveCountsAsFinishedUntilALiveStatusConfirmsTheItem() async throws {
    let (player, remote, _, log) = make()
    try await player.load(first.url, startAt: 0, metadata: meta, onEvent: log.sink)
    player.play()
    // A cached status from before the app was suspended: the receiver was on e2.
    player.adopt(.playing(10), item: RemoteItem(episodeId: "e2"))
    // The first live status shows it has gone on again: e2 played through too.
    remote.report(.playing(0), item: RemoteItem(episodeId: "e3"))
    let changes = log.events.filter { if case .itemChanged = $0 { true } else { false } }
    #expect(
      changes == [
        .itemChanged(episodeId: "e2", finished: true, catchingUp: true),
        .itemChanged(episodeId: "e3", finished: true, catchingUp: true),
      ])
  }

  @Test func onceALiveStatusConfirmsTheAdoptedItemMovesAreJudgedOnTheirOwn() async throws {
    let (player, remote, _, log) = make()
    try await player.load(first.url, startAt: 0, metadata: meta, onEvent: log.sink)
    player.play()
    player.adopt(.playing(10), item: RemoteItem(episodeId: "e2"))
    remote.report(.playing(12), item: RemoteItem(episodeId: "e2"))  // confirmed
    remote.report(.playing(0), item: RemoteItem(episodeId: "e3"))  // e.g. "next" on the speaker
    #expect(log.events.last != nil)
    #expect(log.events.contains(.itemChanged(episodeId: "e3", finished: false)))
  }
}
