import Foundation
import Testing

@testable import MWPKit

@MainActor final class FakeRemoteMedia: RemoteMediaControlling {
  struct Load: Equatable {
    var url: URL
    var contentType: String
    var title: String
    var subtitle: String
    var artworkURL: URL?
    var startAt: Double
    var autoplay: Bool
    var itemToken: Int
  }

  /// Every queue load, whole (the first item is the one to play).
  private(set) var queues: [[AudioQueueItem]] = []
  private(set) var loads: [Load] = []
  private(set) var playCount = 0
  private(set) var pauseCount = 0
  private(set) var seeks: [Double] = []
  var position: Double = 0
  var isPlaying = false
  /// The SDK's cached status for the queue, as its client holds it: what the last pushed status
  /// said (`report`), or what the receiver has done since without the app being told (`cache`).
  /// Nothing while a load is in flight, or before the first status.
  private var cached: (status: RemoteStatus, item: RemoteItem?)?
  private var loading = false
  /// The item the SDK is on ahead of the statuses delivered (it moves before they arrive).
  var currentItemAhead: RemoteItem?
  /// As the bridge: only a status of our own queue (its item carries the nonce of the latest
  /// load) is the SDK's current one for it; another sender's, or an item with none, is not.
  private var cachedIsOurs: Bool {
    guard !loading, let nonce = nonces.last, let item = currentItemAhead ?? cached?.item else {
      return false
    }
    return item.nonce == nonce
  }
  /// An item of the latest load's queue, as the receiver reports it.
  func ours(_ episodeId: String? = nil, itemId: Int? = nil) -> RemoteItem {
    RemoteItem(episodeId: episodeId, itemId: itemId, nonce: nonces.last)
  }
  var liveStatus: RemoteStatus? { cachedIsOurs ? cached?.status : nil }
  var currentItem: RemoteItem? { cachedIsOurs ? (currentItemAhead ?? cached?.item) : nil }
  /// What the client holds as a `ReceiverMedia`, as a resume's snapshot would be taken from it
  /// (the bridge's `receiverMedia()`, which reads the raw status: whoever's it is); nil status on
  /// a fresh client. `hasNoMedia`: the receiver is idle with nothing loaded.
  var snapshot: ReceiverMedia {
    ReceiverMedia(
      url: nil, status: cached?.status, item: currentItemAhead ?? cached?.item,
      hasNoMedia: receiverHasNoMedia)
  }
  /// The receiver reports itself idle with no media (our application, nothing loaded).
  var receiverHasNoMedia = false
  private(set) var statusRequests = 0
  /// A request for the status is answered by pushing the cached one, as the SDK does (later,
  /// never from inside the call); off: the answer never comes.
  var answersStatusRequests = true
  func requestStatus() {
    statusRequests += 1
    guard answersStatusRequests, cached != nil, !loading, cachedIsOurs else { return }
    // The receiver's answer, as it is when it arrives (statuses pushed meanwhile are newer).
    Task { @MainActor [weak self] in
      guard let self, cachedIsOurs, let cached else { return }
      onStatus?(max(loads.last?.itemToken ?? 0, adoptions.last ?? 0), cached.status, cached.item)
    }
  }
  /// The receiver did something the app was not told about (the SDK's client holds it; no status
  /// was pushed): its answer to a request, or a snapshot taken now, has it.
  func cache(_ status: RemoteStatus, item: RemoteItem? = nil) {
    cached = (status, item ?? cached?.item)
  }
  /// The client is new and has no status yet (a session resumed).
  func forgetStatus() { cached = nil }
  var onStatus: (@MainActor (Int, RemoteStatus, RemoteItem?) -> Void)?

  private(set) var nonces: [String] = []

