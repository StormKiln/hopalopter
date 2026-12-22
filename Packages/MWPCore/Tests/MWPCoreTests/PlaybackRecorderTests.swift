import Foundation
import MWPCore
import Testing

private final class FakeClock: WallClock, @unchecked Sendable {
  private let lock = NSLock()
  private var current: Date
  init(_ start: Double = 1000) { current = Date(timeIntervalSince1970: start) }
  func now() -> Date { lock.withLock { current } }
  func set(_ seconds: Double) { lock.withLock { current = Date(timeIntervalSince1970: seconds) } }
}

private struct Boom: Error {}

/// Wraps `InMemoryOutbox` with failure and interleaving injection.
private actor RecordingOutbox: Outbox {
  private let inner = InMemoryOutbox()
  var yields = false
  var failFirstListen = false
  /// Every op appended, before the outbox compacts superseded ones.
  private(set) var appended: [SyncOp] = []
  var ops: [SyncOp] {
    get async { ((try? await inner.pending(limit: .max)) ?? []).map(\.op) }
  }
  func setYields(_ v: Bool) { yields = v }
  func setFailFirstListen(_ v: Bool) { failFirstListen = v }
  func append(_ op: SyncOp) async throws {
    if yields { await Task.yield() }
    if failFirstListen, case .listen = op {
      failFirstListen = false
      throw Boom()
    }
    appended.append(op)
    try await inner.append(op)
  }
  /// Batches written (`append(contentsOf:)`): one per save, however many listeners.
  private(set) var batches: [[SyncOp]] = []
  func append(contentsOf ops: [SyncOp]) async throws {
    batches.append(ops)
    for op in ops { try await append(op) }
  }
}

