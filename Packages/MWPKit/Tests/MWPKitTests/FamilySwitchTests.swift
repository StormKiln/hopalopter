import Foundation
import MWPCore
import Testing

@testable import MWPKit

// The wipe boundary: a device that leaves one family for another clears the first family's local
// data and queue before the second family's server is ever contacted with a change, keeps what is
// shared (downloads, settings), and keeps everything when it joins the same family again.

private let t0 = Date(timeIntervalSince1970: 1_799_990_000)

private final class Clock: WallClock, @unchecked Sendable {
  func now() -> Date { Date(timeIntervalSince1970: 1_800_000_000) }
}

private func profile(_ id: String, _ name: String, device: String) -> SyncOp {
  .profile(
    Profile(
      id: id, name: name, avatar: Avatar(symbol: "star", colorHex: "#112233"), sortOrder: 0,
      updatedAt: t0, deviceId: device, deleted: false))
}

private func place(_ profileId: String, _ ep: String, device: String) -> SyncOp {
  .progress(
    EpisodeProgress(
      profileId: profileId, episodeId: ep, positionSec: 12, updatedAt: t0, deviceId: device))
}

private func heart(_ profileId: String, _ ep: String, device: String) -> SyncOp {
  .favourite(
    Favourite(
      profileId: profileId, episodeId: ep, isFavourite: true, updatedAt: t0, deviceId: device))
}

private func listen(_ profileId: String, _ ep: String, device: String) -> SyncOp {
  .listen(
    ListenEvent(
      id: UUID(), profileId: profileId, episodeId: ep, completedAt: t0, deviceId: device))
}

/// Credentials that answer like the wrapped store, until told to stop reading: a Keychain that
/// locks part way through.
private final class ReadFlakyCredentials: SyncCredentialsStoring, @unchecked Sendable {
  private let inner: MemoryCredentialsStore
  private let lock = NSLock()
  private var loadsLeft: Int?

  init(_ inner: MemoryCredentialsStore) { self.inner = inner }

  /// The next `n` loads answer; after them every load is `.unavailable`.
  func loadsLeftBeforeUnreadable(_ n: Int) { lock.withLock { loadsLeft = n } }

  func load() -> SyncCredentialsLoad {
    let answers = lock.withLock { () -> Bool in
      guard let n = loadsLeft else { return true }
      if n > 0 {
        loadsLeft = n - 1
        return true
      }
      return false
    }
    return answers ? inner.load() : .unavailable
  }
  func save(_ credentials: SyncCredentials) throws { try inner.save(credentials) }
  func clear() { inner.clear() }
}

/// An outbox whose `removeAll` can be made to fail.
private actor RemovalFailingOutbox: SyncOutbox {
  let inner = InMemoryOutbox()
  private var failRemoval = false
  func failRemovals() { failRemoval = true }
  func append(_ op: SyncOp) async throws { try await inner.append(op) }
  func pending(limit: Int, holding: Set<String>) async throws -> [(seq: Int, op: SyncOp)] {
    try await inner.pending(limit: limit, holding: holding)
  }
  func acknowledge(through seq: Int, holding: Set<String>) async throws {
    try await inner.acknowledge(through: seq, holding: holding)
  }
  func quarantine(seq: Int) async throws { try await inner.quarantine(seq: seq) }
  func quarantinedCount() async throws -> Int { try await inner.quarantinedCount() }
  func rewriteDeviceId(to newId: String) async throws -> Int {
    try await inner.rewriteDeviceId(to: newId)
  }
  func removeAll() async throws {
    if failRemoval { throw CocoaError(.fileWriteUnknown) }
    try await inner.removeAll()
  }
}