  func loadQueue(
    items: [AudioQueueItem], startAt: Double, autoplay: Bool, itemToken: Int, nonce: String
  ) {
    loading = true
    cached = nil
    nonces.append(nonce)
    queues.append(items)
    guard let first = items.first else { return }
    loads.append(
      Load(
        url: first.url, contentType: CastAudioPlayer.contentType(for: first.url),
        title: first.title, subtitle: first.subtitle, artworkURL: first.artworkURL,
        startAt: startAt, autoplay: autoplay, itemToken: itemToken))
  }
  func play() {
    playCount += 1
    isPlaying = true
  }
  func pause() {
    pauseCount += 1
    isPlaying = false
  }
  func seek(to seconds: Double) { seeks.append(seconds) }
  private(set) var adoptions: [Int] = []
  func adoptCurrentMedia(itemToken: Int) {
    adoptions.append(itemToken)
    loading = false
  }

  /// A status for the latest load or adoption (the bridge passes back its token), for the
  /// queue item `item` when given.
  func report(_ status: RemoteStatus, item: RemoteItem? = nil) {
    loading = false
    cached = (status, item ?? cached?.item)
    onStatus?(max(loads.last?.itemToken ?? 0, adoptions.last ?? 0), status, item)
  }
  /// A status that belongs to an earlier load.
  func report(_ status: RemoteStatus, token: Int) {
    loading = false
    onStatus?(token, status, nil)
  }
}

@MainActor final class ManualTicker: PollTicker {
  private(set) var isRunning = false
  private(set) var startCount = 0
  /// The interval of the latest start.
  private(set) var interval: Duration?
  private var handler: (@MainActor () -> Void)?
  func start(every interval: Duration, _ fire: @escaping @MainActor () -> Void) {
    guard !isRunning else { return }
    isRunning = true
    startCount += 1
    self.interval = interval
    handler = fire
  }
  func stop() {
    isRunning = false
    handler = nil
  }
  func tick() { handler?() }
}

