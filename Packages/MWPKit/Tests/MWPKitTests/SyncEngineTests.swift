import Foundation
import MWPCore
import Testing

@testable import MWPKit

// MARK: Test doubles

final class MemoryCredentialsStore: SyncCredentialsStoring, @unchecked Sendable {
  private let lock = NSLock()
  private var state: SyncCredentialsLoad
  private var failSaves = 0
  private var failSaveNumber: Int?
  private var _saves = 0

  init(_ state: SyncCredentialsLoad = .notPaired) { self.state = state }
  convenience init(_ c: SyncCredentials) { self.init(.paired(c)) }

  func load() -> SyncCredentialsLoad { lock.withLock { state } }
  func save(_ c: SyncCredentials) throws {
    try lock.withLock {
      if let n = failSaveNumber {
        failSaveNumber = n > 1 ? n - 1 : nil
        if n == 1 { throw SyncCredentialsStoreError.writeFailed }
      }
      if failSaves > 0 {
        failSaves -= 1
        throw SyncCredentialsStoreError.writeFailed
      }
      _saves += 1
      state = .paired(c)
    }
  }
  func clear() { lock.withLock { state = .notPaired } }

  func failNextSaves(_ n: Int) { lock.withLock { failSaves = n } }
  /// The `n`th save from now (1 is the next one) fails; the others succeed.
  func failSave(number n: Int) { lock.withLock { failSaveNumber = n } }
  func set(_ s: SyncCredentialsLoad) { lock.withLock { state = s } }
  var saves: Int { lock.withLock { _saves } }
  var current: SyncCredentials? {
    if case .paired(let c) = load() { return c }
    return nil
  }
}

/// `InMemoryOutbox` whose `rewriteDeviceId` can be made to fail.
private actor FlakyOutbox: SyncOutbox {
  let inner = InMemoryOutbox()
  var rewriteFailures = 0
  private(set) var rewriteCalls = 0

  /// Appended right after the next successful rewrite: an op racing the rewrite.
  var appendAfterRewrite: SyncOp?

  func setRewriteFailures(_ n: Int) { rewriteFailures = n }
  func setAppendAfterRewrite(_ op: SyncOp) { appendAfterRewrite = op }
  func append(_ op: SyncOp) async throws { try await inner.append(op) }
  func pending(limit: Int, holding: Set<String>) async throws -> [(seq: Int, op: SyncOp)] {
    try await inner.pending(limit: limit, holding: holding)
  }
  func acknowledge(through seq: Int, holding: Set<String>) async throws {
    try await inner.acknowledge(through: seq, holding: holding)
  }
  func quarantine(seq: Int) async throws { try await inner.quarantine(seq: seq) }
  func quarantinedCount() async throws -> Int { try await inner.quarantinedCount() }
  func removeAll() async throws { try await inner.removeAll() }
  func rewriteDeviceId(to newId: String) async throws -> Int {
    rewriteCalls += 1
    if rewriteFailures > 0 {
      rewriteFailures -= 1
      throw CocoaError(.fileWriteUnknown)
    }
    let n = try await inner.rewriteDeviceId(to: newId)
    if let op = appendAfterRewrite {
      appendAfterRewrite = nil
      try await inner.append(op)
    }
    return n
  }
}

private actor SleepLog {
  private(set) var durations: [Duration] = []
  func add(_ d: Duration) { durations.append(d) }
}

private actor SyncGate {
  private var open = false
  private var waiters: [CheckedContinuation<Void, Never>] = []
  func wait() async {
    if open { return }
    await withCheckedContinuation { waiters.append($0) }
  }
  func release() {
    open = true
    for w in waiters { w.resume() }
    waiters = []
  }
}

private final class EngineClock: WallClock, @unchecked Sendable {
  let date = Date(timeIntervalSince1970: 1_800_000_000)
  func now() -> Date { date }
}

private let t0 = Date(timeIntervalSince1970: 1_799_990_000)

private func profile(
  _ id: String, _ name: String, at: Date = t0, device: String, kind: ListenerKind = .kid
) -> SyncOp {
  .profile(
    Profile(
      id: id, name: name, avatar: Avatar(symbol: "star", colorHex: "#112233"), sortOrder: 0,
      updatedAt: at, deviceId: device, deleted: false, kind: kind))
}

private func progress(_ ep: String, _ pos: Double, at: Date = t0, device: String) -> SyncOp {
  .progress(
    EpisodeProgress(
      profileId: "ivy", episodeId: ep, positionSec: pos, updatedAt: at, deviceId: device))
}

private func heart(_ ep: String, _ on: Bool = true, at: Date = t0, device: String) -> SyncOp {
  .favourite(
    Favourite(
      profileId: "ivy", episodeId: ep, isFavourite: on, updatedAt: at, deviceId: device))
}

private func listen(_ ep: String, id: UUID = UUID(), device: String) -> SyncOp {
  .listen(ListenEvent(id: id, profileId: "ivy", episodeId: ep, completedAt: t0, deviceId: device))
}

/// One device: credentials, outbox, store and engine wired to a shared fake server.
@MainActor private final class Device {
  let creds: MemoryCredentialsStore
  let outbox: FlakyOutbox
  let store = InMemoryFamilyStore()
  let sleeps = SleepLog()
  let engine: SyncEngine
  var remoteChangeCalls = 0
  var finishedRuns = 0
  var endpoints: [ContentEndpoint] = []
  var paired: [String] = []

  init(
    _ server: FakeSyncServer, creds: SyncCredentialsLoad? = nil, jitter: Double = 1.0,
    outbox: FlakyOutbox = FlakyOutbox()
  ) {
    self.creds = MemoryCredentialsStore(creds ?? .paired(server.device()))
    self.outbox = outbox
    let sleeps = self.sleeps
    engine = SyncEngine(
      api: server.api(), credentials: self.creds, outbox: outbox, store: store,
      clock: EngineClock(), sleeper: { await sleeps.add($0) }, jitter: { jitter })
    engine.onRemoteChanges = { [unowned self] in self.remoteChangeCalls += 1 }
    engine.onRunFinished = { [unowned self] in self.finishedRuns += 1 }
    engine.onAudioKeyChanged = { [unowned self] in self.endpoints.append($0) }
    engine.onPaired = { [unowned self] in self.paired.append($0) }
  }