private actor SwitchGate {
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

private func waitUntil(_ cond: @MainActor () -> Bool) async {
  for _ in 0..<2000 where !(await cond()) { try? await Task.sleep(for: .milliseconds(1)) }
}

/// A device paired to family A (`serverA`), holding A's data and a queue of A's unsent changes.
@MainActor private final class Device {
  let creds: MemoryCredentialsStore
  /// What the engine reads: `creds`, unless `flaky` is told to stop answering.
  let flaky: ReadFlakyCredentials
  let outbox = RemovalFailingOutbox()
  let store = InMemoryFamilyStore()
  let owner = MemoryFamilyOwner()
  let engine: SyncEngine
  var clearedCalls = 0

  /// Every fake server answers on its own host whichever session asks, so one engine can pair
  /// with any of them: the link names where.
  init(_ server: FakeSyncServer, creds: SyncCredentialsLoad? = nil, owner: String? = nil) {
    let creds = MemoryCredentialsStore(creds ?? .paired(server.device()))
    self.creds = creds
    flaky = ReadFlakyCredentials(creds)
    self.owner.save(owner)
    engine = SyncEngine(
      api: server.api(), credentials: flaky, outbox: outbox, store: store, owner: self.owner,
      clock: Clock(), sleeper: { _ in }, jitter: { 1 })
    engine.onFamilyDataCleared = { [unowned self] in self.clearedCalls += 1 }
  }

  var deviceId: String { creds.current!.deviceId }

  func write(_ op: SyncOp) async throws {
    try await store.apply(op)
    try await outbox.append(op)
  }

  /// A's data, both in the store and queued: listeners, a place, a heart, a listen.
  func seedFamilyA() async throws {
    let d = deviceId
    try await write(profile("ivy", "Ivy", device: d))
    try await write(place("ivy", "ep1", device: d))
    try await write(heart("ivy", "ep1", device: d))
    try await write(listen("ivy", "ep1", device: d))
  }

  func pending() async throws -> [SyncOp] { try await outbox.pending(limit: 10_000).map(\.op) }

  func isEmpty() async throws -> Bool {
    if try await !store.profiles().isEmpty { return false }
    if try await store.progress(profileId: "ivy", episodeId: "ep1") != nil { return false }
    if try await !store.favourites(profileId: "ivy").isEmpty { return false }
    if try await store.listenCount(profileId: "ivy", episodeId: "ep1") != 0 { return false }
    if try await !outbox.pending(limit: 10).isEmpty { return false }
    return try await outbox.quarantinedCount() == 0
  }
}

private func link(_ server: FakeSyncServer, _ code: String = "ABC234") -> PairingLink {
  server.addCode(code)
  return PairingLink(code: code, apiBase: server.apiBase, allowedHosts: [server.host])!
}

@MainActor @Suite struct FamilySwitchTests {
  @Test func leavingFamilyAForBClearsAEverywhereAndNoAOpReachesB() async throws {
    let a = FakeSyncServer(familyId: "famA")
    let b = FakeSyncServer(familyId: "famB")
    let d = Device(a)
    try await d.seedFamilyA()
    // A listener's change that A's server refuses for good sits quarantined in the queue.
    let queued = try await d.outbox.pending(limit: 1)
    try await d.outbox.quarantine(seq: queued[0].seq)
    let aRequestsBefore = a.requests.count
    #expect(try await d.pending().count == 3)

    try await d.engine.pair(link(b), deviceName: "iPad", replacingExisting: true)
    await d.engine.waitForCurrentRun()

    #expect(try await d.isEmpty())
    #expect(d.clearedCalls == 1)
    #expect(d.creds.current?.familyId == "famB")
    #expect(d.creds.current?.cursor == 0)
    #expect(d.owner.load() == "famB")
    // B's server heard nothing of A: not one op, in any request.
    #expect(b.syncRequests.allSatisfy { $0.ops.isEmpty })
    #expect(b.feedCount == 0)
    // And A's server was not contacted at all after the switch began.
    #expect(a.requests.count == aRequestsBefore)
  }

  @Test func opsWrittenAfterTheSwitchGoOnlyToB() async throws {
    let a = FakeSyncServer(familyId: "famA")
    let b = FakeSyncServer(familyId: "famB")
    let d = Device(a)
    try await d.seedFamilyA()
    try await d.engine.pair(link(b), deviceName: "iPad", replacingExisting: true)
    await d.engine.waitForCurrentRun()

    try await d.write(profile("milo", "Milo", device: d.deviceId))
    await d.engine.syncNow()
    let sent = b.syncRequests.flatMap(\.ops)
    #expect(sent.count == 1)
    #expect(sent.first.map { if case .profile(let p) = $0 { p.name } else { "" } } == "Milo")
    #expect(try await d.store.profiles().map(\.name) == ["Milo"])
  }

  @Test func aSyncInFlightToAWhenTheSwitchBeginsNeverTouchesBAndLeavesNothingBehind() async throws {
    let a = FakeSyncServer(familyId: "famA")
    let b = FakeSyncServer(familyId: "famB")
    let gate = SwitchGate()
    a.beforeSync { _ in await gate.wait() }
    let d = Device(a)
    try await d.seedFamilyA()
    d.engine.requestSync(reason: .launch)
    await waitUntil { a.syncRequests.count == 1 }
    #expect(d.engine.status == .syncing)

    try await d.engine.pair(link(b), deviceName: "iPad", replacingExisting: true)
    await gate.release()
    await d.engine.waitForCurrentRun()

    #expect(try await d.isEmpty())
    #expect(d.creds.current?.familyId == "famB")
    #expect(b.syncRequests.allSatisfy { $0.ops.isEmpty })
    #expect(b.feedCount == 0)
    // What A's in-flight request carried was A's own business with A's own token.
    #expect(a.syncRequests.count == 1)
  }

  @Test func rejoiningTheSameFamilyKeepsEverythingAndSendsIt() async throws {
    let a = FakeSyncServer(familyId: "famA")
    let d = Device(a)
    try await d.seedFamilyA()
    try await d.engine.pair(link(a), deviceName: "iPad", replacingExisting: true)
    await d.engine.waitForCurrentRun()

    #expect(d.clearedCalls == 0)
    #expect(try await d.store.profiles().map(\.name) == ["Ivy"])
    #expect(try await d.store.listenCount(profileId: "ivy", episodeId: "ep1") == 1)
    #expect(try await d.pending().isEmpty)  // sent, not discarded
    #expect(a.syncRequests.flatMap(\.ops).count == 4)
    #expect(d.owner.load() == "famA")
  }

  @Test func disconnectingThenJoiningAnotherFamilyClearsTheFirst() async throws {
    let a = FakeSyncServer(familyId: "famA")
    let b = FakeSyncServer(familyId: "famB")
    let d = Device(a)
    try await d.seedFamilyA()
    d.engine.disconnect()
    #expect(d.creds.current == nil)
    #expect(d.owner.load() == "famA")  // the data still belongs to A

    try await d.engine.pair(link(b), deviceName: "iPad")
    await d.engine.waitForCurrentRun()

    #expect(try await d.isEmpty())
    #expect(b.syncRequests.allSatisfy { $0.ops.isEmpty })
  }

  @Test func disconnectingThenJoiningTheSameFamilyAgainKeepsEverything() async throws {
    let a = FakeSyncServer(familyId: "famA")
    let d = Device(a)
    try await d.seedFamilyA()
    d.engine.disconnect()
    try await d.engine.pair(link(a), deviceName: "iPad")
    await d.engine.waitForCurrentRun()
    #expect(d.clearedCalls == 0)
    #expect(try await d.store.profiles().map(\.name) == ["Ivy"])
    #expect(a.syncRequests.flatMap(\.ops).count == 4)
  }

  @Test func aDeviceThatWasNeverInAFamilyBringsItsListenersAlong() async throws {
    let b = FakeSyncServer(familyId: "famB")
    let d = Device(b, creds: .notPaired)
    let local = UUID().uuidString.lowercased()
    try await d.write(profile("ivy", "Ivy", device: local))
    try await d.write(listen("ivy", "ep1", device: local))
    try await d.engine.pair(link(b), deviceName: "iPad")
    await d.engine.waitForCurrentRun()
    #expect(d.clearedCalls == 0)
    #expect(try await d.store.profiles().map(\.name) == ["Ivy"])
    #expect(b.syncRequests.flatMap(\.ops).count == 2)
    #expect(d.owner.load() == "famB")
  }

  @Test func anUnreadableKeychainWithNoRecordOfTheFamilyRefusesBeforeUsingTheCode() async throws {
    let b = FakeSyncServer(familyId: "famB")
    let d = Device(b, creds: .unavailable)
    let local = UUID().uuidString.lowercased()
    try await d.write(profile("ivy", "Ivy", device: local))
    await #expect(throws: SyncEngineError.credentialsUnavailable) {
      try await d.engine.pair(link(b), deviceName: "iPad", replacingExisting: true)
    }
    // Nothing cleared, and the code was not spent.
    #expect(try await d.store.profiles().map(\.name) == ["Ivy"])
    #expect(try await d.pending().count == 1)
    #expect(b.requests.isEmpty)
    #expect(d.clearedCalls == 0)
  }

  @Test func anUnreadableKeychainThatRecordedTheSameFamilyJoinsItWithoutClearing() async throws {
    let a = FakeSyncServer(familyId: "famA")
    let d = Device(a, creds: .unavailable, owner: "famA")
    let local = UUID().uuidString.lowercased()
    try await d.write(profile("ivy", "Ivy", device: local))
    try await d.engine.pair(link(a), deviceName: "iPad", replacingExisting: true)
    await d.engine.waitForCurrentRun()
    #expect(d.clearedCalls == 0)
    #expect(try await d.store.profiles().map(\.name) == ["Ivy"])
    #expect(d.creds.current?.familyId == "famA")
  }

  @Test func anUnreadableKeychainThatRecordedAnotherFamilyRefusesAndClearsNothing() async throws {
    let b = FakeSyncServer(familyId: "famB")
    let d = Device(b, creds: .unavailable, owner: "famA")
    let local = UUID().uuidString.lowercased()
    try await d.write(profile("ivy", "Ivy", device: local))
    await #expect(throws: SyncEngineError.credentialsUnavailable) {
      try await d.engine.pair(link(b), deviceName: "iPad", replacingExisting: true)
    }
    #expect(try await d.store.profiles().map(\.name) == ["Ivy"])
    #expect(try await d.pending().count == 1)
    #expect(d.clearedCalls == 0)
    #expect(d.owner.load() == "famA")
  }

  @Test func aDevicePairedBeforeTheOwnerWasRecordedHasItRecorded() async throws {
    let a = FakeSyncServer(familyId: "famA")
    let d = Device(a)
    #expect(d.owner.load() == "famA")
  }

  @Test func theAppIsToldAfterTheClearAndBeforeTheNewCredentialsAreSaved() async throws {
    let a = FakeSyncServer(familyId: "famA")
    let b = FakeSyncServer(familyId: "famB")
    let d = Device(a)
    try await d.seedFamilyA()
    var seen: (family: String?, storeEmpty: Bool, queueEmpty: Bool)?
    d.engine.onFamilyDataCleared = {
      seen = (
        d.creds.current?.familyId, (try? await d.store.profiles().isEmpty) ?? false,
        (try? await d.outbox.pending(limit: 10).isEmpty) ?? false
      )
    }
    try await d.engine.pair(link(b), deviceName: "iPad", replacingExisting: true)
    #expect(seen?.family == "famA")  // B's credentials are not saved yet
    #expect(seen?.storeEmpty == true)
    #expect(seen?.queueEmpty == true)
    #expect(d.creds.current?.familyId == "famB")
  }

  /// The screens' profile list is emptied as part of the switch, before pairing returns control:
  /// no moment in which A's listeners can be offered, chosen or written into B's store.
  @Test func theProfileListHoldsNothingOfTheOldFamilyOnceTheClearIsDone() async throws {
    let a = FakeSyncServer(familyId: "famA")
    let b = FakeSyncServer(familyId: "famB")
    let d = Device(a)
    try await d.seedFamilyA()
    let defaults = UserDefaults(suiteName: "mwp.test.\(UUID().uuidString)")!
    let service = ProfileService(
      store: d.store, outbox: d.outbox, deviceId: d.deviceId, clock: Clock())
    let who = WhoListeningModel(profiles: service, selection: ListenerSelection(defaults: defaults))
    try await who.refresh()
    #expect(who.profiles.map(\.name) == ["Ivy"])

    var atPaired: [String]?
    d.engine.onFamilyDataCleared = { try? await who.refresh() }
    d.engine.onPaired = { _ in atPaired = who.profiles.map(\.name) }
    try await d.engine.pair(link(b), deviceName: "iPad", replacingExisting: true)
    #expect(atPaired == [])
    #expect(who.profiles.isEmpty)
  }

  @Test func aFailedClearLeavesTheOldFamilyConnectedAndItsHistoryComesBack() async throws {
    let a = FakeSyncServer(familyId: "famA")
    let b = FakeSyncServer(familyId: "famB")
    let d = Device(a)
    try await d.seedFamilyA()
    await d.engine.syncNow()  // A has it all; the cursor moves on
    #expect((d.creds.current?.cursor ?? 0) > 0)
    let old = try #require(d.creds.current)
    await d.outbox.failRemovals()
    // Unsent when the switch starts.
    try await d.write(profile("theo", "Theo", device: old.deviceId))

    await #expect(throws: (any Error).self) {
      try await d.engine.pair(link(b), deviceName: "iPad", replacingExisting: true)
    }
    // Still A's device, with the cursor rewound, so the next sync reads A's history again.
    let kept = try #require(d.creds.current)
    #expect(kept.familyId == "famA")
    #expect(kept.token == old.token)
    #expect(kept.cursor == 0)
    #expect(b.syncRequests.isEmpty)
    #expect(d.clearedCalls == 0)
    // The store was not touched, and A syncs again from the start.
    await d.engine.waitForCurrentRun()
    #expect(try await d.store.profiles().map(\.name).sorted() == ["Ivy", "Theo"])
    #expect(a.syncRequests.count >= 2)
  }

  /// The rewind uses the credentials read when pairing began: a later read that fails (the
  /// Keychain locks) must not skip it.
  @Test func theCursorIsRewoundFromTheCredentialsReadBeforeRedeem() async throws {
    let a = FakeSyncServer(familyId: "famA")
    let b = FakeSyncServer(familyId: "famB")
    let d = Device(a)
    try await d.seedFamilyA()
    await d.engine.syncNow()
    let old = try #require(d.creds.current)
    #expect(old.cursor > 0)
    // `pair` reads twice before redeem (the guard, then the one it keeps); after that the
    // Keychain "locks". B's credentials do not save either, so A's rewound ones are what is left.
    d.flaky.loadsLeftBeforeUnreadable(2)
    d.creds.failSave(number: 2)

    await #expect(throws: SyncCredentialsStoreError.writeFailed) {
      try await d.engine.pair(link(b), deviceName: "iPad", replacingExisting: true)
    }
    let kept = try #require(d.creds.current)
    #expect(kept.familyId == "famA")
    #expect(kept.token == old.token)
    #expect(kept.cursor == 0)
  }

  /// B's credentials cannot be saved after the clear: still A's device, and the next sync reads
  /// A's history from the start, so what was cleared comes back.
  @Test func aFailedSaveAfterTheClearBringsTheOldFamilysHistoryBack() async throws {
    let a = FakeSyncServer(familyId: "famA")
    let b = FakeSyncServer(familyId: "famB")
    let d = Device(a)
    try await d.seedFamilyA()
    await d.engine.syncNow()  // A has it all; nothing is left to send
    #expect(try await d.pending().isEmpty)
    let old = try #require(d.creds.current)
    #expect(old.cursor > 0)
    d.creds.failSave(number: 2)  // the rewind saves; B's credentials do not

    await #expect(throws: SyncCredentialsStoreError.writeFailed) {
      try await d.engine.pair(link(b), deviceName: "iPad", replacingExisting: true)
    }
    #expect(d.clearedCalls == 1)  // it did clear
    await d.engine.waitForCurrentRun()  // the failure asked for a sync of A

    let kept = try #require(d.creds.current)
    #expect(kept.familyId == "famA")
    #expect(kept.token == old.token)
    #expect(try await d.store.profiles().map(\.name) == ["Ivy"])
    #expect(try await d.store.listenCount(profileId: "ivy", episodeId: "ep1") == 1)
    #expect(try await d.store.favourites(profileId: "ivy").count == 1)
    #expect(b.syncRequests.isEmpty)
  }

  @Test func aCursorThatCannotBeRewoundStopsTheSwitchBeforeAnythingIsCleared() async throws {
    let a = FakeSyncServer(familyId: "famA")
    let b = FakeSyncServer(familyId: "famB")
    let d = Device(a)
    try await d.seedFamilyA()
    await d.engine.syncNow()
    #expect((d.creds.current?.cursor ?? 0) > 0)
    d.creds.failNextSaves(1)

    await #expect(throws: SyncCredentialsStoreError.writeFailed) {
      try await d.engine.pair(link(b), deviceName: "iPad", replacingExisting: true)
    }
    #expect(d.creds.current?.familyId == "famA")
    #expect(try await d.store.profiles().map(\.name) == ["Ivy"])  // nothing was cleared
    #expect(b.syncRequests.isEmpty)
  }
}