@MainActor final class EventLog {
  var events: [AudioPlayerEvent] = []
  var sink: AudioEventSink {
    { [self] event in
      events.append(event)
      return Task {}
    }
  }
}

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct CastAudioPlayerTests {
  let m4a = URL(string: "https://cdn.example.com/legends/s1/e01.m4a?k=secret")!
  let mp3 = URL(string: "https://cdn.example.com/legends/s1/e01.mp3?k=secret")!
  let art = URL(string: "https://cdn.example.com/art/legends.jpg?k=secret")!
  let meta = AudioItemMetadata(title: "Pumpkin", subtitle: "Legends, season 1", artworkURL: nil)

  @MainActor final class Uptime { var t: TimeInterval = 100 }

  func make(uptime: Uptime = Uptime()) -> (CastAudioPlayer, FakeRemoteMedia, ManualTicker, EventLog)
  {
    let remote = FakeRemoteMedia()
    let ticker = ManualTicker()
    let player = CastAudioPlayer(remote: remote, ticker: ticker, now: { uptime.t })
    return (player, remote, ticker, EventLog())
  }

  @Test func anUnconfirmedCommandStopsMaskingStatusesAfterFiveSeconds() async throws {
    let uptime = Uptime()
    let (player, remote, _, log) = make(uptime: uptime)
    try await player.load(m4a, startAt: 0, metadata: meta, onEvent: log.sink)
    player.play()  // the receiver never confirms it
    remote.report(.paused(0))
    #expect(log.events.isEmpty)  // still from before the play
    uptime.t += 6
    remote.report(.paused(0))  // now someone paused it on the speaker
    #expect(log.events == [.playState(false)])
  }

  @Test func aPolledPositionConfirmsPlay() async throws {
    let (player, remote, ticker, log) = make()
    try await player.load(m4a, startAt: 0, metadata: meta, onEvent: log.sink)
    player.play()
    remote.report(.playing(5))
    player.pause()
    remote.report(.paused(5))
    player.play()
    remote.isPlaying = true
    remote.position = 6
    ticker.tick()  // playing: the play arrived, though no status said so
    remote.report(.paused(7))  // the speaker's own pause
    #expect(log.events == [.time(5), .time(6), .playState(false)])
  }

  /// Battery (#116): the engine slows the receiver poll in the background; a running poll
  /// takes the new interval at once, a stopped one when it next starts.
  @Test func theTickIntervalSetsThePollInterval() async throws {
    let (player, _, ticker, log) = make()
    try await player.load(m4a, startAt: 0, metadata: meta, onEvent: log.sink)
    player.play()
    #expect(ticker.interval == .seconds(1))
    player.tickInterval = 5
    #expect(ticker.isRunning)
    #expect(ticker.interval == .seconds(5))
    player.pause()
    player.tickInterval = 1
    #expect(!ticker.isRunning)  // a paused player doesn't start polling
    player.play()
    #expect(ticker.interval == .seconds(1))
  }

  @Test func loadSendsContentTypeMetadataAndStartPositionPaused() async throws {
    let (player, remote, _, log) = make()
    let withArt = AudioItemMetadata(
      title: "Pumpkin", subtitle: "Legends, season 1", artworkURL: art)
    try await player.load(m4a, startAt: 42, metadata: withArt, onEvent: log.sink)
    #expect(
      remote.loads == [
        .init(
          url: m4a, contentType: "audio/mp4", title: "Pumpkin", subtitle: "Legends, season 1",
          artworkURL: art, startAt: 42, autoplay: false, itemToken: 1)
      ])
    try await player.load(mp3, startAt: 0, metadata: nil, onEvent: log.sink)
    #expect(remote.loads.last?.contentType == "audio/mpeg")
    #expect(remote.loads.last?.title == "")
  }

  @Test func playAndPauseDriveTheRemoteAndTheTicker() async throws {
    let (player, remote, ticker, log) = make()
    try await player.load(m4a, startAt: 0, metadata: meta, onEvent: log.sink)
    #expect(!ticker.isRunning)
    player.play()
    #expect(remote.playCount == 1)
    #expect(ticker.isRunning)
    player.pause()
    #expect(remote.pauseCount == 1)
    #expect(!ticker.isRunning)
  }

  @Test func tickReportsRemotePositionAsTime() async throws {
    let (player, remote, ticker, log) = make()
    try await player.load(m4a, startAt: 0, metadata: meta, onEvent: log.sink)
    player.play()
    remote.report(.playing(11))
    remote.position = 12
    ticker.tick()
    remote.position = 13
    ticker.tick()
    #expect(log.events == [.time(11), .time(12), .time(13)])
    #expect(player.currentTime == 13)
  }

  @Test func statusesMapToEvents() async throws {
    let (player, remote, ticker, log) = make()
    try await player.load(m4a, startAt: 0, metadata: meta, onEvent: log.sink)
    player.play()
    remote.report(.playing(5))
    remote.report(.buffering)
    remote.report(.buffering)  // debounced
    remote.report(.playing(6))
    remote.report(.buffering)  // a new stall after recovering is reported again
    remote.report(.failed("boom"))
    #expect(
      log.events == [.time(5), .stalled, .time(6), .stalled, .failed("boom")])
    #expect(!ticker.isRunning)
  }

  @Test func endedIsReportedOnceAndStopsPolling() async throws {
    let (player, remote, ticker, log) = make()
    try await player.load(m4a, startAt: 0, metadata: meta, onEvent: log.sink)
    player.play()
    remote.report(.playing(100))
    remote.report(.ended)
    remote.report(.ended)
    #expect(log.events == [.time(100), .ended])
    #expect(!ticker.isRunning)
    ticker.tick()
    #expect(log.events.count == 2)
  }

  @Test func afterEndedPlayingAndFailedAreIgnoredUntilTheNextLoad() async throws {
    let (player, remote, ticker, log) = make()
    try await player.load(m4a, startAt: 0, metadata: meta, onEvent: log.sink)
    remote.report(.playing(100))  // started from the receiver's own controls
    remote.report(.ended)
    remote.report(.playing(100))
    remote.report(.failed("late"))
    #expect(log.events == [.playState(true), .time(100), .ended])
    #expect(!ticker.isRunning)
    try await player.load(mp3, startAt: 0, metadata: meta, onEvent: log.sink)
    remote.report(.playing(1))
    #expect(log.events.last == .time(1))
  }

  @Test func lateStatusesFromAnEarlierLoadAreIgnored() async throws {
    let (player, remote, ticker, log) = make()
    try await player.load(m4a, startAt: 0, metadata: meta, onEvent: log.sink)
    remote.report(.playing(500))
    try await player.load(mp3, startAt: 20, metadata: meta, onEvent: log.sink)
    remote.report(.ended, token: 1)
    remote.report(.paused(500), token: 1)
    remote.report(.failed("old"), token: 1)
    remote.report(.buffering, token: 1)
    #expect(log.events == [.playState(true), .time(500)])
    #expect(player.currentTime == 20)
    #expect(!ticker.isRunning)
    remote.report(.playing(21))
    #expect(log.events.last == .time(21))
  }

  @Test func reloadInvalidatesEarlierStatusesToo() async throws {
    let (player, remote, _, log) = make()
    try await player.load(m4a, startAt: 0, metadata: meta, onEvent: log.sink)
    player.reload(url: mp3, artworkURL: nil)
    #expect(remote.loads.map(\.itemToken) == [1, 2])
    remote.report(.ended, token: 1)
    #expect(log.events.isEmpty)
  }

  @Test func pollIgnoresAStaleRemotePositionWhilePending() async throws {
    let (player, remote, ticker, log) = make()
    try await player.load(m4a, startAt: 30, metadata: meta, onEvent: log.sink)
    player.play()
    remote.isPlaying = true
    remote.position = 100  // the receiver's old position, before it confirms the load
    ticker.tick()
    #expect(log.events.isEmpty)
    #expect(player.currentTime == 30)
  }

  @Test func playIntentFollowsReceiverStatuses() async throws {
    let (player, remote, ticker, log) = make()
    try await player.load(m4a, startAt: 50, metadata: meta, onEvent: log.sink)
    remote.report(.playing(50))  // started from the receiver's own remote
    remote.position = 55
    player.reload(url: mp3, artworkURL: nil)
    #expect(remote.loads.last?.autoplay == true)
    remote.report(.playing(55))  // the reload is playing
    remote.report(.paused(60))
    remote.position = 60
    player.reload(url: mp3, artworkURL: nil)
    #expect(remote.loads.last?.autoplay == false)
    remote.report(.playing(60))
    remote.report(.ended)
    player.reload(url: mp3, artworkURL: nil)
    #expect(remote.loads.last?.autoplay == false)
    #expect(!ticker.isRunning)
  }

  @Test func reloadResetsEndedAndStalledFlags() async throws {
    let (player, remote, _, log) = make()
    try await player.load(m4a, startAt: 0, metadata: meta, onEvent: log.sink)
    remote.report(.buffering)
    remote.report(.ended)
    player.reload(url: mp3, artworkURL: nil)
    remote.report(.buffering)
    remote.report(.ended)
    #expect(log.events == [.stalled, .ended, .stalled, .ended])
  }

  @Test func failedIsReportedOncePerLoad() async throws {
    let (player, remote, _, log) = make()
    try await player.load(m4a, startAt: 0, metadata: meta, onEvent: log.sink)
    remote.report(.failed("a"))
    remote.report(.failed("b"))
    #expect(log.events == [.failed("a")])
    player.reload(url: mp3, artworkURL: nil)
    remote.report(.failed("c"))
    #expect(log.events == [.failed("a"), .failed("c")])
  }

  @Test func adoptTakesOverTheReceiversItemWithoutLoading() async throws {
    let (player, remote, ticker, log) = make()
    try await player.load(m4a, startAt: 100, metadata: meta, onEvent: log.sink)
    player.play()
    remote.report(.playing(120))
    remote.report(.failed("x"))  // the item failed earlier; adoption starts afresh
    let oldToken = try #require(remote.loads.last?.itemToken)
    player.adopt(.playing(600))
    #expect(remote.loads.count == 1)
    #expect(remote.adoptions == [oldToken + 1])
    #expect(log.events.last == .time(600))
    #expect(player.currentTime == 600)
    #expect(ticker.isRunning)
    remote.report(.playing(601), token: oldToken)  // the old token is stale now
    #expect(log.events.last == .time(600))
    remote.report(.failed("y"))
    #expect(log.events.last == .failed("y"))
  }

  @Test func adoptPausedRecordsThePlace() async throws {
    let (player, remote, ticker, log) = make()
    try await player.load(m4a, startAt: 100, metadata: meta, onEvent: log.sink)
    player.adopt(.paused(450))
    #expect(log.events == [.time(450)])
    #expect(player.currentTime == 450)
    #expect(!ticker.isRunning)
    #expect(remote.adoptions.count == 1)
  }

  @Test func adoptFinishedReportsEnded() async throws {
    let (player, remote, _, log) = make()
    try await player.load(m4a, startAt: 100, metadata: meta, onEvent: log.sink)
    remote.report(.ended)
    player.adopt(.ended)  // already ended for this load: a fresh adoption reports it again
    #expect(log.events == [.ended, .ended])
  }

  @Test func adoptBeforeAnyLoadDoesNothing() {
    let (player, remote, _, log) = make()
    player.adopt(.playing(5))
    #expect(remote.adoptions.isEmpty)
    #expect(log.events.isEmpty)
  }

  @Test func deallocatingThePlayerStopsTheTicker() async throws {
    let remote = FakeRemoteMedia()
    let ticker = ManualTicker()
    let log = EventLog()
    var player: CastAudioPlayer? = CastAudioPlayer(remote: remote, ticker: ticker)
    try await player?.load(m4a, startAt: 0, metadata: meta, onEvent: log.sink)
    player?.play()
    #expect(ticker.isRunning)
    player = nil
    #expect(!ticker.isRunning)
    #expect(remote.onStatus == nil)
  }

  @Test func pausedStatusStopsPolling() async throws {
    let (player, remote, ticker, log) = make()
    try await player.load(m4a, startAt: 0, metadata: meta, onEvent: log.sink)
    player.play()
    remote.report(.playing(7))
    remote.report(.paused(8))
    #expect(!ticker.isRunning)
    #expect(log.events == [.time(7), .playState(false)])
    #expect(player.currentTime == 8)
    remote.report(.playing(9))  // resumed from the receiver's own remote
    #expect(ticker.isRunning)
  }

  @Test func tickWhileRemoteIsNotPlayingReportsNothing() async throws {
    let (player, remote, ticker, log) = make()
    try await player.load(m4a, startAt: 30, metadata: meta, onEvent: log.sink)
    player.play()
    remote.isPlaying = false  // still buffering
    remote.position = 0
    ticker.tick()
    #expect(log.events.isEmpty)
    #expect(player.currentTime == 30)
  }

  @Test func currentTimeNeverRegressesToZero() async throws {
    let (player, remote, _, log) = make()
    // Before the first status the load position stands, whatever the remote says.
    try await player.load(m4a, startAt: 250, metadata: meta, onEvent: log.sink)
    remote.position = 0
    #expect(player.currentTime == 250)
    remote.report(.playing(260))
    #expect(player.currentTime == 260)
    // After a disconnect the remote reports nothing: keep the last known place.
    remote.position = 0
    #expect(player.currentTime == 260)
    remote.position = 275
    #expect(player.currentTime == 275)
    remote.position = 0
    #expect(player.currentTime == 275)
  }

  @Test func seekMovesTheRemoteAndIsReflectedBeforeTheNextStatus() async throws {
    let (player, remote, _, log) = make()
    try await player.load(m4a, startAt: 0, metadata: meta, onEvent: log.sink)
    remote.report(.playing(100))
    remote.position = 100
    await player.seek(to: 40)
    #expect(remote.seeks == [40])
    #expect(player.currentTime == 40)
    remote.position = 41
    remote.report(.playing(41))
    #expect(player.currentTime == 41)
    await player.seek(to: 0)
    #expect(player.currentTime == 0)
  }

  @Test func reloadKeepsPositionMetadataAndPlayIntent() async throws {
    let (player, remote, ticker, log) = make()
    try await player.load(m4a, startAt: 0, metadata: meta, onEvent: log.sink)
    player.play()
    remote.position = 321
    remote.report(.playing(321))
    let rekeyed = URL(string: "https://cdn.example.com/legends/s1/e01.m4a?k=new")!
    player.reload(url: rekeyed, artworkURL: art)
    #expect(
      remote.loads.last
        == .init(
          url: rekeyed, contentType: "audio/mp4", title: "Pumpkin",
          subtitle: "Legends, season 1", artworkURL: art, startAt: 321, autoplay: true,
          itemToken: 2))
    #expect(ticker.isRunning)
    // Events still reach the engine's sink.
    remote.report(.playing(322))
    #expect(log.events.last == .time(322))
  }

  @Test func reloadWhilePausedDoesNotAutoplay() async throws {
    let (player, remote, _, log) = make()
    try await player.load(m4a, startAt: 90, metadata: meta, onEvent: log.sink)
    player.reload(url: mp3, artworkURL: nil)
    #expect(remote.loads.last?.startAt == 90)
    #expect(remote.loads.last?.autoplay == false)
    #expect(remote.loads.last?.contentType == "audio/mpeg")
  }

  @Test func reloadBeforeAnyLoadDoesNothing() {
    let (player, remote, _, _) = make()
    player.reload(url: m4a, artworkURL: nil)
    #expect(remote.loads.isEmpty)
  }

  @Test func newLoadResetsEndedAndStalledState() async throws {
    let (player, remote, _, log) = make()
    try await player.load(m4a, startAt: 0, metadata: meta, onEvent: log.sink)
    remote.report(.buffering)
    remote.report(.ended)
    try await player.load(mp3, startAt: 0, metadata: meta, onEvent: log.sink)
    remote.report(.buffering)
    remote.report(.ended)
    #expect(log.events == [.stalled, .ended, .stalled, .ended])
  }

  @Test func receiverPauseAndPlayFromElsewhereAreReported() async throws {
    let (player, remote, ticker, log) = make()
    try await player.load(m4a, startAt: 0, metadata: meta, onEvent: log.sink)
    player.play()
    remote.report(.playing(7))
    remote.report(.paused(8))  // the TV's remote, or another phone
    #expect(!ticker.isRunning)
    remote.report(.playing(9))
    #expect(ticker.isRunning)
    #expect(log.events == [.time(7), .playState(false), .playState(true), .time(9)])
  }

  @Test func ourOwnPlayAndPauseAreNotReportedBack() async throws {
    let (player, remote, _, log) = make()
    try await player.load(m4a, startAt: 30, metadata: meta, onEvent: log.sink)
    player.play()
    remote.report(.paused(30))  // the load's status, from before the play arrived
    remote.report(.buffering)
    remote.report(.playing(31))
    player.pause()
    remote.report(.playing(32))  // from before the pause arrived
    remote.report(.paused(32))
    player.play()
    remote.report(.paused(32))
    remote.report(.playing(33))
    #expect(log.events == [.stalled, .time(31), .time(33)])
  }

  @Test func adoptingAPausedReceiverWhilePlayingReportsThePause() async throws {
    let (player, remote, ticker, log) = make()
    try await player.load(m4a, startAt: 100, metadata: meta, onEvent: log.sink)
    player.play()
    remote.report(.playing(120))
    player.adopt(.paused(450))
    #expect(log.events == [.time(120), .playState(false), .time(450)])
    #expect(!ticker.isRunning)
  }

  @Test func frozenPlayerIgnoresTheReceiverUntilTheNextLoad() async throws {
    let (player, remote, ticker, log) = make()
    try await player.load(m4a, startAt: 0, metadata: meta, onEvent: log.sink)
    player.play()
    remote.report(.playing(20))
    player.freeze()
    #expect(!ticker.isRunning)
    remote.position = 0
    remote.report(.playing(30))
    remote.report(.ended)
    player.play()  // a tap while suspended doesn't start polling either
    #expect(!ticker.isRunning)
    #expect(player.currentTime == 20)
    #expect(log.events == [.time(20)])

    try await player.load(mp3, startAt: 5, metadata: meta, onEvent: log.sink)
    remote.report(.playing(6))
    #expect(log.events == [.time(20), .playState(true), .time(6)])
  }
}

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct TaskPollTickerTests {
  final class Counter { var count = 0 }

  func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
  }

  @Test func firesRepeatedlyAndStartIsIdempotent() async {
    let ticker = TaskPollTicker()
    let counter = Counter()
    ticker.start(every: .milliseconds(10)) { counter.count += 1 }
    ticker.start(every: .milliseconds(10)) { counter.count += 1000 }  // ignored: already running
    await waitUntil { counter.count >= 3 }
    #expect(counter.count >= 3)
    #expect(counter.count < 1000)
    ticker.stop()
  }

  @Test func stopHaltsFiringAndItCanRestart() async {
    let ticker = TaskPollTicker()
    let counter = Counter()
    ticker.start(every: .milliseconds(10)) { counter.count += 1 }
    await waitUntil { counter.count >= 1 }
    ticker.stop()
    let atStop = counter.count
    try? await Task.sleep(for: .milliseconds(80))
    #expect(counter.count == atStop)
    ticker.start(every: .milliseconds(10)) { counter.count += 1 }
    await waitUntil { counter.count > atStop }
    #expect(counter.count > atStop)
    ticker.stop()
  }

  @Test func deallocationCancelsTheTask() async {
    let counter = Counter()
    var ticker: TaskPollTicker? = TaskPollTicker()
    ticker?.start(every: .milliseconds(10)) { counter.count += 1 }
    await waitUntil { counter.count >= 1 }
    ticker = nil
    try? await Task.sleep(for: .milliseconds(30))
    let after = counter.count
    try? await Task.sleep(for: .milliseconds(80))
    #expect(counter.count == after)
  }
}

@Suite struct AudioItemMetadataTests {
  @Test func descriptionsNeverShowTheKeyedQuery() {
    let meta = AudioItemMetadata(
      title: "T", subtitle: "S",
      artworkURL: URL(string: "https://cdn.example.com/art/a.jpg?k=secret")!)
    for text in [String(describing: meta), String(reflecting: meta), "\(meta)"] {
      #expect(!text.contains("secret"))
      #expect(!text.contains("k="))
      #expect(text.contains("cdn.example.com/art/a.jpg"))
    }
  }
}

@Suite struct AudioQueueItemTests {
  @Test func upcomingItemsNeverShowTheirKeyedURLs() {
    let item = AudioQueueItem(
      episodeId: "e2", url: URL(string: "https://cdn.example.com/s/e2.m4a?k=secret")!,
      title: "Two", subtitle: "S",
      artworkURL: URL(string: "https://cdn.example.com/art/e2.jpg?k=secret")!)
    let meta = AudioItemMetadata(title: "One", subtitle: "S", episodeId: "e1", upcoming: [item])
    for text in [String(describing: item), String(reflecting: item), String(describing: meta)] {
      #expect(!text.contains("secret"))
      #expect(!text.contains("k="))
    }
  }
}
