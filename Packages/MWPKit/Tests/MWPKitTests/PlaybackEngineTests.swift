import AVFoundation
import Foundation
import MWPCore
import Testing

@testable import MWPKit

// MARK: - Fakes

/// Records what the engine asks of the player and lets tests emit item events.
@MainActor final class FakeAudioPlayer: AudioPlayer {
  struct Load: Equatable {
    var url: URL
    var startAt: Double
  }

  private(set) var loads: [Load] = []
  private(set) var metadatas: [AudioItemMetadata?] = []
  private(set) var seeks: [Double] = []
  private(set) var playCount = 0
  private(set) var pauseCount = 0
  private(set) var isPlaying = false
  private(set) var upcomingUpdates: [[AudioQueueItem]] = []
  /// Whether the player was playing at each update (an update must not start playback).
  private(set) var playingAtUpdates: [Bool] = []
  var currentTime: Double = 0
  var rate: Float = 1
  /// The engine's choice of tick cadence; every value it set, in order.
  var tickInterval: Double = 1 {
    didSet { tickIntervals.append(tickInterval) }
  }
  private(set) var tickIntervals: [Double] = []
  /// Every volume the engine set, in order (a fade shows as a series of values).
  private(set) var volumes: [Float] = []
  /// How many times the player had been paused when each volume was set (a fade must end
  /// after the old story is paused, never before).
  private(set) var pausesAtVolume: [Int] = []
  var volume: Float = 1 {
    didSet {
      volumes.append(volume)
      pausesAtVolume.append(pauseCount)
    }
  }
  var loadError: (any Error)?
  /// Runs inside `load` (i.e. inside an engine command).
  var onLoad: (() -> Void)?
  /// Runs inside `seek`, before the player is at the new place.
  var onSeek: (() -> Void)?
  private var sink: AudioEventSink?
  /// The engine's handling of each emitted event, awaited by `drain()`.
  private var acknowledgements: [Task<Void, Never>] = []

  func load(
    _ url: URL, startAt: Double, metadata: AudioItemMetadata?, onEvent: @escaping AudioEventSink
  ) async throws {
    onLoad?()
    if let loadError { throw loadError }
    loads.append(Load(url: url, startAt: startAt))
    metadatas.append(metadata)
    currentTime = startAt
    sink = onEvent
  }

  func play() {
    playCount += 1
    isPlaying = true
  }

  func pause() {
    pauseCount += 1
    isPlaying = false
  }

  func seek(to seconds: Double) async {
    onSeek?()
    seeks.append(seconds)
    currentTime = seconds
  }

  /// Sends an event for the current item (queued in the engine immediately, in order).
  func emit(_ event: AudioPlayerEvent) {
    if case .time(let t) = event { currentTime = t }
    if let sink { acknowledgements.append(sink(event)) }
  }

  /// Waits until the engine has handled every emitted event.
  func drain() async {
    while !acknowledgements.isEmpty {
      let pending = acknowledgements
      acknowledgements = []
      for ack in pending { await ack.value }
    }
  }
}

extension FakeAudioPlayer: RemoteQueueUpdating {
  func updateUpcoming(_ upcoming: [AudioQueueItem], after episodeId: String) {
    upcomingUpdates.append(upcoming)
    playingAtUpdates.append(isPlaying)
  }
}

/// A one-shot barrier: `pass()` suspends while closed; tests learn when someone is waiting.
actor Gate {
  private var isOpen: Bool
  private var waiters: [CheckedContinuation<Void, Never>] = []
  private var arrivals = 0
  private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []

  init(open: Bool = false) { isOpen = open }

  func close() { isOpen = false }

  func pass() async {
    guard !isOpen else { return }
    arrivals += 1
    for w in arrivalWaiters { w.resume() }
    arrivalWaiters = []
    await withCheckedContinuation { waiters.append($0) }
  }

  func release() {
    isOpen = true
    for w in waiters { w.resume() }
    waiters = []
  }

  /// Returns once something is blocked in `pass()`.
  func arrived() async {
    guard arrivals == 0 else { return }
    await withCheckedContinuation { arrivalWaiters.append($0) }
  }
}

struct FakeFiles: LocalFileResolving {
  var files: [String: URL] = [:]
  /// Resolving these episodes waits on the gate.
  var gates: [String: Gate] = [:]
  func localURL(for episode: Episode) async -> URL? {
    if let gate = gates[episode.id] { await gate.pass() }
    return files[episode.id]
  }
}

/// In-memory store whose `ProfileState` writes (recorder init) can be held at a gate.
final class GatedStore: FamilyStore {
  let inner = InMemoryFamilyStore()
  let stateGate = Gate(open: true)

  func profiles() async throws -> [Profile] { try await inner.profiles() }
  func upsert(_ p: Profile) async throws { try await inner.upsert(p) }
  func progress(profileId: String, episodeId: String) async throws -> EpisodeProgress? {
    try await inner.progress(profileId: profileId, episodeId: episodeId)
  }
  func upsert(_ p: EpisodeProgress) async throws { try await inner.upsert(p) }
  func state(profileId: String) async throws -> ProfileState? {
    try await inner.state(profileId: profileId)
  }
  func upsert(_ s: ProfileState) async throws {
    await stateGate.pass()
    try await inner.upsert(s)
  }
  func favourite(profileId: String, episodeId: String) async throws -> Favourite? {
    try await inner.favourite(profileId: profileId, episodeId: episodeId)
  }
  func setFavourite(_ f: Favourite) async throws { try await inner.setFavourite(f) }
  func favourites(profileId: String) async throws -> [Favourite] {
    try await inner.favourites(profileId: profileId)
  }
  func insert(_ e: ListenEvent) async throws { try await inner.insert(e) }
  func listenCount(profileId: String, episodeId: String) async throws -> Int {
    try await inner.listenCount(profileId: profileId, episodeId: episodeId)
  }
  func lastListen(profileId: String, episodeId: String) async throws -> Date? {
    try await inner.lastListen(profileId: profileId, episodeId: episodeId)
  }
  func removeAll() async throws { try await inner.removeAll() }
}

/// A `BedtimeRunStoring` in memory, shared between "launches" to carry a run across them.
@MainActor final class FakeBedtimeStore: BedtimeRunStoring {
  var run: SavedBedtimeRun?
  private(set) var saves = 0
  func load() -> SavedBedtimeRun? { run }
  func save(_ run: SavedBedtimeRun?) {
    saves += 1
    self.run = run
  }
}

/// A clock tests move by hand.
@MainActor final class HandClock {
  var date = Date(timeIntervalSince1970: 1_800_000_000)
  func advance(hours: Double) { date += hours * 3600 }
}

/// A switchable network for `Harness(isOnline:)`.
@MainActor final class Network {
  var online: Bool
  init(online: Bool) { self.online = online }
}

/// Lets other main-actor tasks run up to their next suspension.
@MainActor func settle() async {
  for _ in 0..<50 { await Task.yield() }
}