// MARK: What the app keeps beside the store

@MainActor @Suite struct FamilyLocalStateTests {
  private func defaults() -> UserDefaults {
    UserDefaults(suiteName: "mwp.test.\(UUID().uuidString)")!
  }

  @Test func clearsTheFamilysPartAndKeepsTheDevices() {
    let d = defaults()
    // The family's.
    d.set(["ivy"], forKey: ListenerSelection.defaultsKey)
    d.set("ivy", forKey: KidModeState.defaultsKey)
    d.set(true, forKey: KidModeState.removedNoticeKey)
    d.set(Data([1]), forKey: UserDefaultsBedtimeRunStore.defaultsKey)
    d.set(Date(), forKey: UserDefaultsCastResumeMarker.defaultsKey)
    d.set("a-queue", forKey: UserDefaultsCastResumeMarker.nonceKey)
    d.set("https://example.com/x", forKey: HomeModel.bedtimeLinkKey)  // the household's own link
    d.set(false, forKey: RereadForListenerKinds.defaultsKey)
    // The device's.
    d.set(true, forKey: "mwp.downloads.allowCellular")
    d.set(false, forKey: AutoDownloader.enabledKey)
    d.set(5, forKey: AutoDownloader.windowKey)
    d.set(["c1"], forKey: RemovedCollections.defaultKey)
    d.set(["s1"], forKey: RemovedCollections.storiesKey)
    d.set(true, forKey: HomeModel.shuffleFavouritesKey)
    d.set(4, forKey: HomeModel.bedtimeStoriesKey)

    FamilyLocalState.clear(d)

    for key in [
      ListenerSelection.defaultsKey, KidModeState.defaultsKey, KidModeState.removedNoticeKey,
      UserDefaultsBedtimeRunStore.defaultsKey, UserDefaultsCastResumeMarker.defaultsKey,
      UserDefaultsCastResumeMarker.nonceKey, HomeModel.bedtimeLinkKey,
    ] {
      #expect(d.object(forKey: key) == nil, "\(key) stayed")
    }
    // A family joined from the start has nothing to read again.
    #expect(d.bool(forKey: RereadForListenerKinds.defaultsKey))
    #expect(d.bool(forKey: "mwp.downloads.allowCellular"))
    #expect(d.object(forKey: AutoDownloader.enabledKey) as? Bool == false)
    #expect(d.integer(forKey: AutoDownloader.windowKey) == 5)
    #expect(d.stringArray(forKey: RemovedCollections.defaultKey) == ["c1"])
    #expect(d.stringArray(forKey: RemovedCollections.storiesKey) == ["s1"])
    #expect(d.bool(forKey: HomeModel.shuffleFavouritesKey))
    #expect(d.integer(forKey: HomeModel.bedtimeStoriesKey) == 4)
  }