  var deviceId: String { creds.current!.deviceId }

  /// A local write: store + outbox, like the recorder / profile service.
  func write(_ op: SyncOp) async throws {
    try await store.apply(op)
    try await outbox.append(op)
  }

  func pending() async throws -> [SyncOp] { try await outbox.pending(limit: 10_000).map(\.op) }
}

private func waitUntil(_ cond: @MainActor () -> Bool) async {
  for _ in 0..<2000 where !(await cond()) { try? await Task.sleep(for: .milliseconds(1)) }
}

// MARK: Tests

@MainActor @Suite struct SyncEngineTests {

  @Test func aRunReportsWhenItIsFinishedEvenWithNothingNew() async throws {
    let server = FakeSyncServer()
    let d = Device(server)
    await d.engine.syncNow()
    #expect(d.finishedRuns == 1)
    #expect(d.remoteChangeCalls == 0)
    await d.engine.syncNow()
    #expect(d.finishedRuns == 2)
  }

  @Test func aDeviceThatIsNotPairedStillReportsTheRunFinished() async throws {
    let d = Device(FakeSyncServer(), creds: .notPaired)
    await d.engine.syncNow()
    #expect(d.finishedRuns == 1)
  }

  @Test func theRunIsReportedFinishedAfterTheRemoteChangesWereHandled() async throws {
    let server = FakeSyncServer()
    let a = Device(server)
    let b = Device(server)
    try await a.write(profile("ivy", "Ivy", device: a.deviceId))
    await a.engine.syncNow()
    var order: [String] = []
    b.engine.onRemoteChanges = { order.append("changes") }
    b.engine.onRunFinished = { order.append("finished") }
    await b.engine.syncNow()
    #expect(order == ["changes", "finished"])
  }

  @Test func twoDevicesConverge() async throws {
    let server = FakeSyncServer()
    let a = Device(server)
    let b = Device(server)
    let listenId = UUID()
    try await a.write(profile("ivy", "Ivy", device: a.deviceId))
    try await a.write(progress("ep1", 42, device: a.deviceId))
    try await a.write(listen("ep1", id: listenId, device: a.deviceId))
    await a.engine.syncNow()
    #expect(a.engine.status == .idle(lastSyncedAt: EngineClock().date))
    #expect(try await a.pending().isEmpty)

    await b.engine.syncNow()
    #expect(try await b.store.profiles().map(\.name) == ["Ivy"])
    #expect(try await b.store.progress(profileId: "ivy", episodeId: "ep1")?.positionSec == 42)
    #expect(try await b.store.listenCount(profileId: "ivy", episodeId: "ep1") == 1)
    #expect(b.remoteChangeCalls == 1)

    // B moves on later; A picks it up. A's own older write never wins back.
    try await b.write(progress("ep1", 99, at: t0.addingTimeInterval(5), device: b.deviceId))
    try await b.write(listen("ep1", device: b.deviceId))
    await b.engine.syncNow()
    await a.engine.syncNow()
    #expect(try await a.store.progress(profileId: "ivy", episodeId: "ep1")?.positionSec == 99)
    #expect(try await a.store.listenCount(profileId: "ivy", episodeId: "ep1") == 2)
    #expect(a.remoteChangeCalls == 1)
    await a.engine.syncNow()
    await b.engine.syncNow()
    #expect(try await b.store.progress(profileId: "ivy", episodeId: "ep1")?.positionSec == 99)
    #expect(try await b.store.listenCount(profileId: "ivy", episodeId: "ep1") == 2)
    #expect(a.creds.current?.cursor == b.creds.current?.cursor)
  }

  /// A listener's kind rides on the profile op: it reaches the other device, a later change
  /// replaces it (last-writer-wins with the rest of the profile), and an older one does not.
  @Test func aListenersKindSyncsBetweenTwoDevices() async throws {
    let server = FakeSyncServer()
    let a = Device(server)
    let b = Device(server)
    try await a.write(profile("ivy", "Ivy", device: a.deviceId))
    try await a.write(profile("mum", "Mum", device: a.deviceId, kind: .grownUp))
    await a.engine.syncNow()
    await b.engine.syncNow()
    let byName = Dictionary(
      uniqueKeysWithValues: try await b.store.profiles().map { ($0.name, $0.kind) })
    #expect(byName == ["Ivy": .kid, "Mum": .grownUp])

    // B marks Mum a kid, later: A follows. A's older write does not win back.
    try await b.write(
      profile("mum", "Mum", at: t0.addingTimeInterval(5), device: b.deviceId, kind: .kid))
    await b.engine.syncNow()
    await a.engine.syncNow()
    #expect(try await a.store.profiles().first { $0.id == "mum" }?.kind == .kid)
    try await a.write(
      profile("mum", "Mum", at: t0.addingTimeInterval(1), device: a.deviceId, kind: .grownUp))
    await a.engine.syncNow()
    await b.engine.syncNow()
    #expect(try await b.store.profiles().first { $0.id == "mum" }?.kind == .kid)
  }

  /// A profile from a build (or a backend) from before kinds has none: the listener is a kid.
  @Test func aProfileWithoutAKindFromTheServerIsAKid() async throws {
    let server = FakeSyncServer()
    server.injectRaw(
      ##"{"type":"profile","data":{"id":"old","name":"Old","avatar":{"symbol":"star","colorHex":"#112233"},"sortOrder":0,"updatedAt":"2026-12-07T19:00:00.000Z","deviceId":"00000000-0000-4000-8000-000000000000","deleted":false}}"##
    )
    server.injectRaw(
      ##"{"type":"profile","data":{"id":"new","name":"New","avatar":{"symbol":"star","colorHex":"#112233"},"sortOrder":1,"updatedAt":"2026-12-07T19:00:00.000Z","deviceId":"00000000-0000-4000-8000-000000000000","deleted":false,"kind":"teen"}}"##
    )
    let d = Device(server)
    await d.engine.syncNow()
    #expect(try await d.store.profiles().map(\.name) == ["Old", "New"])
    // A kind this build does not know is kept as written, and is not a grown-up.
    #expect(try await d.store.profiles().map(\.kind.rawValue) == ["kid", "teen"])
    #expect(try await d.store.profiles().map(\.kind.isGrownUp) == [false, false])
    #expect(d.engine.skippedChanges == 0)
  }