@MainActor final class FakePrefetcher: CollectionPrefetcher {
  /// Collections asked for because the user chose a story in them (`ensureCollection`).
  private(set) var calls: [String] = []
  /// Collections asked for because playback ran on into them (`prefetchUnlessRemoved`).
  private(set) var softCalls: [String] = []
  func ensureCollection(_ collectionId: String, index: CatalogIndex) { calls.append(collectionId) }
  func prefetchUnlessRemoved(_ collectionId: String, index: CatalogIndex) {
    softCalls.append(collectionId)
  }
}

@MainActor final class ManualSleepScheduler: SleepScheduling {
  private(set) var pending: [(seconds: TimeInterval, fire: @MainActor @Sendable () async -> Void)] =
    []
  private(set) var cancelled = 0

  func schedule(
    after seconds: TimeInterval, _ fire: @escaping @MainActor @Sendable () async -> Void
  )
    -> SleepTimerCancellation
  {
    pending.append((seconds, fire))
    return SleepTimerCancellation { [weak self] in
      self?.cancelled += 1
    }
  }

  func fireLast() async { await pending.last?.fire() }
}

/// Advances 30 s on every read (more than `PlaybackRecorder.defaultSaveInterval`), so every
/// recorder tick is due for a save.
final class TickingClock: WallClock, @unchecked Sendable {
  private let lock = NSLock()
  private var t = Date(timeIntervalSince1970: 1_800_000_000)
  func now() -> Date {
    lock.withLock {
      t += 30
      return t
    }
  }
}

/// A reproducible generator (SplitMix64) for tests that shuffle.
struct SeededGenerator: RandomNumberGenerator {
  private var state: UInt64
  init(seed: UInt64) { state = seed }
  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}

// MARK: - Harness

let audioCDN = ContentEndpoint(
  cdnBase: URL(string: "https://cdn.example.com/")!, audioKey: "k")
let a = "aaaaaaaa-0000-0000-0000-000000000001"
let b = "bbbbbbbb-0000-0000-0000-000000000002"
let old = Date(timeIntervalSince1970: 1_000_000_000)

@MainActor struct Harness {
  let engine: PlaybackEngine
  let catalog: CatalogStore
  let player: FakeAudioPlayer
  let store: GatedStore
  let outbox: JournalOutbox
  let prefetcher: FakePrefetcher
  let scheduler: ManualSleepScheduler

  init(
    contentEndpoint: ContentEndpoint? = audioCDN, files: FakeFiles = FakeFiles(),
    endpointProvider: (any ContentEndpointProvider)? = nil,
    deviceId: @escaping @MainActor () -> String = { "dev" },
    isOnline: @escaping @MainActor () -> Bool = { true },
    catalogDirectory: URL? = nil, bedtimeStore: (any BedtimeRunStoring)? = nil,
    bedtimeNow: @escaping @MainActor () -> Date = { Date() },
    random: any RandomNumberGenerator = SystemRandomNumberGenerator(),
    clock: any WallClock = TickingClock()
  ) async throws {
    let fixtureDir =
      try catalogDirectory
      ?? #require(Bundle.module.url(forResource: "catalog", withExtension: "json"))
      .deletingLastPathComponent()
    catalog = CatalogStore(
      provider: FixedProvider(endpoint: ContentEndpoint(cdnBase: fixtureDir, audioKey: "")),
      cacheDirectory: tempDir())
    await catalog.load()
    try #require(catalog.index != nil)
    player = FakeAudioPlayer()
    store = GatedStore()
    outbox = JournalOutbox()
    prefetcher = FakePrefetcher()
    scheduler = ManualSleepScheduler()
    engine = PlaybackEngine(
      player: player, catalog: catalog,
      endpoint: endpointProvider ?? FixedProvider(endpoint: contentEndpoint),
      files: files, prefetcher: prefetcher, store: store, outbox: outbox, deviceId: deviceId,
      clock: clock,
      sleepTimer: SleepTimer(scheduler: scheduler, store: bedtimeStore, now: bedtimeNow),
      isOnline: isOnline, random: random)
  }

  /// Emits events on the current item and waits until the engine has handled them.
  func send(_ events: AudioPlayerEvent...) async {
    for e in events { player.emit(e) }
    await player.drain()
  }

  /// Emits without waiting; pair with `drain()`.
  func emit(_ event: AudioPlayerEvent) { player.emit(event) }

  /// Waits until every emitted event has been handled.
  func drain() async { await player.drain() }

  func saved(_ profile: String, _ episode: String) async throws -> Double? {
    try await store.progress(profileId: profile, episodeId: episode)?.positionSec
  }

  func listens(_ profile: String, _ episode: String) async throws -> Int {
    try await store.listenCount(profileId: profile, episodeId: episode)
  }

  func seed(_ profile: String, _ episode: String, _ position: Double) async throws {
    try await store.upsert(
      EpisodeProgress(
        profileId: profile, episodeId: episode, positionSec: position, updatedAt: old,
        deviceId: "other"))
  }
}