  @Test func theSelectionAndKidModeInMemoryForgetTheOldFamily() {
    let d = defaults()
    let selection = ListenerSelection(defaults: d)
    let profile = Profile(
      id: "ivy", name: "Ivy", avatar: Avatar(symbol: "🐰", colorHex: "#F6D6E1"), sortOrder: 0,
      updatedAt: Date(timeIntervalSince1970: 0), deviceId: "d", deleted: false)
    selection.reconcile(with: [profile])
    selection.toggle("ivy")
    var gate = GrownUpGate()
    gate.unlock()
    #expect(selection.enterKidMode(profileId: "ivy", gate: gate))
    #expect(selection.kidMode.isOn)

    selection.resetForNewFamily()

    #expect(selection.selectedIds.isEmpty)
    #expect(!selection.kidMode.isOn)
    #expect(!selection.kidMode.removedNoticePending)
    // A relaunch finds nothing either.
    let relaunched = ListenerSelection(defaults: d)
    #expect(relaunched.selectedIds.isEmpty)
    #expect(!relaunched.kidMode.isOn)
    // And the new family's listener is not selected by the old family's choice.
    selection.reconcile(with: [profile])
    #expect(selection.selectedIds.isEmpty)
  }

  @Test func theProfileListCanBeEmptiedWithoutReadingTheStore() async throws {
    let store = InMemoryFamilyStore()
    let service = ProfileService(
      store: store, outbox: InMemoryOutbox(), deviceId: "d", clock: Clock())
    try await service.create(name: "Ivy", symbol: "🐰", colorHex: "#F6D6E1")
    #expect(service.profiles.count == 1)
    service.forgetAll()
    #expect(service.profiles.isEmpty)
  }