  /// A device that read a profile on the old build stored it without its kind and went past the
  /// op. On the first launch after the upgrade it reads the family's changes again, and the same
  /// write, now carrying its kind, restores it.
  @Test func theOneTimeRereadRestoresAKindTheOldBuildDropped() async throws {
    let server = FakeSyncServer()
    let a = Device(server)
    try await a.write(profile("mum", "Mum", device: a.deviceId, kind: .grownUp))
    await a.engine.syncNow()
    let b = Device(server)
    // B on the old build: the profile without its kind, and the cursor past the op.
    try await b.store.apply(profile("mum", "Mum", device: a.deviceId))
    var past = try #require(b.creds.current)
    past.cursor = try #require(a.creds.current).cursor
    try b.creds.save(past)
    await b.engine.syncNow()
    #expect(try await b.store.profiles().map(\.kind) == [.kid])  // never read again

    let defaults = UserDefaults(suiteName: "mwp.test.\(UUID().uuidString)")!
    #expect(RereadForListenerKinds.runOnce(defaults: defaults, credentials: b.creds))
    #expect(b.creds.current?.cursor == 0)
    await b.engine.syncNow()
    #expect(try await b.store.profiles().map(\.kind) == [.grownUp])
  }

  @Test func killedBeforeCursorSaveReappliesIdempotently() async throws {
    let server = FakeSyncServer()
    let other = UUID().uuidString.lowercased()
    server.injectOp(listen("ep1", device: other))
    server.injectOp(progress("ep1", 30, device: other))
    let d = Device(server)
    d.creds.failNextSaves(1)  // the "kill": changes applied, cursor never saved
    await d.engine.syncNow()
    #expect(try await d.store.listenCount(profileId: "ivy", episodeId: "ep1") == 1)
    #expect(d.creds.current?.cursor == 0)
    #expect(d.engine.status == .error(SyncStatus.failedText))

    await d.engine.syncNow()
    #expect(try await d.store.listenCount(profileId: "ivy", episodeId: "ep1") == 1)
    #expect(try await d.store.progress(profileId: "ivy", episodeId: "ep1")?.positionSec == 30)
    #expect(d.creds.current?.cursor == 2)
    #expect(d.engine.status == .idle(lastSyncedAt: EngineClock().date))
  }

  @Test func uploadsInBatchesOfAtMost100() async throws {
    let server = FakeSyncServer()
    let d = Device(server)
    for i in 0..<250 { try await d.outbox.append(listen("ep\(i)", device: d.deviceId)) }
    await d.engine.syncNow()
    #expect(server.syncRequests.map(\.ops.count) == [100, 100, 50])
    #expect(try await d.pending().isEmpty)
    #expect(server.feedCount == 250)
    #expect(d.creds.current?.cursor == 250)
    #expect(d.remoteChangeCalls == 0)  // only our own ops came back
  }

  @Test func rejectedOpIsQuarantinedAndTheRestDelivered() async throws {
    let server = FakeSyncServer()
    server.reject { if case .progress(let p) = $0 { p.episodeId == "bad" } else { false } }
    let d = Device(server)
    try await d.outbox.append(listen("ep1", device: d.deviceId))
    try await d.outbox.append(progress("bad", 1, device: d.deviceId))
    try await d.outbox.append(listen("ep2", device: d.deviceId))
    await d.engine.syncNow()
    #expect(server.syncRequests.map(\.ops.count) == [3, 2])
    #expect(try await d.pending().isEmpty)
    #expect(try await d.outbox.quarantinedCount() == 1)
    #expect(server.feedCount == 2)
    #expect(await d.sleeps.durations.isEmpty)
    #expect(d.engine.status == .idle(lastSyncedAt: EngineClock().date))
  }

  // MARK: Favourites (a backend from before the op rejects the whole batch)

  @Test func favouritesSyncBetweenTwoDevices() async throws {
    let server = FakeSyncServer()
    let a = Device(server)
    let b = Device(server)
    try await a.write(heart("ep1", device: a.deviceId))
    try await a.write(heart("ep2", device: a.deviceId))
    try await a.write(heart("ep2", false, at: t0.addingTimeInterval(1), device: a.deviceId))
    await a.engine.syncNow()
    #expect(try await a.pending().isEmpty)
    await b.engine.syncNow()
    #expect(try await b.store.favourites(profileId: "ivy").map(\.episodeId) == ["ep1"])
    #expect(try await b.store.favourite(profileId: "ivy", episodeId: "ep2")?.isFavourite == false)
    #expect(b.remoteChangeCalls == 1)
  }

  @Test func firstRequestHoldsFavouritesUntilTheServerNamesTheOp() async throws {
    let server = FakeSyncServer()
    let d = Device(server)
    try await d.outbox.append(heart("ep1", device: d.deviceId))
    try await d.outbox.append(listen("ep1", device: d.deviceId))
    await d.engine.syncNow()
    // Capability is unknown at first: the first request carries no favourite, the response
    // names the type, and the heart goes in the second request.
    #expect(server.syncRequests.map { $0.ops.map(\.wireType) } == [["listen"], ["favourite"]])
    #expect(try await d.pending().isEmpty)
    #expect(try await d.outbox.quarantinedCount() == 0)
    // Every run asks again first (the backend may have been rolled back): a request without
    // hearts, then the heart.
    try await d.outbox.append(heart("ep2", device: d.deviceId))
    await d.engine.syncNow()
    #expect(server.syncRequests.dropFirst(2).map { $0.ops.map(\.wireType) } == [[], ["favourite"]])
  }

  @Test func legacyBackendNeverSeesAFavouriteAndTheRestStillSyncs() async throws {
    let server = FakeSyncServer()
    server.legacy = true
    let d = Device(server)
    try await d.outbox.append(listen("ep1", device: d.deviceId))
    try await d.outbox.append(heart("ep1", device: d.deviceId))
    try await d.outbox.append(progress("ep1", 5, device: d.deviceId))
    await d.engine.syncNow()
    #expect(server.syncRequests.flatMap(\.ops).map(\.wireType) == ["listen", "progress"])
    #expect(d.engine.status == .idle(lastSyncedAt: EngineClock().date))
    // Held, not quarantined and not lost.
    #expect(try await d.outbox.quarantinedCount() == 0)
    #expect(try await d.pending().map(\.wireType) == ["favourite"])
    #expect(await d.sleeps.durations.isEmpty)
    // A second run does not resend or drop it.
    await d.engine.syncNow()
    #expect(try await d.pending().map(\.wireType) == ["favourite"])
    #expect(server.syncRequests.allSatisfy { !$0.ops.contains { $0.wireType == "favourite" } })
  }