// MARK: - Tests

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct PlaybackEngineTests {
  @Test func naturalEndRecordsListenForAllAndNextStartsAtZero() async throws {
    let h = try await Harness()
    try await h.seed(a, "legends-s1-e02", 300)
    try await h.seed(b, "legends-s1-e02", 300)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a, b], reason: .userSelected)
    #expect(h.player.loads.first?.url == audioCDN.url(for: "legends/s1/e01.m4a"))
    #expect(h.engine.isPlaying)
    await h.send(.time(100), .ended)

    #expect(try await h.listens(a, "legends-s1-e01") == 1)
    #expect(try await h.listens(b, "legends-s1-e01") == 1)
    #expect(try await h.saved(a, "legends-s1-e01") == 0)
    #expect(h.engine.current?.id == "legends-s1-e02")
    #expect(h.player.loads.last?.startAt == 0)
    #expect(h.engine.isPlaying)
    #expect(h.engine.listeners == [a, b])
  }

  @Test func theLoadedStoryIsInUseWhilePlayingPausedAndOnASpeaker() async throws {
    let h = try await Harness()
    #expect(h.engine.episodesInUse.isEmpty)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    #expect(h.engine.episodesInUse == ["legends-s1-e01"])
    await h.engine.pause()
    #expect(h.engine.episodesInUse == ["legends-s1-e01"])  // paused, still open
    await h.engine.switchPlayer(to: FakeAudioPlayer(), kind: .remote)
    #expect(h.engine.activePlayerKind == .remote)
    #expect(h.engine.episodesInUse == ["legends-s1-e01"])  // it can come back to this device
    await h.engine.stop()
    #expect(h.engine.episodesInUse.isEmpty)
  }

  @Test func theEngineSaysWhenAListenersPlaceChanged() async throws {
    let h = try await Harness()
    var changes = 0
    h.engine.onPlaceChanged = { changes += 1 }
    // The library's last story: nothing follows it.
    await h.engine.play(episodeId: "tales-s1-e01", listeners: [a], reason: .userSelected)
    #expect(changes == 1)  // the story they are on is saved when it starts
    await h.send(.time(100), .ended)
    #expect(changes == 2)  // and again when it is heard to the end (place 0, a listen)
    #expect(try await h.store.state(profileId: a)?.lastEpisodeId == "tales-s1-e01")
  }

  @Test func theEngineSaysWhenAStoryIsPutAwayKeepingItsPlace() async throws {
    let h = try await Harness()
    var changes = 0
    h.engine.onPlaceChanged = { changes += 1 }
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    let started = changes
    await h.engine.unloadKeepingPlace()
    #expect(changes > started)  // the place was saved as it is
  }

  @Test func theEngineSaysWhenTheListenersOfAStoryChange() async throws {
    let h = try await Harness()
    var changes = 0
    h.engine.onPlaceChanged = { changes += 1 }
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    let started = changes
    await h.engine.changeListeners([a, b])  // the new listener is now on this story
    #expect(changes > started)
    #expect(try await h.store.state(profileId: b)?.lastEpisodeId == "legends-s1-e01")
  }

  @Test func aStoryThatEndsOnItsOwnIsNoLongerInUse() async throws {
    let h = try await Harness()
    // The library's last story: nothing follows it.
    await h.engine.play(episodeId: "tales-s1-e01", listeners: [a], reason: .userSelected)
    #expect(h.engine.episodesInUse == ["tales-s1-e01"])
    await h.send(.time(100), .ended)
    #expect(h.engine.episodesInUse.isEmpty)
  }

  @Test func theStoryBeingStartedIsInUseBeforeItsFileIsLoaded() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    var during: Set<String> = []
    h.player.onLoad = { during = h.engine.episodesInUse }
    await h.engine.play(episodeId: "legends-s1-e02", listeners: [a], reason: .userSelected)
    #expect(during == ["legends-s1-e01", "legends-s1-e02"])
    #expect(h.engine.episodesInUse == ["legends-s1-e02"])
  }

  @Test func aStoryThatCouldNotStartIsNotLeftInUse() async throws {
    let h = try await Harness()
    h.player.loadError = URLError(.badURL)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    #expect(h.engine.lastError != nil)
    #expect(h.engine.episodesInUse.isEmpty)
  }

  @Test func nextOverwritesNextStorysSavedPlace() async throws {
    let h = try await Harness()
    try await h.seed(a, "legends-s1-e02", 300)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.engine.next()
    #expect(h.engine.current?.id == "legends-s1-e02")
    #expect(h.player.loads.last?.startAt == 0)
    #expect(try await h.saved(a, "legends-s1-e02") == 0)
    #expect(try await h.listens(a, "legends-s1-e01") == 0)
  }

  @Test func nextCrossesSeasons() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e02", listeners: [a], reason: .userSelected)
    await h.engine.next()
    #expect(h.engine.current?.id == "legends-s2-e01")
  }

  @Test func userSelectedResumesEarliestOfListeners() async throws {
    let h = try await Harness()
    try await h.seed(a, "legends-s1-e01", 300)
    try await h.seed(b, "legends-s1-e01", 120)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a, b], reason: .userSelected)
    #expect(h.player.loads.last?.startAt == 120)
    #expect(h.engine.position == 120)
  }

  @Test func userSelectedTreatsMissingListenerAsZero() async throws {
    let h = try await Harness()
    try await h.seed(a, "legends-s1-e01", 300)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a, b], reason: .userSelected)
    #expect(h.player.loads.last?.startAt == 0)
  }

  @Test func startOverStartsAtZero() async throws {
    let h = try await Harness()
    try await h.seed(a, "legends-s1-e01", 300)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .startOver)
    #expect(h.player.loads.last?.startAt == 0)
    #expect(try await h.saved(a, "legends-s1-e01") == 0)
  }

  /// The last story of a collection carries on into the first story of the next one.
  @Test func collectionEndCarriesOnIntoTheNextCollection() async throws {
    let h = try await Harness()
    try await h.seed(a, "tales-s1-e01", 200)  // a saved place there: auto-advance starts at 0
    await h.engine.play(episodeId: "legends-s2-e01", listeners: [a], reason: .userSelected)
    await h.send(.ended)
    #expect(try await h.listens(a, "legends-s2-e01") == 1)
    #expect(h.player.loads.count == 2)
    #expect(h.player.loads.last?.url == audioCDN.url(for: "tales/s1/e01.m4a"))
    #expect(h.player.loads.last?.startAt == 0)
    #expect(h.engine.current?.id == "tales-s1-e01")
    #expect(h.engine.isPlaying)
    #expect(h.engine.hasNext == false)
    #expect(try await h.store.state(profileId: a)?.lastEpisodeId == "tales-s1-e01")
    // The new collection is asked for (downloads) as the advance reaches it, softly: a
    // collection the user removed stays removed.
    #expect(h.prefetcher.calls == ["legends"])
    #expect(h.prefetcher.softCalls == ["tales"])
    // The receiver-facing subtitle is the new collection's, not the old one's.
    #expect(h.player.metadatas.last??.subtitle == "Tales, season 1")
  }

  @Test func advancingIntoACollectionNeverBringsBackOneTheUserRemoved() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s2-e01", listeners: [a], reason: .userSelected)
    await h.send(.ended)  // auto-advance into tales
    await h.engine.previous()  // back into legends, then on again with Next
    await h.engine.next()
    #expect(h.engine.current?.id == "tales-s1-e01")
    // Only the choice of a story asked for its collection (and un-removed it); the advances
    // asked softly, once per collection.
    #expect(h.prefetcher.calls == ["legends"])
    #expect(h.prefetcher.softCalls == ["tales"])
    // Choosing a story in it is the user asking for it again.
    await h.engine.play(episodeId: "tales-s1-e01", listeners: [a], reason: .userSelected)
    #expect(h.prefetcher.calls == ["legends", "tales"])
  }

  @Test func adoptingTheSpeakersStoryNeverBringsBackACollectionTheUserRemoved() async throws {
    let h = try await Harness()
    await h.engine.switchPlayer(to: FakeAudioPlayer(), kind: .remote)  // relaunch while casting
    // The speaker's queue ran on into Tales; adopting it is not the user choosing Tales.
    let adopted = await h.engine.adoptRemote(
      episodeId: "tales-s1-e01", listeners: [a], position: 30, playing: true)
    #expect(adopted)
    #expect(h.prefetcher.calls.isEmpty)
    #expect(h.prefetcher.softCalls == ["tales"])
  }

  // MARK: Offline

  /// Only the Legends stories are downloaded (a collection fetched for a car or a plane).
  private func legendsDownloaded() -> FakeFiles {
    FakeFiles(files: [
      "legends-s1-e01": URL(fileURLWithPath: "/tmp/l1e01.m4a"),
      "legends-s1-e02": URL(fileURLWithPath: "/tmp/l1e02.m4a"),
      "legends-s2-e01": URL(fileURLWithPath: "/tmp/l2e01.mp3"),
    ])
  }

  @Test func offlineTheEndOfADownloadedCollectionStopsQuietlyInsteadOfStreaming() async throws {
    let h = try await Harness(files: legendsDownloaded(), isOnline: { false })
    await h.engine.play(episodeId: "legends-s2-e01", listeners: [a], reason: .userSelected)
    await h.send(.ended)
    #expect(try await h.listens(a, "legends-s2-e01") == 1)  // finishing still credits
    #expect(h.player.loads.count == 1)  // nothing was loaded for tales
    #expect(h.engine.current?.id == "legends-s2-e01")
    #expect(!h.engine.isPlaying)
    #expect(h.engine.lastError == nil)  // quiet, as at the library's end
    #expect(try await h.saved(a, "tales-s1-e01") == nil)  // no place 0 for an unplayed story
    #expect(try await h.store.state(profileId: a)?.lastEpisodeId == "legends-s2-e01")
  }

  @Test func offlineDownloadedStoriesStillRunOnWithinTheCollection() async throws {
    let h = try await Harness(files: legendsDownloaded(), isOnline: { false })
    await h.engine.play(episodeId: "legends-s1-e02", listeners: [a], reason: .userSelected)
    await h.send(.ended)
    #expect(h.engine.current?.id == "legends-s2-e01")
    #expect(h.engine.isPlaying)
    #expect(h.player.loads.last?.url == URL(fileURLWithPath: "/tmp/l2e01.mp3"))
  }

  @Test func offlineNextToAnUndownloadedStoryShowsTheNotDownloadedMessage() async throws {
    let h = try await Harness(files: legendsDownloaded(), isOnline: { false })
    await h.engine.play(episodeId: "legends-s2-e01", listeners: [a], reason: .userSelected)
    await h.engine.next()
    #expect(h.engine.lastError == PlaybackEngine.notDownloadedMessage)
    #expect(h.engine.current?.id == "legends-s2-e01")
    #expect(h.engine.isPlaying)  // the story that was playing carries on
    #expect(h.player.loads.count == 1)
    #expect(try await h.saved(a, "tales-s1-e01") == nil)
    // Choosing it from a list says the same.
    await h.engine.play(episodeId: "tales-s1-e01", listeners: [a], reason: .userSelected)
    #expect(h.engine.lastError == PlaybackEngine.notDownloadedMessage)
    #expect(h.player.loads.count == 1)
  }

  @Test func onlineTheEndOfADownloadedCollectionStreamsTheNextOne() async throws {
    let h = try await Harness(files: legendsDownloaded(), isOnline: { true })
    await h.engine.play(episodeId: "legends-s2-e01", listeners: [a], reason: .userSelected)
    await h.send(.ended)
    #expect(h.engine.current?.id == "tales-s1-e01")
    #expect(h.engine.isPlaying)
    #expect(h.player.loads.last?.url == audioCDN.url(for: "tales/s1/e01.m4a"))
    #expect(h.engine.lastError == nil)
    await h.engine.previous()
    #expect(h.player.loads.last?.url == URL(fileURLWithPath: "/tmp/l2e01.mp3"))
  }

  @Test func goingBackOnlineLetsTheNextEndStream() async throws {
    let network = Network(online: false)
    let h = try await Harness(files: legendsDownloaded(), isOnline: { network.online })
    await h.engine.play(episodeId: "legends-s2-e01", listeners: [a], reason: .userSelected)
    network.online = true
    await h.engine.next()
    #expect(h.engine.current?.id == "tales-s1-e01")
    #expect(h.player.loads.last?.url == audioCDN.url(for: "tales/s1/e01.m4a"))
  }

  @Test func nextAtTheLastStoryOfACollectionStartsTheNextCollection() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s2-e01", listeners: [a], reason: .userSelected)
    #expect(h.engine.hasNext)
    await h.engine.next()
    #expect(h.engine.current?.id == "tales-s1-e01")
    #expect(h.player.loads.last?.startAt == 0)
  }

  @Test func previousAtTheFirstStoryOfACollectionGoesBackIntoThePreviousOne() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "tales-s1-e01", listeners: [a], reason: .userSelected)
    await h.engine.previous()
    #expect(h.engine.current?.id == "legends-s2-e01")
    #expect(h.player.loads.last?.startAt == 0)
  }

  /// The library's very last story: ending it credits once and stops.
  @Test func libraryEndStops() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "tales-s1-e01", listeners: [a], reason: .userSelected)
    #expect(!h.engine.hasNext)
    await h.send(.ended)
    #expect(try await h.listens(a, "tales-s1-e01") == 1)
    #expect(h.player.loads.count == 1)
    #expect(h.engine.current?.id == "tales-s1-e01")
    #expect(!h.engine.isPlaying)

    await h.engine.next()
    #expect(h.player.loads.count == 1)
  }

  @Test func changeListenersFlushesOldSetAndCreditsOnlyNewSet() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(100))
    await h.engine.changeListeners([b])
    #expect(try await h.saved(a, "legends-s1-e01") == 100)
    #expect(try await h.saved(b, "legends-s1-e01") == 100)
    #expect(try await h.store.state(profileId: b)?.lastEpisodeId == "legends-s1-e01")
    #expect(h.engine.listeners == [b])
    #expect(h.player.loads.count == 1)
    #expect(h.player.seeks.isEmpty)

    await h.send(.time(850), .ended)
    #expect(try await h.listens(b, "legends-s1-e01") == 1)
    #expect(try await h.listens(a, "legends-s1-e01") == 0)
    #expect(try await h.saved(a, "legends-s1-e01") == 100)
  }

  @Test func changeListenersRejectsEmpty() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.engine.changeListeners([])
    #expect(h.engine.listeners == [a])
  }

  @Test func eventsAfterEndAreIgnored() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    // A late tick buffered behind `.ended` must not reach the next story's recorder.
    await h.send(.ended, .time(899), .ended)
    #expect(h.engine.current?.id == "legends-s1-e02")
    #expect(h.player.loads.count == 2)
    #expect(try await h.listens(a, "legends-s1-e01") == 1)
    #expect(try await h.listens(a, "legends-s1-e02") == 0)
    #expect(try await h.saved(a, "legends-s1-e02") == 0)
  }

  @Test func sleepTimerEndOfStoryPausesInsteadOfAdvancing() async throws {
    let h = try await Harness()
    #expect(h.engine.sleepTimer.set(.endOfStory))
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.ended)
    #expect(try await h.listens(a, "legends-s1-e01") == 1)
    #expect(h.player.loads.count == 1)
    #expect(h.engine.current?.id == "legends-s1-e01")
    #expect(!h.engine.isPlaying)
    #expect(h.engine.sleepTimer.mode == .off)
  }

  @Test func sleepTimerMinutesPausesAndFlushes() async throws {
    let h = try await Harness()
    #expect(!h.engine.sleepTimer.set(.minutes(10)))
    #expect(h.engine.sleepTimer.set(.minutes(15)))
    #expect(h.scheduler.pending.last?.seconds == 900)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(200))
    h.player.currentTime = 203
    await h.scheduler.fireLast()
    #expect(!h.engine.isPlaying)
    #expect(!h.player.isPlaying)
    #expect(try await h.saved(a, "legends-s1-e01") == 203)
    #expect(h.engine.sleepTimer.mode == .off)
  }

  @Test func sleepTimerChangeCancelsPending() async throws {
    let h = try await Harness()
    h.engine.sleepTimer.set(.minutes(30))
    h.engine.sleepTimer.set(.off)
    #expect(h.scheduler.cancelled == 1)
  }

  @Test func previousRestartsWhenPastFiveSeconds() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e02", listeners: [a], reason: .userSelected)
    await h.send(.time(10))
    await h.engine.previous()
    #expect(h.player.seeks == [0])
    #expect(h.player.loads.count == 1)
    #expect(h.engine.current?.id == "legends-s1-e02")
  }

  @Test func previousGoesToPreviousStoryAtZeroWhenNearStart() async throws {
    let h = try await Harness()
    try await h.seed(a, "legends-s1-e01", 300)
    await h.engine.play(episodeId: "legends-s1-e02", listeners: [a], reason: .userSelected)
    await h.send(.time(4))
    await h.engine.previous()
    #expect(h.engine.current?.id == "legends-s1-e01")
    #expect(h.player.loads.last?.startAt == 0)
    #expect(try await h.saved(a, "legends-s1-e01") == 0)
  }

  @Test func previousCrossesSeasonsBackwards() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s2-e01", listeners: [a], reason: .userSelected)
    await h.engine.previous()
    #expect(h.engine.current?.id == "legends-s1-e02")
  }

  @Test func previousAtFirstStorySeeksToZero() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(3))
    await h.engine.previous()
    #expect(h.player.loads.count == 1)
    #expect(h.player.seeks == [0])
  }

  @Test func skipClampsToDuration() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(5))
    await h.engine.skip(by: -15)
    await h.engine.skip(by: 2000)
    #expect(h.player.seeks == [0, 900])
    #expect(h.engine.position == 900)
  }

  @Test func seekToClampsAndIgnoresWhenNothingLoaded() async throws {
    let h = try await Harness()
    await h.engine.seek(to: 50)
    #expect(h.player.seeks.isEmpty)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.engine.seek(to: 120)
    await h.engine.seek(to: -5)
    await h.engine.seek(to: 5000)
    #expect(h.player.seeks == [120, 0, 900])
    #expect(h.engine.position == 900)
  }

  @Test func ratesAreLimitedToOfferedValues() async throws {
    let h = try await Harness()
    #expect(h.engine.setRate(1.25))
    #expect(h.player.rate == 1.25)
    #expect(!h.engine.setRate(2))
    #expect(h.engine.rate == 1.25)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    #expect(h.player.rate == 1.25)
  }

  @Test func pauseFlushesAndToggleResumes() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    h.player.currentTime = 42
    await h.engine.togglePlayPause()
    #expect(!h.engine.isPlaying)
    #expect(try await h.saved(a, "legends-s1-e01") == 42)
    await h.engine.togglePlayPause()
    #expect(h.engine.isPlaying)
    #expect(h.player.isPlaying)
  }

  @Test func prefersLocalFileAndPrefetchesCollectionOnce() async throws {
    let local = URL(fileURLWithPath: "/tmp/e01.m4a")
    let h = try await Harness(files: FakeFiles(files: ["legends-s1-e01": local]))
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    #expect(h.player.loads.last?.url == local)
    await h.engine.next()
    await h.engine.play(episodeId: "tales-s1-e01", listeners: [a], reason: .userSelected)
    #expect(h.prefetcher.calls == ["legends", "tales"])
  }

  /// Choosing a story asks for its collection again (it may have been removed meanwhile);
  /// Next within the collection doesn't (one that reaches a new collection asks for it once).
  @Test func choosingAStoryEnsuresItsCollectionEachTime() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.engine.next()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    #expect(h.prefetcher.calls == ["legends", "legends"])
  }

  @Test func noEndpointAndNoFileReportsNotDownloaded() async throws {
    let h = try await Harness(contentEndpoint: nil)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    #expect(h.player.loads.isEmpty)
    #expect(h.engine.lastError == "This story isn't downloaded yet.")
    #expect(h.engine.current == nil)
    #expect(!h.engine.isPlaying)
  }

  @Test func continueTargetPicksMostRecentStateAcrossListeners() async throws {
    let h = try await Harness()
    try await h.store.upsert(
      ProfileState(
        profileId: a, lastEpisodeId: "legends-s1-e01", updatedAt: old, deviceId: "x"))
    try await h.store.upsert(
      ProfileState(
        profileId: b, lastEpisodeId: "legends-s1-e02", updatedAt: old + 60, deviceId: "x"))
    try await h.seed(a, "legends-s1-e02", 150)
    try await h.seed(b, "legends-s1-e02", 200)
    await h.engine.changeListeners([a, b])
    let target = try #require(await h.engine.continueTarget())
    #expect(target.episode.id == "legends-s1-e02")
    #expect(target.position == 150)
  }

  @Test func continueTargetAdvancesPastFinishedStory() async throws {
    let h = try await Harness()
    try await h.store.upsert(
      ProfileState(
        profileId: a, lastEpisodeId: "legends-s1-e02", updatedAt: old, deviceId: "x"))
    try await h.seed(a, "legends-s1-e02", 0)
    try await h.store.insert(
      ListenEvent(
        id: UUID(), profileId: a, episodeId: "legends-s1-e02", completedAt: old, deviceId: "x"))
    await h.engine.changeListeners([a])
    let target = try #require(await h.engine.continueTarget())
    #expect(target.episode.id == "legends-s2-e01")
    #expect(target.position == 0)
  }

  @Test func continueTargetCarriesOnIntoTheNextCollectionAfterFinishingOne() async throws {
    let h = try await Harness()
    try await h.store.upsert(
      ProfileState(
        profileId: a, lastEpisodeId: "legends-s2-e01", updatedAt: old, deviceId: "x"))
    try await h.store.insert(
      ListenEvent(
        id: UUID(), profileId: a, episodeId: "legends-s2-e01", completedAt: old, deviceId: "x"))
    await h.engine.changeListeners([a])
    let target = try #require(await h.engine.continueTarget())
    #expect(target.episode.id == "tales-s1-e01")
    #expect(target.position == 0)
  }

  @Test func continueTargetIsNilAfterFinishingTheLibrary() async throws {
    let h = try await Harness()
    try await h.store.upsert(
      ProfileState(
        profileId: a, lastEpisodeId: "tales-s1-e01", updatedAt: old, deviceId: "x"))
    try await h.store.insert(
      ListenEvent(
        id: UUID(), profileId: a, episodeId: "tales-s1-e01", completedAt: old, deviceId: "x"))
    await h.engine.changeListeners([a])
    #expect(await h.engine.continueTarget() == nil)
  }

  @Test func continueTargetUnstartedStoryStaysAtZero() async throws {
    let h = try await Harness()
    try await h.store.upsert(
      ProfileState(
        profileId: a, lastEpisodeId: "legends-s1-e01", updatedAt: old, deviceId: "x"))
    await h.engine.changeListeners([a])
    let target = try #require(await h.engine.continueTarget())
    #expect(target.episode.id == "legends-s1-e01")
    #expect(target.position == 0)
  }

  // MARK: Continue after a story heard before is started again

  /// `p` heard `episode` to the end long ago.
  func heardBefore(_ h: Harness, _ p: String, _ episode: String) async throws {
    try await h.store.insert(
      ListenEvent(id: UUID(), profileId: p, episodeId: episode, completedAt: old, deviceId: "x"))
  }

  @Test func continueStaysOnAReplayedStoryStoppedAtItsStart() async throws {
    let h = try await Harness()
    try await heardBefore(h, a, "legends-s1-e01")
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(40))
    await h.engine.seek(to: 0)
    await h.engine.pause()
    let target = try #require(await h.engine.continueTarget())
    #expect(target.episode.id == "legends-s1-e01")
    #expect(target.position == 0)
  }

  @Test func continueStaysOnAReplayedStoryTheAutoAdvanceJustReached() async throws {
    let h = try await Harness()
    try await heardBefore(h, a, "legends-s1-e02")
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(100), .ended)
    #expect(await h.engine.continueTarget()?.episode.id == "legends-s1-e02")
  }

  @Test func continueStaysOnAStoryOnlyOneOfItsListenersHeardBefore() async throws {
    let h = try await Harness()
    try await heardBefore(h, a, "legends-s1-e01")
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a, b], reason: .userSelected)
    await h.engine.pause()
    #expect(await h.engine.continueTarget()?.episode.id == "legends-s1-e01")
  }

  @Test func continueMovesOnOnceTheReplayIsHeardToTheEnd() async throws {
    let h = try await Harness()
    try await heardBefore(h, a, "legends-s1-e01")
    h.engine.sleepTimer.set(.endOfStory)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(100), .ended)
    #expect(h.engine.current?.id == "legends-s1-e01")
    #expect(await h.engine.continueTarget()?.episode.id == "legends-s1-e02")
  }

  /// Someone joins past 90%: a new recorder, but still the play-through `a` was credited in.
  @Test func continueMovesOnWhenTheListenersChangedAfterTheListenWasCredited() async throws {
    let h = try await Harness()
    let index = try #require(h.catalog.index)
    let duration = try #require(index.episode("legends-s1-e01")).durationSec
    h.engine.sleepTimer.set(.endOfStory)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a, b], reason: .userSelected)
    h.player.currentTime = duration * 0.95
    await h.send(.time(duration * 0.95))
    await h.engine.changeListeners([a])
    await h.send(.ended)
    #expect(try await h.listens(a, "legends-s1-e01") == 1)
    #expect(await h.engine.continueTarget()?.episode.id == "legends-s1-e02")
  }

  @Test func resumingAStoryMakesItTheLastPlayedAgain() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    h.player.currentTime = 40
    await h.engine.pause()
    // Synced in meanwhile: the iPad played another story, after this one was started here.
    let started = try #require(await h.store.state(profileId: a)).updatedAt
    try await h.store.upsert(
      ProfileState(
        profileId: a, lastEpisodeId: "legends-s1-e02", updatedAt: started + 1, deviceId: "ipad"))
    #expect(await h.engine.continueTarget()?.episode.id == "legends-s1-e02")
    await h.engine.resume()
    let target = try #require(await h.engine.continueTarget())
    #expect(target.episode.id == "legends-s1-e01")
    #expect(target.position == 40)
  }

  // MARK: - Serialization regressions

  @Test func twoQuickNextTapsAdvanceTwice() async throws {
    let gate = Gate()
    let h = try await Harness(files: FakeFiles(gates: ["legends-s1-e02": gate]))
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    let first = Task { await h.engine.next() }
    await gate.arrived()
    let second = Task { await h.engine.next() }
    await settle()
    await gate.release()
    await first.value
    await second.value
    #expect(h.engine.current?.id == "legends-s2-e01")
    #expect(h.player.loads.count == 3)
    #expect(h.engine.isPlaying)
  }

  @Test func nextDuringRecorderInitAdvancesTwice() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.store.stateGate.close()
    let first = Task { await h.engine.next() }
    await h.store.stateGate.arrived()
    let second = Task { await h.engine.next() }
    await settle()
    await h.store.stateGate.release()
    await first.value
    await second.value
    #expect(h.engine.current?.id == "legends-s2-e01")
    #expect(h.player.loads.map(\.url.lastPathComponent) == ["e01.m4a", "e02.m4a", "e01.mp3"])
  }

  @Test func endedDuringPendingUserStartLetsUserPickWin() async throws {
    let gate = Gate()
    let h = try await Harness(files: FakeFiles(gates: ["tales-s1-e01": gate]))
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    let pick = Task {
      await h.engine.play(episodeId: "tales-s1-e01", listeners: [a], reason: .userSelected)
    }
    await gate.arrived()
    h.player.currentTime = 900
    h.emit(.ended)
    await settle()
    await gate.release()
    await pick.value
    await h.drain()
    #expect(h.engine.current?.id == "tales-s1-e01")
    #expect(h.player.loads.count == 2)
    #expect(h.engine.isPlaying)
    #expect(try await h.listens(a, "legends-s1-e01") == 1)
  }

  @Test func supersededStartWhoseSuccessorFailsKeepsPlaying() async throws {
    let gate = Gate()
    let local = URL(fileURLWithPath: "/tmp/x.m4a")
    let h = try await Harness(
      contentEndpoint: nil,
      files: FakeFiles(
        files: ["legends-s1-e01": local, "legends-s1-e02": local],
        gates: ["legends-s1-e02": gate]))
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    let pickB = Task {
      await h.engine.play(episodeId: "legends-s1-e02", listeners: [a], reason: .userSelected)
    }
    await gate.arrived()
    let pickC = Task {
      await h.engine.play(episodeId: "tales-s1-e01", listeners: [a], reason: .userSelected)
    }
    await settle()
    await gate.release()
    await pickB.value
    await pickC.value
    #expect(h.engine.current?.id == "legends-s1-e02")
    #expect(h.engine.isPlaying)
    #expect(h.engine.lastError == "This story isn't downloaded yet.")
    await h.send(.time(800))
    #expect(try await h.listens(a, "legends-s1-e02") == 1)
  }

  @Test func changeListenersDuringPendingStartAppliesToNewStory() async throws {
    let gate = Gate()
    let h = try await Harness(files: FakeFiles(gates: ["legends-s1-e02": gate]))
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    let advance = Task { await h.engine.next() }
    await gate.arrived()
    let change = Task { await h.engine.changeListeners([b]) }
    await settle()
    await gate.release()
    await advance.value
    await change.value
    #expect(h.engine.current?.id == "legends-s1-e02")
    #expect(h.engine.listeners == [b])
    #expect(try await h.store.state(profileId: b)?.lastEpisodeId == "legends-s1-e02")
    await h.send(.time(800))
    #expect(try await h.listens(b, "legends-s1-e02") == 1)
    #expect(try await h.listens(a, "legends-s1-e02") == 0)
  }

  @Test func endedDuringChangeListenersFinishesOnceForLiveSet() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    h.player.currentTime = 100
    await h.store.stateGate.close()
    let change = Task { await h.engine.changeListeners([b]) }
    await h.store.stateGate.arrived()
    h.emit(.ended)
    await settle()
    await h.store.stateGate.release()
    await change.value
    await h.drain()
    #expect(try await h.listens(b, "legends-s1-e01") == 1)
    #expect(try await h.listens(a, "legends-s1-e01") == 0)
    #expect(h.engine.current?.id == "legends-s1-e02")
    #expect(h.engine.listeners == [b])
  }

  @Test func sleepTimerFiringDuringStartPausesAfterIt() async throws {
    let gate = Gate()
    let h = try await Harness(files: FakeFiles(gates: ["legends-s1-e02": gate]))
    h.engine.sleepTimer.set(.minutes(15))
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    let advance = Task { await h.engine.next() }
    await gate.arrived()
    let fire = Task { await h.scheduler.fireLast() }
    await settle()
    await gate.release()
    await advance.value
    await fire.value
    #expect(h.engine.current?.id == "legends-s1-e02")
    #expect(!h.engine.isPlaying)
    #expect(!h.player.isPlaying)
  }

  @Test func emptyListenersSetsError() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [], reason: .userSelected)
    #expect(h.engine.lastError == "Tap who's listening first.")
    #expect(h.player.loads.isEmpty)
    await h.engine.changeListeners([])
    #expect(h.engine.lastError == "Tap who's listening first.")
  }
}

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct PlaybackEngineStopTests {
  @Test func stopSavesThePlaceAndUnloads() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(100))
    await h.engine.stop()
    #expect(try await h.saved(a, "legends-s1-e01") == 100)
    #expect(h.engine.current == nil)
    #expect(!h.engine.isPlaying && !h.player.isPlaying)
    #expect(h.engine.listeners.isEmpty)
    // Nothing is recorded afterwards: late events are stale and resume has nothing to play.
    h.player.currentTime = 200
    await h.engine.resume()
    await h.engine.flush()
    #expect(!h.player.isPlaying)
    #expect(try await h.saved(a, "legends-s1-e01") == 100)
  }
}