  @Test func theOwnerIsRememberedAndForgotten() {
    let d = defaults()
    let owner = DefaultsFamilyOwner(defaults: d)
    #expect(owner.load() == nil)
    owner.save("famA")
    #expect(DefaultsFamilyOwner(defaults: d).load() == "famA")
    owner.save(nil)
    #expect(owner.load() == nil)
  }
}

// MARK: A device that was in a family before the owner was recorded

@MainActor @Suite struct FamilyOwnerMigrationTests {
  private let local = "local-device"

  private struct Rig {
    let owner = MemoryFamilyOwner()
    let creds = MemoryCredentialsStore(.notPaired)
    let store = InMemoryFamilyStore()
    let outbox = InMemoryOutbox()
    let defaults = UserDefaults(suiteName: "mwp.test.\(UUID().uuidString)")!
  }

  private func run(_ r: Rig, _ standing: DeviceIdentity.Standing = .established) async -> Bool {
    await FamilyOwnerMigration.run(
      owner: r.owner, credentials: r.creds, store: r.store, outbox: r.outbox,
      localDeviceId: local, standing: standing, defaults: r.defaults)
  }

  private func ivy(device: String) -> Profile {
    Profile(
      id: "ivy", name: "Ivy", avatar: Avatar(symbol: "star", colorHex: "#112233"), sortOrder: 0,
      updatedAt: t0, deviceId: device, deleted: false)
  }