  @Test func heldFavouritesGoOutOnceTheBackendIsUpgraded() async throws {
    let server = FakeSyncServer()
    server.legacy = true
    let d = Device(server)
    try await d.outbox.append(heart("ep1", device: d.deviceId))
    await d.engine.syncNow()
    #expect(try await d.pending().count == 1)
    server.legacy = false  // `make infra-apply`
    await d.engine.syncNow()
    #expect(try await d.pending().isEmpty)
    #expect(server.feedCount == 1)
    #expect(try await d.outbox.quarantinedCount() == 0)
  }

  @Test func manyHeldFavouritesDoNotStarveOtherOps() async throws {
    let server = FakeSyncServer()
    server.legacy = true
    let d = Device(server)
    for i in 0..<150 { try await d.outbox.append(heart("ep\(i)", device: d.deviceId)) }
    try await d.outbox.append(listen("late", device: d.deviceId))
    await d.engine.syncNow()
    #expect(server.feedCount == 1)
    #expect(try await d.pending().count == 150)
  }

  @Test func aBackendRolledBackBetweenRunsStillHoldsNewHearts() async throws {
    let server = FakeSyncServer()
    let d = Device(server)
    await d.engine.syncNow()  // learns `favourite`
    server.legacy = true  // rolled back
    try await d.outbox.append(heart("ep1", device: d.deviceId))
    await d.engine.syncNow()
    #expect(try await d.outbox.quarantinedCount() == 0)
    #expect(try await d.pending().map(\.wireType) == ["favourite"])
    #expect(server.syncRequests.allSatisfy { !$0.ops.contains { $0.wireType == "favourite" } })
  }

  @Test func aBackendRolledBackMidRunHoldsTheRefusedHeartInsteadOfQuarantiningIt() async throws {
    let server = FakeSyncServer()
    // The run's first request learns `favourite`; the backend is rolled back before the second.
    server.beforeSync { if $0 == 1 { server.legacy = true } }
    let d = Device(server)
    try await d.outbox.append(listen("ep1", device: d.deviceId))
    try await d.outbox.append(heart("ep1", device: d.deviceId))
    await d.engine.syncNow()
    #expect(try await d.outbox.quarantinedCount() == 0)
    #expect(try await d.pending().map(\.wireType) == ["favourite"])
    #expect(d.engine.status == .idle(lastSyncedAt: EngineClock().date))
    // Upgraded again: the held heart goes out.
    server.legacy = false
    await d.engine.syncNow()
    #expect(try await d.pending().isEmpty)
    #expect(try await d.outbox.quarantinedCount() == 0)
  }

  @Test func aServerThatNamesTheOpButRefusesItQuarantinesOnlyThatOp() async throws {
    let server = FakeSyncServer()
    server.reject { if case .favourite(let f) = $0 { f.episodeId == "bad" } else { false } }
    let d = Device(server)
    await d.engine.syncNow()  // learn the capability first
    try await d.outbox.append(listen("ep1", device: d.deviceId))
    try await d.outbox.append(heart("bad", device: d.deviceId))
    try await d.outbox.append(heart("ok", device: d.deviceId))
    await d.engine.syncNow()
    #expect(try await d.pending().isEmpty)
    #expect(try await d.outbox.quarantinedCount() == 1)
    #expect(server.feedCount == 2)  // the listen and the good heart
    #expect(d.engine.status == .idle(lastSyncedAt: EngineClock().date))
  }