extension PlaybackEngineStopTests {
  @Test func unloadSavesThePlaceButKeepsListenersForContinue() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(100))
    await h.engine.unload()
    #expect(try await h.saved(a, "legends-s1-e01") == 100)
    #expect(h.engine.current == nil)
    #expect(!h.engine.isPlaying && !h.player.isPlaying)
    #expect(h.engine.listeners == [a])
    let target = try #require(await h.engine.continueTarget())
    #expect(target.episode.id == "legends-s1-e01")
    #expect(target.position == 100)
    h.player.currentTime = 200
    await h.engine.flush()
    #expect(try await h.saved(a, "legends-s1-e01") == 100)
  }
}

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct PlaybackEngineLocalPlayerTests {
  @Test func failureFromAPlayerThatForgotItsPlaceKeepsTheLastKnownOne() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(42))
    h.player.currentTime = 0
    await h.send(.failed("boom"))
    #expect(try await h.saved(a, "legends-s1-e01") == 42)
    #expect(h.engine.lastError == PlaybackEngine.playbackFailedMessage)
  }

  @Test func localPlayerFollowsLocalHandovers() async throws {
    let h = try await Harness()
    #expect(h.engine.localPlayer === h.player)
    let speaker = FakeAudioPlayer()
    await h.engine.switchPlayer(to: speaker, kind: .remote)
    #expect(h.engine.localPlayer === h.player)
    let other = FakeAudioPlayer()
    await h.engine.switchPlayer(to: other, kind: .local)
    #expect(h.engine.localPlayer === other)
  }

  @Test func replacingTheLocalPlayerWhileCastingOnlyRecordsIt() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    let speaker = FakeAudioPlayer()
    await h.engine.switchPlayer(to: speaker, kind: .remote)
    let fresh = FakeAudioPlayer()
    await h.engine.replaceLocalPlayer(fresh)
    #expect(h.engine.localPlayer === fresh)
    #expect(h.engine.player === speaker)
    #expect(h.engine.isPlaying)
    #expect(fresh.loads.isEmpty)
  }
}

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct PlaybackEnginePlayStateTests {
  @Test func receiverPauseStopsTheEngineAndSavesThePlace() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(42))
    let pauses = h.player.pauseCount
    await h.send(.playState(false))
    #expect(!h.engine.isPlaying)
    #expect(h.engine.isLoaded)
    #expect(h.player.pauseCount == pauses)  // the player paused itself
    #expect(try await h.saved(a, "legends-s1-e01") == 42)
  }

  @Test func receiverPlayMarksPlayingWithoutRecording() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(42), .playState(false))
    let before = await h.outbox.appended.count
    let plays = h.player.playCount
    await h.send(.playState(true))
    #expect(h.engine.isPlaying)
    #expect(h.player.playCount == plays)
    #expect(await h.outbox.appended.count == before)
  }

  @Test func playStateWithoutAChangeOrAfterTheEndDoesNothing() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(42))
    let before = await h.outbox.appended.count
    await h.send(.playState(true))
    #expect(h.engine.isPlaying)
    #expect(await h.outbox.appended.count == before)
    await h.engine.stop()
    await h.send(.playState(true))
    #expect(!h.engine.isPlaying)
  }
}

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct PlaybackEngineListenCreditTests {
  func listenOps(_ h: Harness) async throws -> Int {
    try await h.outbox.pending(limit: .max).filter {
      if case .listen = $0.op { true } else { false }
    }.count
  }

  @Test func listenerJoiningPastNinetyPercentCreditsEachListenerOnce() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(855))  // 95%: a is credited
    #expect(try await h.listens(a, "legends-s1-e01") == 1)
    await h.engine.changeListeners([a, b])
    await h.send(.time(880), .ended)
    #expect(try await h.listens(a, "legends-s1-e01") == 1)
    #expect(try await h.listens(b, "legends-s1-e01") == 1)  // ruled: the joiner heard the end
    #expect(try await listenOps(h) == 2)
  }

  @Test func listenerWhoLeavesAndRejoinsIsCreditedOnce() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(855))  // 95%: a is credited
    await h.engine.changeListeners([b])
    await h.engine.changeListeners([a, b])
    await h.send(.time(880), .ended)
    #expect(try await h.listens(a, "legends-s1-e01") == 1)
    #expect(try await h.listens(b, "legends-s1-e01") == 1)
  }

  @Test func newPlayThroughCreditsAgain() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(855), .ended)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .startOver)
    await h.send(.time(855))
    await h.engine.changeListeners([a, b])
    #expect(try await h.listens(a, "legends-s1-e01") == 2)
  }

  @Test func resumingAfterAFailurePastNinetyPercentDoesNotCreditAgain() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(855))  // 95%: a is credited
    await h.send(.failed("network"))
    await h.engine.resume()  // same story, same play-through, from the saved place
    #expect(h.player.loads.last?.startAt == 855)
    await h.send(.time(880), .ended)
    #expect(try await h.listens(a, "legends-s1-e01") == 1)
    #expect(try await listenOps(h) == 1)
  }

  @Test func resumingAfterAFailedHandoverPastNinetyPercentDoesNotCreditAgain() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(855))
    let speaker = FakeAudioPlayer()
    speaker.loadError = URLError(.cannotConnectToHost)
    #expect(await h.engine.switchPlayer(to: speaker, kind: .remote) == false)
    speaker.loadError = nil
    await h.engine.resume()
    #expect(speaker.loads.last?.startAt == 855)
    speaker.emit(.ended)
    await speaker.drain()
    #expect(try await h.listens(a, "legends-s1-e01") == 1)
  }

  @Test func choosingTheStoryAgainAfterItEndedIsANewPlayThrough() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(855), .failed("network"))
    await h.engine.play(episodeId: "legends-s1-e02", listeners: [a], reason: .userSelected)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .startOver)
    await h.send(.time(880), .ended)
    #expect(try await h.listens(a, "legends-s1-e01") == 2)
  }

  @Test func sameListenerSetIsANoOp() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a, b], reason: .userSelected)
    await h.send(.time(855))
    let before = await h.outbox.appended.count
    await h.engine.changeListeners([a, b])
    await h.engine.changeListeners([b, a])
    #expect(await h.outbox.appended.count == before)  // no new recorder
    await h.send(.ended)
    #expect(try await h.listens(a, "legends-s1-e01") == 1)
    #expect(try await h.listens(b, "legends-s1-e01") == 1)
  }

  @Test func nextPastNinetyPercentFinishesTheStory() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(873))  // 97%
    await h.engine.next()
    #expect(h.engine.current?.id == "legends-s1-e02")
    #expect(try await h.saved(a, "legends-s1-e01") == 0)
    #expect(try await h.listens(a, "legends-s1-e01") == 1)
  }

  @Test func stopPastNinetyPercentFinishesTheStory() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(873))
    await h.engine.stop()
    #expect(try await h.saved(a, "legends-s1-e01") == 0)
    #expect(try await h.listens(a, "legends-s1-e01") == 1)
  }

  @Test func nextBeforeNinetyPercentKeepsThePlace() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(800))
    await h.engine.next()
    #expect(try await h.saved(a, "legends-s1-e01") == 800)
    #expect(try await h.listens(a, "legends-s1-e01") == 0)
  }
}

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct PlaybackEngineQueueTests {
  @Test func commandsKnowTheyAreRunning() async throws {
    let h = try await Harness()
    var seen: Bool?
    var spawnedSaw: Bool?
    var spawned: Task<Void, Never>?
    let engine = h.engine
    h.player.onLoad = {
      seen = engine.isInsideRunningCommand
      // A task the command merely starts (like an observation callback's) is not the
      // command: it may queue and await commands without tripping the DEBUG assertion.
      spawned = Task { @MainActor in
        spawnedSaw = engine.isInsideRunningCommand
        await engine.flush()
      }
    }
    #expect(!h.engine.isInsideRunningCommand)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await spawned?.value
    #expect(seen == true)
    #expect(spawnedSaw == false)
    #expect(!h.engine.isInsideRunningCommand)
  }

  @Test func repeatedIdenticalErrorsBumpTheErrorCount() async throws {
    let h = try await Harness()
    #expect(h.engine.errorCount == 0)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [], reason: .userSelected)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [], reason: .userSelected)
    #expect(h.engine.lastError == PlaybackEngine.noListenersMessage)
    #expect(h.engine.errorCount == 2)
  }
}