  @Test func profilesWrittenUnderAFamilyIssuedDeviceIdMarkTheDevice() async throws {
    let r = Rig()
    try await r.store.upsert(ivy(device: "server-issued"))
    #expect(await run(r))
    #expect(r.owner.load() == FamilyOwnerMigration.unknownFamily)
    // Joining any family clears it, after asking.
    #expect(LocalFamily.family(r.owner.load()!).decision(forJoining: "famA") == .clear)
  }

  @Test func queuedChangesUnderAFamilyIssuedDeviceIdMarkTheDevice() async throws {
    let r = Rig()
    try await r.outbox.append(listen("ivy", "ep1", device: "server-issued"))
    #expect(await run(r))
    #expect(r.owner.load() == FamilyOwnerMigration.unknownFamily)
  }

  @Test func aDeviceWithOnlyItsOwnWritesIsNotMarked() async throws {
    let r = Rig()
    try await r.store.upsert(ivy(device: local))
    try await r.outbox.append(listen("ivy", "ep1", device: local))
    #expect(!(await run(r)))
    #expect(r.owner.load() == nil)
  }

  @Test func anEmptyDeviceOrOneWithARecordOrPairedIsLeftAlone() async throws {
    let empty = Rig()
    #expect(!(await run(empty)))
    let recorded = Rig()
    recorded.owner.save("famA")
    try await recorded.outbox.append(listen("ivy", "ep1", device: "server-issued"))
    #expect(!(await run(recorded)))
    #expect(recorded.owner.load() == "famA")
    let paired = Rig()
    paired.creds.set(.paired(FakeSyncServer().device()))
    try await paired.outbox.append(listen("ivy", "ep1", device: "server-issued"))
    #expect(!(await run(paired)))
    #expect(paired.owner.load() == nil)
  }