/// Counts the store's progress writes: one batch per save.
private actor CountingStore: FamilyStore {
  private let inner = InMemoryFamilyStore()
  private(set) var progressBatches = 0
  private(set) var singleProgressWrites = 0
  func profiles() async throws -> [Profile] { try await inner.profiles() }
  func upsert(_ p: Profile) async throws { try await inner.upsert(p) }
  func progress(profileId: String, episodeId: String) async throws -> EpisodeProgress? {
    try await inner.progress(profileId: profileId, episodeId: episodeId)
  }
  func upsert(_ p: EpisodeProgress) async throws {
    singleProgressWrites += 1
    try await inner.upsert(p)
  }
  func upsert(_ ps: [EpisodeProgress]) async throws {
    progressBatches += 1
    try await inner.upsert(ps)
  }
  func state(profileId: String) async throws -> ProfileState? {
    try await inner.state(profileId: profileId)
  }
  func upsert(_ s: ProfileState) async throws { try await inner.upsert(s) }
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

private func makeEpisode(duration: Double) -> Episode {
  Episode(
    id: "e900", seasonId: "s1", number: 1, title: "T", durationSec: duration,
    audioPath: "a.m4a", format: .m4a, sizeBytes: 1, sha256: "x", order: 1)
}

private struct Rig {
  let store = InMemoryFamilyStore()
  let outbox = RecordingOutbox()
  let clock = FakeClock()
  let episode: Episode

  init(duration: Double = 900) { episode = makeEpisode(duration: duration) }

  func recorder(_ listeners: [String] = ["p1"], alreadyCredited: Set<String> = []) async throws
    -> PlaybackRecorder
  {
    try await PlaybackRecorder(
      episode: episode, listeners: listeners, deviceId: "d1", store: store, outbox: outbox,
      clock: clock, alreadyCredited: alreadyCredited)
  }
}

@Suite struct PlaybackRecorderTests {
  @Test func emptyListenersThrows() async {
    let rig = Rig()
    await #expect(throws: RecorderError.noListeners) { _ = try await rig.recorder([]) }
  }

  @Test func duplicateListenersDeduped() async throws {
    let rig = Rig()
    let r = try await rig.recorder(["p1", "p1"])
    try await r.tick(position: 1)
    let ops = await rig.outbox.ops
    #expect(ops.count == 2)  // one state + one progress
  }

  @Test func savesForEveryListenerThrottled() async throws {
    let rig = Rig()
    let r = try await rig.recorder(["p1", "p2"])
    rig.clock.set(1000)
    try await r.tick(position: 0)
    rig.clock.set(1010)
    try await r.tick(position: 10)
    rig.clock.set(1020)
    try await r.tick(position: 20)
    for p in ["p1", "p2"] {
      #expect(try await rig.store.progress(profileId: p, episodeId: "e900")?.positionSec == 20)
    }
    let progressOps = await rig.outbox.appended.filter {
      if case .progress = $0 { true } else { false }
    }
    #expect(progressOps.count == 4)  // 2 saves x 2 listeners
    let pending = await rig.outbox.ops.filter { if case .progress = $0 { true } else { false } }
    #expect(pending.count == 2)  // the outbox keeps only the latest per listener
  }

  /// Battery: a place is saved every 20 s of playback (plus every flush), not every 5 s. Each
  /// save is a database transaction per store, so it is the main cost of playing in the
  /// background after the audio itself.
  @Test func savesAPlaceEvery20SecondsOfTicks() async throws {
    let rig = Rig()
    let r = try await rig.recorder()
    for second in 0...60 {
      rig.clock.set(1000 + Double(second))
      try await r.tick(position: Double(second))
    }
    let saves = await rig.outbox.appended.filter {
      if case .progress = $0 { true } else { false }
    }
    // At 0, 20, 40 and 60 s: four saves in a minute, not thirteen.
    #expect(saves.count == 4)
    #expect(try await rig.store.progress(profileId: "p1", episodeId: "e900")?.positionSec == 60)
  }

  @Test func aSaveWritesEveryListenerInOneBatch() async throws {
    let store = CountingStore()
    let outbox = RecordingOutbox()
    let clock = FakeClock()
    let r = try await PlaybackRecorder(
      episode: makeEpisode(duration: 900), listeners: ["p1", "p2", "p3"], deviceId: "d1",
      store: store, outbox: outbox, clock: clock)
    try await r.flush(position: 42)
    #expect(await store.progressBatches == 1)
    #expect(await store.singleProgressWrites == 0)  // never one listener at a time
    let batches = await outbox.batches
    #expect(batches.count == 1)
    #expect(batches.first?.count == 3)
    for p in ["p1", "p2", "p3"] {
      #expect(try await store.progress(profileId: p, episodeId: "e900")?.positionSec == 42)
    }
  }

  @Test func throttledTickDoesNotSave() async throws {
    let rig = Rig()
    let r = try await rig.recorder()
    try await r.tick(position: 0)
    rig.clock.set(1002)
    try await r.tick(position: 2)
    #expect(try await rig.store.progress(profileId: "p1", episodeId: "e900")?.positionSec == 0)
  }

  @Test func flushAlwaysSaves() async throws {
    let rig = Rig()
    let r = try await rig.recorder()
    try await r.tick(position: 0)
    rig.clock.set(1001)
    try await r.flush(position: 3)
    #expect(try await rig.store.progress(profileId: "p1", episodeId: "e900")?.positionSec == 3)
  }

  @Test func listenRecordedOnceAcrossScrubbing() async throws {
    let rig = Rig()
    let r = try await rig.recorder()
    try await r.tick(position: 820)
    try await r.tick(position: 100)
    try await r.tick(position: 850)
    try await r.finished()
    #expect(try await rig.store.listenCount(profileId: "p1", episodeId: "e900") == 1)
    #expect(try await rig.store.progress(profileId: "p1", episodeId: "e900")?.positionSec == 0)
  }

  @Test func newRecorderIsNewPlayThrough() async throws {
    let rig = Rig()
    for _ in 0..<2 {
      let r = try await rig.recorder()
      try await r.finished()
    }
    #expect(try await rig.store.listenCount(profileId: "p1", episodeId: "e900") == 2)
  }

  @Test func concurrentTickAndFinishedCreditOnce() async throws {
    let rig = Rig()
    await rig.outbox.setYields(true)
    let r = try await rig.recorder(["p1", "p2"])
    async let a: Void = r.tick(position: 850)
    async let b: Void = r.finished()
    _ = try await (a, b)
    for p in ["p1", "p2"] {
      #expect(try await rig.store.listenCount(profileId: p, episodeId: "e900") == 1)
    }
    let listens = await rig.outbox.ops.filter { if case .listen = $0 { true } else { false } }
    #expect(listens.count == 2)
  }

  @Test func frozenClockFinishedStillResetsToZero() async throws {
    let rig = Rig()
    let r = try await rig.recorder()
    try await r.tick(position: 500)
    try await r.finished()
    #expect(try await rig.store.progress(profileId: "p1", episodeId: "e900")?.positionSec == 0)
    let last = await rig.outbox.ops.last { if case .progress = $0 { true } else { false } }
    guard case .progress(let p)? = last else {
      Issue.record("no progress op")
      return
    }
    #expect(p.positionSec == 0)
  }

  @Test func retryAfterOutboxFailureReusesListenId() async throws {
    let rig = Rig()
    let r = try await rig.recorder()
    await rig.outbox.setFailFirstListen(true)
    await #expect(throws: Boom.self) { try await r.tick(position: 850) }
    try await r.finished()
    #expect(try await rig.store.listenCount(profileId: "p1", episodeId: "e900") == 1)
    let listens = await rig.outbox.ops.compactMap { op -> ListenEvent? in
      if case .listen(let l) = op { l } else { nil }
    }
    #expect(listens.count == 1)
    #expect(listens[0].profileId == "p1")
  }

  @Test func backwardsClockStillSaves() async throws {
    let rig = Rig()
    let r = try await rig.recorder()
    rig.clock.set(1000)
    try await r.tick(position: 1)
    rig.clock.set(500)
    try await r.tick(position: 2)
    rig.clock.set(400)
    try await r.flush(position: 3)
    #expect(try await rig.store.progress(profileId: "p1", episodeId: "e900")?.positionSec == 3)
    let stamps = await rig.outbox.ops.map { op -> Date in
      switch op {
      case .state(let s): s.updatedAt
      case .progress(let p): p.updatedAt
      case .listen(let l): l.completedAt
      case .profile(let p): p.updatedAt
      case .favourite(let f): f.updatedAt
      }
    }
    #expect(zip(stamps, stamps.dropFirst()).allSatisfy { $0 < $1 })
  }

  @Test func zeroDurationNeverRecordsListen() async throws {
    let rig = Rig(duration: 0)
    let r = try await rig.recorder()
    try await r.tick(position: 500)
    try await r.finished()
    #expect(try await rig.store.listenCount(profileId: "p1", episodeId: "e900") == 0)
    #expect(try await rig.store.progress(profileId: "p1", episodeId: "e900")?.positionSec == 0)
    #expect(try await rig.store.progress(profileId: "p1", episodeId: "e900") != nil)
  }

  @Test func finishedResetsPositionToZero() async throws {
    let rig = Rig()
    let r = try await rig.recorder()
    try await r.tick(position: 500)
    rig.clock.set(1001)
    try await r.finished()
    #expect(try await rig.store.progress(profileId: "p1", episodeId: "e900")?.positionSec == 0)
  }

  @Test func groupListeningCreditsAll() async throws {
    let rig = Rig()
    let r = try await rig.recorder(["p1", "p2"])
    try await r.tick(position: 850)
    for p in ["p1", "p2"] {
      #expect(try await rig.store.listenCount(profileId: p, episodeId: "e900") == 1)
      #expect(try await rig.store.state(profileId: p)?.lastEpisodeId == "e900")
    }
  }

  @Test func everyWriteHitsOutbox() async throws {
    let rig = Rig()
    let r = try await rig.recorder(["p1", "p2"])
    try await r.tick(position: 850)
    let ops = await rig.outbox.ops
    var states: [String] = []
    var progress: [String] = []
    var listens: [String] = []
    for op in ops {
      switch op {
      case .state(let s): states.append(s.profileId)
      case .progress(let p): progress.append(p.profileId)
      case .listen(let l): listens.append(l.profileId)
      case .profile: Issue.record("unexpected profile op")
      case .favourite: Issue.record("unexpected favourite op")
      }
    }
    #expect(states == ["p1", "p2"])
    #expect(progress == ["p1", "p2"])
    #expect(listens == ["p1", "p2"])
  }

  @Test func finishedIsTerminalForTickAndFlush() async throws {
    let rig = Rig()
    let r = try await rig.recorder()
    try await r.finished()
    let before = await rig.outbox.ops.count
    rig.clock.set(2000)
    try await r.flush(position: 900)
    try await r.tick(position: 899)
    #expect(try await rig.store.progress(profileId: "p1", episodeId: "e900")?.positionSec == 0)
    #expect(await rig.outbox.ops.count == before)
    #expect(try await rig.store.listenCount(profileId: "p1", episodeId: "e900") == 1)
  }

  @Test func finishedRetryCompletesWithoutRerecording() async throws {
    let rig = Rig()
    let r = try await rig.recorder()
    await rig.outbox.setFailFirstListen(true)
    await #expect(throws: Boom.self) { try await r.finished() }
    try await r.finished()
    try await r.finished()
    #expect(try await rig.store.listenCount(profileId: "p1", episodeId: "e900") == 1)
    #expect(try await rig.store.progress(profileId: "p1", episodeId: "e900")?.positionSec == 0)
    let progressOps = await rig.outbox.ops.filter { if case .progress = $0 { true } else { false } }
    #expect(progressOps.count == 1)
  }

  @Test func nonFinitePositionsAreIgnored() async throws {
    let rig = Rig()
    let r = try await rig.recorder()
    let before = await rig.outbox.ops.count
    try await r.tick(position: .nan)
    try await r.tick(position: .infinity)
    try await r.flush(position: -.infinity)
    try await r.flush(position: .nan)
    #expect(try await rig.store.progress(profileId: "p1", episodeId: "e900") == nil)
    #expect(try await rig.store.listenCount(profileId: "p1", episodeId: "e900") == 0)
    #expect(await rig.outbox.ops.count == before)
  }

  @Test func positionsAreClamped() async throws {
    let rig = Rig()
    let r = try await rig.recorder()
    try await r.tick(position: -5)
    #expect(try await rig.store.progress(profileId: "p1", episodeId: "e900")?.positionSec == 0)
    rig.clock.set(1100)
    try await r.tick(position: 2000)
    #expect(try await rig.store.progress(profileId: "p1", episodeId: "e900")?.positionSec == 900)
  }

  @Test func zeroDurationClampsOnlyBelow() async throws {
    let rig = Rig(duration: 0)
    let r = try await rig.recorder()
    try await r.tick(position: 2000)
    #expect(try await rig.store.progress(profileId: "p1", episodeId: "e900")?.positionSec == 2000)
    rig.clock.set(1100)
    try await r.flush(position: -1)
    #expect(try await rig.store.progress(profileId: "p1", episodeId: "e900")?.positionSec == 0)
  }

  @Test func alreadyCreditedListenersGetNoNewListen() async throws {
    let rig = Rig()
    let r = try await rig.recorder(["p1", "p2"], alreadyCredited: ["p1"])
    try await r.flush(position: 850)
    try await r.finished()
    #expect(try await rig.store.listenCount(profileId: "p1", episodeId: "e900") == 0)
    #expect(try await rig.store.listenCount(profileId: "p2", episodeId: "e900") == 1)
    let listens = await rig.outbox.ops.filter { if case .listen = $0 { true } else { false } }
    #expect(listens.count == 1)
    // Progress is still saved for everyone.
    #expect(try await rig.store.progress(profileId: "p1", episodeId: "e900")?.positionSec == 0)
  }

  @Test func allAlreadyCreditedRecordsNoListenOnFinish() async throws {
    let rig = Rig()
    let r = try await rig.recorder(["p1"], alreadyCredited: ["p1", "stranger"])
    try await r.finished()
    #expect(try await rig.store.listenCount(profileId: "p1", episodeId: "e900") == 0)
    #expect(try await rig.store.progress(profileId: "p1", episodeId: "e900")?.positionSec == 0)
  }

  @Test func creditedListenersReportsWhoWasCredited() async throws {
    let rig = Rig()
    let r = try await rig.recorder(["p1", "p2"], alreadyCredited: ["p2"])
    #expect(await r.creditedListeners == ["p2"])
    #expect(await r.hasCreditedListen == false)
    try await r.tick(position: 850)
    #expect(await r.creditedListeners == ["p1", "p2"])
    #expect(await r.hasCreditedListen)
  }

  @Test func aCreditedListenersPlayThroughKeepsItsStartTime() async throws {
    let rig = Rig()
    _ = try await rig.recorder(["p1"])
    rig.clock.set(1800)
    _ = try await rig.recorder(["p1", "p2"], alreadyCredited: ["p1"])
    let p1 = try await rig.store.state(profileId: "p1")
    let p2 = try await rig.store.state(profileId: "p2")
    #expect(p1?.updatedAt == Date(timeIntervalSince1970: 1000))
    #expect(p2?.updatedAt == Date(timeIntervalSince1970: 1800))
  }

  @Test func resumingWritesTheStateOnlyWhenAnotherStoryTookItsPlace() async throws {
    let rig = Rig()
    let r = try await rig.recorder(["p1", "p2"])
    #expect(try await r.resumed() == false)
    try await rig.store.upsert(
      ProfileState(
        profileId: "p1", lastEpisodeId: "other",
        updatedAt: Date(timeIntervalSince1970: 1500), deviceId: "ipad"))
    rig.clock.set(2000)
    #expect(try await r.resumed())
    #expect(try await rig.store.state(profileId: "p1")?.lastEpisodeId == "e900")
    let states = await rig.outbox.appended.filter { if case .state = $0 { true } else { false } }
    #expect(states.count == 3)  // two at the start, one for p1 on resuming
  }

  /// Restamping would put the start after the listen, and the finished story would be offered
  /// again (`PlaybackRules.isFinished`).
  @Test func resumingAfterTheListenWasCreditedLeavesTheStateAlone() async throws {
    let rig = Rig()
    let r = try await rig.recorder(["p1"])
    rig.clock.set(1800)
    try await r.flush(position: 850)  // past 90%: credited
    let other = ProfileState(
      profileId: "p1", lastEpisodeId: "other",
      updatedAt: Date(timeIntervalSince1970: 1900), deviceId: "ipad")
    try await rig.store.upsert(other)
    rig.clock.set(2000)
    #expect(try await r.resumed() == false)
    #expect(try await rig.store.state(profileId: "p1") == other)
  }
}