  @Test func undecodableChangeIsSkippedAndCursorAdvances() async throws {
    let server = FakeSyncServer()
    server.injectRaw(#"{"type":"mystery","data":{}}"#)
    server.injectOp(progress("ep1", 7, device: UUID().uuidString.lowercased()))
    server.injectRaw(#"{"type":"progress","data":{"profileId":"ivy"}}"#)
    let d = Device(server)
    await d.engine.syncNow()
    #expect(try await d.store.progress(profileId: "ivy", episodeId: "ep1")?.positionSec == 7)
    #expect(d.creds.current?.cursor == 3)
    #expect(d.engine.status == .idle(lastSyncedAt: EngineClock().date))
    #expect(d.engine.skippedChanges == 2)
    #expect(d.remoteChangeCalls == 1)
    await d.engine.syncNow()
    #expect(server.syncRequests.last?.cursor == 3)
  }

  @Test func pagesWhileHasMore() async throws {
    let server = FakeSyncServer()
    server.pageSize = 2
    let other = UUID().uuidString.lowercased()
    for i in 0..<5 { server.injectOp(listen("ep\(i)", device: other)) }
    let d = Device(server)
    await d.engine.syncNow()
    #expect(server.syncRequests.map(\.cursor) == [0, 2, 4])
    #expect(server.syncRequests.allSatisfy { $0.ops.isEmpty })
    #expect(d.creds.current?.cursor == 5)
    var total = 0
    for i in 0..<5 { total += try await d.store.listenCount(profileId: "ivy", episodeId: "ep\(i)") }
    #expect(total == 5)
    #expect(d.remoteChangeCalls == 1)
  }

  @Test func gateway429ThenSuccessBacksOff() async throws {
    let server = FakeSyncServer()
    server.failNextSyncs([.status(429, #"{"message":"Too Many Requests"}"#)])
    let d = Device(server)
    try await d.outbox.append(listen("ep1", device: d.deviceId))
    await d.engine.syncNow()
    #expect(await d.sleeps.durations == [.seconds(1)])
    #expect(server.syncRequests.count == 2)
    #expect(try await d.pending().isEmpty)
    #expect(d.engine.status == .idle(lastSyncedAt: EngineClock().date))
  }

  @Test func retriesExhaustedAfterFiveAttempts() async throws {
    let server = FakeSyncServer()
    server.failNextSyncs(
      Array(repeating: .status(503, #"{"message":"Service Unavailable"}"#), count: 5))
    let d = Device(server, jitter: 0)
    try await d.outbox.append(listen("ep1", device: d.deviceId))
    await d.engine.syncNow()
    #expect(server.syncRequests.count == 5)
    #expect(
      await d.sleeps.durations == [.seconds(0.5), .seconds(1), .seconds(2), .seconds(4)])
    #expect(d.engine.status == .error(SyncStatus.unreachableText))
    #expect(try await d.pending().count == 1)
    // The next trigger starts again.
    await d.engine.syncNow()
    #expect(try await d.pending().isEmpty)
    #expect(d.engine.status == .idle(lastSyncedAt: EngineClock().date))
  }

  @Test func offlineWhenNetworkUnreachable() async throws {
    let server = FakeSyncServer()
    server.failNextSyncs(Array(repeating: .network(.notConnectedToInternet), count: 5))
    let d = Device(server)
    await d.engine.syncNow()
    #expect(d.engine.status == .offline)
    #expect(d.engine.status.statusText(now: Date()) == "Waiting for the internet")
  }

  @Test func backoffIsCappedAt60Seconds() {
    #expect(SyncEngine.backoff(attempt: 0, jitter: 1) == .seconds(1))
    #expect(SyncEngine.backoff(attempt: 3, jitter: 1) == .seconds(8))
    #expect(SyncEngine.backoff(attempt: 6, jitter: 1) == .seconds(60))
    #expect(SyncEngine.backoff(attempt: 40, jitter: 0) == .seconds(30))
  }

  @Test func unauthorizedDisconnectsAndKeepsData() async throws {
    let server = FakeSyncServer()
    let d = Device(server)
    let creds = try #require(d.creds.current)
    try await d.write(listen("ep1", device: d.deviceId))
    server.revoke(creds.token)
    await d.engine.syncNow()
    #expect(d.engine.status == .disconnected)
    #expect(d.engine.status.statusText(now: Date()) == "This device was disconnected")
    #expect(d.creds.current == creds)  // not cleared automatically
    #expect(try await d.pending().count == 1)
    #expect(try await d.store.listenCount(profileId: "ivy", episodeId: "ep1") == 1)
    #expect(await d.sleeps.durations.isEmpty)
    // Background triggers don't hammer the server with a revoked token…
    d.engine.requestSync(reason: .playing)
    await d.engine.syncNow()  // …but a manual sync does try again.
    #expect(server.syncRequests.count == 2)
  }

  @Test func audioKeyChangeIsSavedAndReported() async throws {
    let server = FakeSyncServer()
    let d = Device(server)
    await d.engine.syncNow()
    #expect(d.endpoints.isEmpty)
    let newKey = String(repeating: "n", count: 32)
    server.audioKey = newKey
    await d.engine.syncNow()
    #expect(d.endpoints == [ContentEndpoint(cdnBase: server.cdnBase, audioKey: newKey)])
    #expect(d.creds.current?.audioKey == newKey)
    await d.engine.syncNow()
    #expect(d.endpoints.count == 1)
  }

  @Test func triggersDuringARunCoalesceIntoOneFollowUp() async throws {
    let server = FakeSyncServer()
    let gate = SyncGate()
    server.beforeSync { i in if i == 0 { await gate.wait() } }
    let d = Device(server)
    d.engine.requestSync(reason: .launch)
    await waitUntil { server.syncRequests.count == 1 }
    #expect(d.engine.status == .syncing)
    try await d.outbox.append(listen("ep1", device: d.deviceId))
    for _ in 0..<10 { d.engine.requestSync(reason: .playing) }
    await gate.release()
    await d.engine.waitForCurrentRun()  // not syncNow: that would add its own follow-up
    // Run 1 reads the feed (gated), then its loop uploads the op appended meanwhile; the ten
    // triggers add exactly one follow-up run, which sends exactly one more request.
    #expect(server.syncRequests.map(\.ops.count) == [0, 1, 0])
    #expect(try await d.pending().isEmpty)
    #expect(server.feedCount == 1)
    #expect(d.engine.status == .idle(lastSyncedAt: EngineClock().date))
  }

  @Test func opAppendedDuringARequestSurvivesAcknowledge() async throws {
    let server = FakeSyncServer()
    let gate = SyncGate()
    server.beforeSync { i in if i == 0 { await gate.wait() } }
    let d = Device(server)
    let first = listen("ep1", device: d.deviceId)
    let second = listen("ep2", device: d.deviceId)
    try await d.outbox.append(first)
    d.engine.requestSync(reason: .playing)
    await waitUntil { server.syncRequests.count == 1 }
    try await d.outbox.append(second)  // while the first upload is in flight
    await gate.release()
    await d.engine.waitForCurrentRun()
    #expect(server.syncRequests.map(\.ops) == [[first], [second]])
    #expect(try await d.pending().isEmpty)
    #expect(server.feedCount == 2)
  }

  @Test(.timeLimit(.minutes(1))) func callbackCallingSyncNowDoesNotDeadlock() async throws {
    let server = FakeSyncServer()
    server.injectOp(listen("ep1", device: UUID().uuidString.lowercased()))
    let d = Device(server)
    server.audioKey = String(repeating: "n", count: 32)  // rotated after pairing
    var keyCalls = 0
    d.engine.onRemoteChanges = { [unowned d] in
      d.remoteChangeCalls += 1
      await d.engine.syncNow()
    }
    d.engine.onAudioKeyChanged = { [unowned d] _ in
      keyCalls += 1
      d.engine.requestSync(reason: .manual)
    }
    // Watchdog: run the sync in a spawned task and poll for completion against a deadline, so a
    // deadlock fails this test with a clear message instead of hanging until the time limit.
    var finished = false
    let run = Task { @MainActor in
      await d.engine.syncNow()
      await d.engine.waitForCurrentRun()
      finished = true
    }
    let deadline = ContinuousClock.now + .seconds(10)
    while !finished && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(finished, "syncNow from a callback deadlocked")
    guard finished else {
      run.cancel()  // never await it: it may be stuck
      return
    }
    #expect(d.remoteChangeCalls == 1)
    #expect(keyCalls == 1)
    #expect(server.syncRequests.count >= 2)
    #expect(d.engine.status == .idle(lastSyncedAt: EngineClock().date))
  }

  @Test func deviceMismatchForOurOwnOpIsNotQuarantined() async throws {
    let server = FakeSyncServer()
    server.failNextSyncs([.status(400, #"{"error":"device_mismatch","index":0}"#)])
    let d = Device(server)
    try await d.outbox.append(listen("ep1", device: d.deviceId))
    await d.engine.syncNow()
    #expect(d.engine.status == .error(SyncStatus.stuckText))
    #expect(d.engine.stuckOp?.seq == 1)
    #expect(d.engine.stuckOp?.code == "device_mismatch")
    #expect(try await d.outbox.quarantinedCount() == 0)
    #expect(try await d.pending().count == 1)
  }

  /// A device_mismatch on an op that already carries our id means the token's device and our
  /// stored device id disagree: every op would fail, so nothing is skipped. The fix is to renew
  /// the connection: disconnect (local data and queued changes kept), then pair again, which
  /// rewrites the queue to the new id and sends all of it.
  @Test func reconnectingAfterAStuckChangeKeepsAndSendsEverything() async throws {
    let server = FakeSyncServer()
    let d = Device(server)
    try await d.write(listen("ep1", device: d.deviceId))
    try await d.write(progress("ep1", 40, device: d.deviceId))
    server.failNextSyncs(
      Array(repeating: .status(400, #"{"error":"device_mismatch","index":0}"#), count: 2))
    await d.engine.syncNow()
    await d.engine.syncNow()  // stuck every time
    #expect(d.engine.stuckOp?.seq == 1)
    #expect(d.engine.status.statusText(now: Date()) == SyncStatus.stuckText)
    #expect(try await d.outbox.quarantinedCount() == 0)

    d.engine.disconnect()
    #expect(d.engine.stuckOp == nil)
    #expect(d.engine.status == .notConnected)
    #expect(try await d.pending().count == 2)  // nothing dropped
    #expect(try await d.store.listenCount(profileId: "ivy", episodeId: "ep1") == 1)

    try await d.engine.pair(link(server), deviceName: "x")
    await d.engine.waitForCurrentRun()
    let creds = try #require(d.creds.current)
    #expect(try await d.pending().isEmpty)
    #expect(try await d.outbox.quarantinedCount() == 0)
    #expect(server.syncRequests.last?.ops.map(\.deviceId) == [creds.deviceId, creds.deviceId])
    #expect(d.engine.status == .idle(lastSyncedAt: EngineClock().date))
  }

  @Test func stuckCopyAsksToReconnectAndNeverPromisesSkipping() {
    #expect(SyncStatus.stuckText == "This device needs to reconnect. Tap to see details.")
    #expect(
      SyncStatus.stuckDetailText
        == "This device's connection needs to be renewed. Your listeners and places are safe on "
        + "this device.")
    for text in [SyncStatus.stuckText, SyncStatus.stuckDetailText] {
      #expect(!text.localizedCaseInsensitiveContains("skip"))
    }
  }

  @Test func aSuccessfulRunClearsTheStuckOp() async throws {
    let server = FakeSyncServer()
    let d = Device(server)
    try await d.outbox.append(listen("ep1", device: d.deviceId))
    server.failNextSyncs([.status(400, #"{"error":"device_mismatch","index":0}"#)])
    await d.engine.syncNow()
    #expect(d.engine.stuckOp != nil)
    await d.engine.syncNow()  // the server takes it this time
    #expect(d.engine.stuckOp == nil)
    #expect(d.engine.status == .idle(lastSyncedAt: EngineClock().date))
  }

  @Test func opRacingTheRewriteIsRewrittenToo() async throws {
    let server = FakeSyncServer()
    let outbox = FlakyOutbox()
    let d = Device(server, outbox: outbox)
    let oldId = UUID().uuidString.lowercased()
    try await d.outbox.append(listen("ep1", device: oldId))
    await outbox.setAppendAfterRewrite(listen("ep2", device: oldId))
    await d.engine.syncNow()
    #expect(d.engine.status == .idle(lastSyncedAt: EngineClock().date))
    #expect(try await d.pending().isEmpty)
    #expect(try await d.outbox.quarantinedCount() == 0)
    #expect(server.syncRequests.flatMap(\.ops).map(\.deviceId) == [d.deviceId, d.deviceId])
  }

  @Test func ownOpsEchoedBackAreHarmless() async throws {
    let server = FakeSyncServer()
    let d = Device(server)
    try await d.write(progress("ep1", 10, device: d.deviceId))
    try await d.write(listen("ep1", device: d.deviceId))
    await d.engine.syncNow()
    await d.engine.syncNow()
    #expect(try await d.store.progress(profileId: "ivy", episodeId: "ep1")?.positionSec == 10)
    #expect(try await d.store.listenCount(profileId: "ivy", episodeId: "ep1") == 1)
    #expect(try await d.pending().isEmpty)  // server ops never re-queued
    #expect(d.remoteChangeCalls == 0)
  }

  @Test func unavailableCredentialsSkipWithoutMarkingUnpaired() async throws {
    let server = FakeSyncServer()
    let d = Device(server, creds: .unavailable)
    d.engine.requestSync(reason: .launch)
    await d.engine.syncNow()
    #expect(server.requests.isEmpty)
    #expect(d.engine.status != .notConnected)
    #expect(d.engine.status == .error(SyncStatus.lockedText))  // manual sync reports it
    #expect(d.creds.load() == .unavailable)
  }

  @Test func unavailableBackgroundTriggerLeavesStatusAlone() async throws {
    let server = FakeSyncServer()
    let d = Device(server)
    await d.engine.syncNow()
    let before = d.engine.status
    d.creds.set(.unavailable)
    d.engine.requestSync(reason: .foreground)
    await d.engine.waitForCurrentRun()
    #expect(d.engine.status == before)
    #expect(server.syncRequests.count == 1)
    await d.engine.syncNow()
    #expect(d.engine.status == .error(SyncStatus.lockedText))
    #expect(d.creds.load() == .unavailable)
  }

  @Test func notPairedIsNotConnected() async throws {
    let server = FakeSyncServer()
    let d = Device(server, creds: .notPaired)
    #expect(d.engine.status == .notConnected)
    await d.engine.syncNow()
    #expect(server.requests.isEmpty)
    #expect(d.engine.status == .notConnected)
    #expect(d.engine.status.statusText(now: Date()) == "Not connected yet")
  }

  @Test func initialStatusWithUnreadableKeychainIsUnknown() {
    let d = Device(FakeSyncServer(), creds: .unavailable)
    #expect(d.engine.status == .unknown)
    #expect(d.engine.status.statusText(now: Date()) == "Checking…")
  }

  @Test func initialStatusReflectsStoredCredentials() {
    let server = FakeSyncServer()
    var c = server.device()
    c.lastSyncedAt = t0
    let d = Device(server, creds: .paired(c))
    #expect(d.engine.status == .idle(lastSyncedAt: t0))
  }

  // MARK: Pairing

  private func link(_ server: FakeSyncServer, _ code: String = "ABC234") -> PairingLink {
    server.addCode(code)
    return PairingLink(code: code, apiBase: server.apiBase, allowedHosts: [server.host])!
  }

  @Test func pairingRewritesLocalOpsAndUploadsThem() async throws {
    let server = FakeSyncServer()
    let d = Device(server, creds: .notPaired)
    let localId = UUID().uuidString.lowercased()
    let listenId = UUID()
    try await d.write(profile("ivy", "Ivy", device: localId))
    try await d.write(listen("ep1", id: listenId, device: localId))
    try await d.engine.pair(link(server), deviceName: "Ivy's iPad")
    await d.engine.waitForCurrentRun()
    let creds = try #require(d.creds.current)
    #expect(d.paired == [creds.deviceId])
    #expect(try await d.pending().isEmpty)
    #expect(try await d.outbox.quarantinedCount() == 0)
    let uploaded = server.syncRequests.flatMap(\.ops)
    #expect(uploaded.count == 2)
    #expect(uploaded.allSatisfy { $0.deviceId == creds.deviceId })
    #expect(uploaded.contains(listen("ep1", id: listenId, device: creds.deviceId)))
    #expect(d.engine.status == .idle(lastSyncedAt: EngineClock().date))

    // A second device sees it.
    let other = Device(server)
    await other.engine.syncNow()
    #expect(try await other.store.profiles().map(\.name) == ["Ivy"])
    #expect(try await other.store.listenCount(profileId: "ivy", episodeId: "ep1") == 1)
  }

  /// Pairing returns once the credentials are saved and the outbox rewritten; the first drain
  /// (possibly many pages) runs in the background.
  @Test(.timeLimit(.minutes(1))) func pairingReturnsBeforeTheFirstSyncFinishes() async throws {
    let server = FakeSyncServer()
    let gate = SyncGate()
    server.beforeSync { _ in await gate.wait() }
    let d = Device(server, creds: .notPaired)
    let localId = UUID().uuidString.lowercased()
    try await d.write(listen("ep1", device: localId))
    try await d.engine.pair(link(server), deviceName: "x")
    let creds = try #require(d.creds.current)
    #expect(d.paired == [creds.deviceId])
    #expect(try await d.pending().map(\.deviceId) == [creds.deviceId])  // rewritten, not sent
    await waitUntil { server.syncRequests.count == 1 }
    #expect(d.engine.status == .syncing)
    await gate.release()
    await d.engine.waitForCurrentRun()
    #expect(try await d.pending().isEmpty)
    #expect(d.engine.status == .idle(lastSyncedAt: EngineClock().date))
  }

  @Test func pairingRefusesToReplaceExistingCredentialsWithoutFlag() async throws {
    let server = FakeSyncServer()
    let d = Device(server)
    let old = try #require(d.creds.current)
    await #expect(throws: SyncEngineError.alreadyPaired) {
      try await d.engine.pair(self.link(server), deviceName: "x")
    }
    #expect(d.creds.current == old)
    #expect(server.requests.isEmpty)
    try await d.engine.pair(link(server, "XYZ234"), deviceName: "x", replacingExisting: true)
    #expect(d.creds.current?.deviceId != old.deviceId)
  }

  @Test func replacingPairingDuringARunSucceeds() async throws {
    let server = FakeSyncServer()
    let gate = SyncGate()
    server.beforeSync { i in if i == 0 { await gate.wait() } }
    let d = Device(server)
    let old = try #require(d.creds.current)
    d.engine.requestSync(reason: .launch)
    await waitUntil { server.syncRequests.count == 1 }
    try await d.engine.pair(link(server), deviceName: "x", replacingExisting: true)
    await gate.release()
    await d.engine.waitForCurrentRun()
    let new = try #require(d.creds.current)
    #expect(new.deviceId != old.deviceId)
    #expect(d.paired == [new.deviceId])
    #expect(d.engine.status == .idle(lastSyncedAt: EngineClock().date))
    #expect(server.syncRequests.last?.token == new.token)
  }

  /// The app closes its "first sync" gate when the drain is about to start, and opens it on the
  /// next finished run: the end of a run that pairing cancelled must come before the first, so
  /// it can't open the gate the pairing just closed.
  @Test func theDrainAfterPairingIsAnnouncedAfterTheRunItCancelledHasFinished() async throws {
    let server = FakeSyncServer()
    let gate = SyncGate()
    server.beforeSync { i in if i == 0 { await gate.wait() } }
    let d = Device(server)
    var order: [String] = []
    d.engine.onRunFinished = { order.append("finished") }
    d.engine.onPairingDrainStarting = { order.append("drain starting") }
    d.engine.requestSync(reason: .launch)  // a save-point sync, as unloading a story starts
    await waitUntil { server.syncRequests.count == 1 }
    try await d.engine.pair(link(server), deviceName: "x", replacingExisting: true)
    await gate.release()
    await d.engine.waitForCurrentRun()
    #expect(order == ["finished", "drain starting", "finished"])
  }

  @Test func aPairingThatFailsDoesNotAnnounceADrain() async throws {
    let server = FakeSyncServer()
    let d = Device(server)
    var announced = 0
    d.engine.onPairingDrainStarting = { announced += 1 }
    let unknownCode = PairingLink(
      code: "QQQ234", apiBase: server.apiBase, allowedHosts: [server.host])!
    await #expect(throws: SyncAPIError.invalidCode) {
      try await d.engine.pair(unknownCode, deviceName: "x", replacingExisting: true)
    }
    await d.engine.waitForCurrentRun()
    #expect(announced == 0)
  }

  @Test func replacingPairingFailureDuringARunRestoresStatusAndSyncs() async throws {
    let server = FakeSyncServer()
    let gate = SyncGate()
    server.beforeSync { i in if i == 0 { await gate.wait() } }
    let d = Device(server)
    let old = try #require(d.creds.current)
    d.engine.requestSync(reason: .launch)
    await waitUntil { server.syncRequests.count == 1 }
    #expect(d.engine.status == .syncing)
    let unknownCode = PairingLink(
      code: "QQQ234", apiBase: server.apiBase, allowedHosts: [server.host])!
    await #expect(throws: SyncAPIError.invalidCode) {
      try await d.engine.pair(unknownCode, deviceName: "x", replacingExisting: true)
    }
    await gate.release()
    #expect(d.creds.current == nil || d.creds.current?.deviceId == old.deviceId)
    await d.engine.waitForCurrentRun()
    #expect(d.creds.current?.token == old.token)
    #expect(d.paired.isEmpty)
    #expect(server.syncRequests.count == 2)  // the cancelled run, then the re-requested one
    #expect(d.engine.status == .idle(lastSyncedAt: EngineClock().date))
  }

  @Test func pairingRefusesWhenCredentialsUnreadable() async throws {
    let server = FakeSyncServer()
    let d = Device(server, creds: .unavailable)
    await #expect(throws: SyncEngineError.credentialsUnavailable) {
      try await d.engine.pair(self.link(server), deviceName: "x")
    }
    #expect(server.requests.isEmpty)
  }

  @Test func foreignDeviceIdOpsAreRewrittenBeforeUpload() async throws {
    let server = FakeSyncServer()
    let d = Device(server)
    // Appended between pairing steps with the old (pre-pairing) id.
    try await d.outbox.append(progress("ep1", 5, device: UUID().uuidString.lowercased()))
    try await d.outbox.append(listen("ep1", device: d.deviceId))
    await d.engine.syncNow()
    #expect(try await d.outbox.quarantinedCount() == 0)
    #expect(try await d.pending().isEmpty)
    #expect(server.syncRequests.flatMap(\.ops).allSatisfy { $0.deviceId == d.deviceId })
    #expect(server.feedCount == 2)
  }

  @Test func rewriteFailureDuringPairingRecoversOnTheNextRun() async throws {
    let server = FakeSyncServer()
    let outbox = FlakyOutbox()
    await outbox.setRewriteFailures(2)  // pairing's rewrite and the first run's rewrite fail
    let d = Device(server, creds: .notPaired, outbox: outbox)
    let localId = UUID().uuidString.lowercased()
    try await d.write(listen("ep1", device: localId))
    try await d.engine.pair(link(server), deviceName: "x")  // pairing itself succeeds
    await d.engine.waitForCurrentRun()
    let creds = try #require(d.creds.current)
    #expect(d.paired == [creds.deviceId])
    #expect(d.engine.status == .error(SyncStatus.failedText))
    #expect(try await d.pending().count == 1)  // nothing uploaded with the old id, nothing lost
    #expect(try await d.outbox.quarantinedCount() == 0)
    #expect(server.syncRequests.isEmpty)

    await d.engine.syncNow()
    #expect(try await d.pending().isEmpty)
    #expect(try await d.outbox.quarantinedCount() == 0)
    #expect(server.syncRequests.flatMap(\.ops).map(\.deviceId) == [creds.deviceId])
  }

  @Test func pairingSaveFailureLeavesOutboxUntouched() async throws {
    let server = FakeSyncServer()
    let d = Device(server, creds: .notPaired)
    let localId = UUID().uuidString.lowercased()
    try await d.write(listen("ep1", device: localId))
    d.creds.failNextSaves(1)
    await #expect(throws: SyncCredentialsStoreError.writeFailed) {
      try await d.engine.pair(self.link(server), deviceName: "x")
    }
    #expect(try await d.pending().map(\.deviceId) == [localId])
    #expect(d.paired.isEmpty)
    #expect(d.creds.load() == .notPaired)
    #expect(await d.outbox.rewriteCalls == 0)
  }

  @Test func disconnectClearsCredentialsAndKeepsData() async throws {
    let server = FakeSyncServer()
    let d = Device(server)
    try await d.write(listen("ep1", device: d.deviceId))
    await d.engine.syncNow()
    d.engine.disconnect()
    #expect(d.creds.load() == .notPaired)
    #expect(d.engine.status == .notConnected)
    #expect(try await d.store.listenCount(profileId: "ivy", episodeId: "ep1") == 1)
  }

  @Test func disconnectDuringARunDoesNotResurrectCredentials() async throws {
    let server = FakeSyncServer()
    let gate = SyncGate()
    server.beforeSync { _ in await gate.wait() }
    let d = Device(server)
    d.engine.requestSync(reason: .launch)
    await waitUntil { server.syncRequests.count == 1 }
    d.engine.disconnect()
    await gate.release()
    await d.engine.syncNow()
    #expect(d.creds.load() == .notPaired)
    #expect(d.engine.status == .notConnected)
  }

  // MARK: Status text

  @Test func statusText() {
    let now = Date(timeIntervalSince1970: 1_000_000)
    func idle(_ ago: TimeInterval) -> String {
      SyncStatus.idle(lastSyncedAt: now.addingTimeInterval(-ago)).statusText(now: now)
    }
    #expect(idle(10) == "Synced just now")
    #expect(idle(-30) == "Synced just now")  // clock skew
    #expect(idle(3 * 60 + 5) == "Synced 3 min ago")
    #expect(idle(59 * 60) == "Synced 59 min ago")
    #expect(idle(3600) == "Synced 1 hour ago")
    #expect(idle(5 * 3600) == "Synced 5 hours ago")
    #expect(idle(30 * 3600) == "Synced yesterday")
    #expect(idle(3 * 86400) == "Synced 3 days ago")
    #expect(SyncStatus.idle(lastSyncedAt: nil).statusText(now: now) == "Connected")
    #expect(SyncStatus.offline.statusText(now: now) == "Waiting for the internet")
    #expect(SyncStatus.notConnected.statusText(now: now) == "Not connected yet")
    #expect(SyncStatus.disconnected.statusText(now: now) == "This device was disconnected")
    #expect(SyncStatus.error("Oops").statusText(now: now) == "Oops")
  }
}