  /// A backup restored onto a new phone: the Keychain item (this device only) did not come along,
  /// so the id is new, and the records carry the old phone's. They are this device's own.
  @Test func aRestoredDeviceWithANewIdIsNotMarkedAndNeverWillBe() async throws {
    let r = Rig()
    try await r.store.upsert(ivy(device: "the-old-phones-local-id"))
    try await r.outbox.append(listen("ivy", "ep1", device: "the-old-phones-local-id"))
    #expect(!(await run(r, .fresh)))
    #expect(r.owner.load() == nil)
    // Not later either, once the id has settled: the migration ran, once.
    #expect(!(await run(r, .established)))
    #expect(r.owner.load() == nil)
  }

  /// The Keychain could not be read: the id lives only in this process, so nothing is decided,
  /// and a later launch where it answers decides.
  @Test func anIdThatOnlyLivesInThisProcessDecidesNothingYet() async throws {
    let r = Rig()
    try await r.store.upsert(ivy(device: "server-issued"))
    #expect(!(await run(r, .unsettled)))
    #expect(r.owner.load() == nil)
    #expect(!r.defaults.bool(forKey: FamilyOwnerMigration.doneKey))
    #expect(await run(r, .established))
    #expect(r.owner.load() == FamilyOwnerMigration.unknownFamily)
  }