/// `InMemoryOutbox` that also keeps every op appended (before compaction).
actor JournalOutbox: Outbox {
  private let inner = InMemoryOutbox()
  private(set) var appended: [SyncOp] = []
  /// Writes made: one per `append`, one per `append(contentsOf:)` (a transaction each, in the
  /// app's SwiftData outbox).
  private(set) var writes = 0
  func append(_ op: SyncOp) async throws {
    writes += 1
    appended.append(op)
    try await inner.append(op)
  }
  func append(contentsOf ops: [SyncOp]) async throws {
    writes += 1
    appended += ops
    for op in ops { try await inner.append(op) }
  }
  func pending(limit: Int) async throws -> [(seq: Int, op: SyncOp)] {
    try await inner.pending(limit: limit)
  }
}

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct PlaybackEngineDeviceIdTests {
  final class Box { var id = "one" }

  /// Every op appended, in order (the outbox itself compacts superseded progress and state).
  func ids(_ h: Harness) async throws -> [String] {
    await h.outbox.appended.map(\.deviceId)
  }

  @Test func inFlightRecorderKeepsItsIdAndNextOneUsesTheNewId() async throws {
    let box = Box()
    let h = try await Harness(deviceId: { box.id })
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(100))
    await h.engine.flush()
    let before = try await ids(h)
    #expect(!before.isEmpty)
    #expect(Set(before) == ["one"])

    box.id = "two"  // paired mid-play: the live recorder must not switch
    await h.send(.time(200))
    await h.engine.flush()
    #expect(Set(try await ids(h)) == ["one"])

    await h.engine.unload()
    let countAfterStop = try await ids(h).count
    await h.engine.play(episodeId: "legends-s1-e02", listeners: [a], reason: .startOver)
    await h.send(.time(50))
    await h.engine.flush()
    let all = try await ids(h)
    #expect(all.count > countAfterStop)
    #expect(Set(all[..<countAfterStop]) == ["one"])
    #expect(Set(all[countAfterStop...]) == ["two"])
  }

  @Test func listenerChangeAfterIdChangeStartsRecorderWithNewId() async throws {
    let box = Box()
    let h = try await Harness(deviceId: { box.id })
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(100))
    await h.engine.flush()
    let countBefore = try await ids(h).count
    box.id = "two"
    await h.engine.changeListeners([a, b])  // fresh play-through => fresh recorder
    await h.send(.time(150))
    await h.engine.flush()
    let all = try await ids(h)
    #expect(Set(all[..<countBefore]) == ["one"])
    // The outgoing recorder saves the old set's place with its own id ("one"); the fresh
    // recorder for the new listener set uses the new id. SyncEngine rewrites foreign ids
    // before upload, so a mixed play-through is accepted.
    #expect(all.count > countBefore)
    #expect(all.last == "two")
    #expect(all[countBefore...].contains("two"))
  }
}

@Suite struct AVQueueAudioPlayerFailureTests {
  @Test func mediaServicesResetIsReportedAsLostNotFailed() {
    // AVErrorMediaServicesWereReset (iOS only as a Swift constant).
    let reset = NSError(domain: AVFoundationErrorDomain, code: -11819)
    #expect(AVQueueAudioPlayer.event(forFailure: reset) == .mediaServicesLost)
    let other = NSError(domain: NSURLErrorDomain, code: -1009)
    #expect(AVQueueAudioPlayer.event(forFailure: other) == .failed("NSURLErrorDomain -1009"))
    #expect(AVQueueAudioPlayer.event(forFailure: nil) == .failed("unknown"))
  }
}