  @Test func credentialsThatCannotBeReadDecideNothingYet() async throws {
    let r = Rig()
    r.creds.set(.unavailable)
    try await r.store.upsert(ivy(device: "server-issued"))
    #expect(!(await run(r)))
    #expect(!r.defaults.bool(forKey: FamilyOwnerMigration.doneKey))
  }

  @Test func itRunsOnceOnlyNotAtEveryLaunch() async throws {
    let r = Rig()
    #expect(!(await run(r)))  // a clean first launch
    #expect(r.defaults.bool(forKey: FamilyOwnerMigration.doneKey))
    // Records from another device's id arriving later (a sync, then Disconnect) are not this
    // migration's business: Disconnect records the owner itself.
    try await r.store.upsert(ivy(device: "server-issued"))
    #expect(!(await run(r)))
    #expect(r.owner.load() == nil)
  }
}

// MARK: The warning and the confirmation

@MainActor @Suite struct FamilySwitchFlowTests {
  private final class Calls { var pairs = 0 }

  private func flow(holdsFamilyData: Bool, _ calls: Calls = Calls()) -> PairingFlow {
    let flow = PairingFlow(
      policy: PairingFlowTests.policy, deviceName: "iPad", sessionApiBase: { nil },
      pairedApiBase: { holdsFamilyData ? PairingFlowTests.base : nil },
      holdsFamilyData: { holdsFamilyData }, rememberApiBase: { _ in },
      pair: { _, _, _ in calls.pairs += 1 })
    _ = flow.open(URL(string: PairingFlowTests.link)!)
    return flow
  }

  @Test func aDeviceHoldingAFamilysDataWarnsAndWillNotJoinUntilConfirmed() async {
    let calls = Calls()
    let flow = flow(holdsFamilyData: true, calls)
    #expect(flow.needsSwitchConfirmation)
    #expect(flow.switchConfirmationMessage.contains("different family"))
    #expect(flow.switchConfirmationMessage.contains("removed"))
    #expect(flow.switchConfirmationMessage.contains("Downloads stay"))

    await flow.join()
    #expect(calls.pairs == 0)
    #expect(flow.step == .confirm(flow.link!))

    flow.startJoin()
    await Task.yield()
    #expect(calls.pairs == 0)

    flow.confirmSwitch()
    await flow.join()
    #expect(calls.pairs == 1)
    #expect(flow.step == .done)
  }

  @Test func theConfirmationIsForThatLinkOnly() async {
    let calls = Calls()
    let flow = flow(holdsFamilyData: true, calls)
    flow.confirmSwitch()
    flow.cancel()  // back to the code
    _ = flow.open(URL(string: PairingFlowTests.link)!)
    await flow.join()
    #expect(calls.pairs == 0)
  }

  @Test func aDeviceThatHoldsAFamilysDataDoesNotListItsListenersAsJoining() {
    let flow = PairingFlow(
      policy: PairingFlowTests.policy, deviceName: "x", sessionApiBase: { nil },
      pairedApiBase: { nil }, localListenerNames: { ["Ivy", "Theo"] },
      holdsFamilyData: { true }, rememberApiBase: { _ in }, pair: { _, _, _ in })
    #expect(flow.open(URL(string: PairingFlowTests.link)!))
    #expect(flow.joiningListeners == nil)
  }

  @Test func aDeviceWithNothingOfAFamilysJoinsWithoutAsking() async {
    let calls = Calls()
    let flow = flow(holdsFamilyData: false, calls)
    #expect(!flow.needsSwitchConfirmation)
    await flow.join()
    #expect(calls.pairs == 1)
  }
}
