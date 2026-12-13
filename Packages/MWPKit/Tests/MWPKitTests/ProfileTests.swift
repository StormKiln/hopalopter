import Foundation
import MWPCore
import Testing

@testable import MWPKit

private final class FakeSecureStore: KeyValueSecureStore, @unchecked Sendable {
  private let lock = NSLock()
  private var items: [String: String] = [:]
  private var failReads = false
  private var failWrites = false
  var writeCount: Int { lock.withLock { writes } }
  private var writes = 0

  func set(failReads: Bool? = nil, failWrites: Bool? = nil) {
    lock.withLock {
      if let failReads { self.failReads = failReads }
      if let failWrites { self.failWrites = failWrites }
    }
  }
  func stored(_ account: String) -> String? { lock.withLock { items[account] } }
  func delete(account: String) -> Bool {
    lock.withLock {
      items[account] = nil
      return true
    }
  }
  func seed(_ value: String, account: String) { lock.withLock { items[account] = value } }

  func read(account: String) -> SecureReadResult {
    lock.withLock {
      if failReads { return .failure }
      return items[account].map { .found($0) } ?? .notFound
    }
  }
  func write(_ value: String, account: String) -> Bool {
    lock.withLock {
      writes += 1
      if failWrites { return false }
      items[account] = value
      return true
    }
  }
}

private final class StepClock: WallClock, @unchecked Sendable {
  private let lock = NSLock()
  private var t: Date
  init(_ t: Date = Date(timeIntervalSince1970: 1_800_000_000)) { self.t = t }
  func now() -> Date { lock.withLock { t } }
  func set(_ d: Date) { lock.withLock { t = d } }
}

@MainActor
private func makeService(clock: StepClock = StepClock()) -> (
  ProfileService, InMemoryFamilyStore, InMemoryOutbox, StepClock
) {
  let store = InMemoryFamilyStore()
  let outbox = InMemoryOutbox()
  return (
    ProfileService(store: store, outbox: outbox, deviceId: "dev", clock: clock), store, outbox,
    clock
  )
}

@Suite @MainActor struct ProfileServiceTests {
  @Test func nameBoundaries() async throws {
    let (svc, _, _, _) = makeService()
    _ = try await svc.create(
      name: String(repeating: "a", count: 60), symbol: "🐰", colorHex: "#F6D6E1")
    await #expect(throws: ProfileValidationError.nameTooLong) {
      try await svc.create(
        name: String(repeating: "a", count: 61), symbol: "🐰", colorHex: "#F6D6E1")
    }
    await #expect(throws: ProfileValidationError.nameEmpty) {
      try await svc.create(name: "  \n ", symbol: "🐰", colorHex: "#F6D6E1")
    }
  }

  @Test func nameCountedInScalars() async throws {
    let (svc, _, _, _) = makeService()
    // 🐿️ is 2 scalars (U+1F43F U+FE0F): 30 of them = 60, 31 = 62.
    _ = try await svc.create(
      name: String(repeating: "🐿️", count: 30), symbol: "🐰", colorHex: "#F6D6E1")
    await #expect(throws: ProfileValidationError.nameTooLong) {
      try await svc.create(
        name: String(repeating: "🐿️", count: 31), symbol: "🐰", colorHex: "#F6D6E1")
    }
  }

  @Test func nameIsTrimmed() async throws {
    let (svc, _, _, _) = makeService()
    let p = try await svc.create(name: "  Ivy\n", symbol: "🐰", colorHex: "#f6d6e1")
    #expect(p.name == "Ivy")
    #expect(p.avatar.colorHex == "#F6D6E1")
  }

  @Test func nameRejectsControlAndFormatButAllowsEmojiJoiners() async throws {
    let (svc, _, _, _) = makeService()
    for bad in ["a\u{0007}b", "a\u{200B}b", "a\u{202E}b", "a\u{2028}b"] {
      await #expect(throws: ProfileValidationError.nameInvalidCharacters) {
        try await svc.create(name: bad, symbol: "🐰", colorHex: "#F6D6E1")
      }
    }
    _ = try await svc.create(name: "👩\u{200D}👧", symbol: "🐰", colorHex: "#F6D6E1")
  }

  @Test func symbolBoundaries() async throws {
    let (svc, _, _, _) = makeService()
    _ = try await svc.create(
      name: "A", symbol: String(repeating: "x", count: 64), colorHex: "#F6D6E1")
    await #expect(throws: ProfileValidationError.symbolTooLong) {
      try await svc.create(
        name: "A", symbol: String(repeating: "x", count: 65), colorHex: "#F6D6E1")
    }
    await #expect(throws: ProfileValidationError.symbolTooLong) {
      try await svc.create(name: "A", symbol: "", colorHex: "#F6D6E1")
    }
  }

  @Test func colorValidation() async throws {
    let (svc, _, _, _) = makeService()
    for bad in ["F6D6E1", "#F6D6E", "#F6D6E1FF", "#GGGGGG", ""] {
      await #expect(throws: ProfileValidationError.badColor) {
        try await svc.create(name: "A", symbol: "🐰", colorHex: bad)
      }
    }
  }

  @Test func createWritesStoreAndOutbox() async throws {
    let (svc, store, outbox, _) = makeService()
    let p = try await svc.create(name: "Ivy", symbol: "🐰", colorHex: "#F6D6E1")
    #expect(UUID(uuidString: p.id) != nil && p.id == p.id.lowercased())
    #expect(p.deviceId == "dev")
    #expect(try await store.profiles() == [p])
    let ops = try await outbox.pending(limit: 10)
    #expect(ops.count == 1)
    #expect(ops[0].op == .profile(p))
    #expect(svc.profiles == [p])
  }

  @Test func aNewListenerIsAKidUnlessToldOtherwise() async throws {
    let (svc, store, outbox, _) = makeService()
    let kid = try await svc.create(name: "Ivy", symbol: "🐰", colorHex: "#F6D6E1")
    let grownUp = try await svc.create(
      name: "Sam", symbol: "🦉", colorHex: "#F6D6E1", kind: .grownUp)
    #expect(kid.kind == .kid)
    #expect(grownUp.kind == .grownUp)
    #expect(try await store.profiles().map(\.kind) == [.kid, .grownUp])
    // Each op in the outbox carries its kind.
    let kinds = try await outbox.pending(limit: 10).compactMap { row -> ListenerKind? in
      if case .profile(let p) = row.op { p.kind } else { nil }
    }
    #expect(kinds == [.kid, .grownUp])
  }

  @Test func changingTheKindWritesTheStoreAndQueuesTheProfile() async throws {
    let (svc, store, outbox, _) = makeService()
    let p = try await svc.create(name: "Ivy", symbol: "🐰", colorHex: "#F6D6E1")
    var edited = p
    edited.kind = .grownUp
    try await svc.update(edited)
    #expect(try await store.profiles().first?.kind == .grownUp)
    #expect(svc.profiles.first?.kind == .grownUp)
    let queued = try await outbox.pending(limit: 10)
    #expect(queued.count == 1)  // supersedes the queued create
    if case .profile(let x) = queued.first?.op {
      #expect(x.kind == .grownUp)
      #expect(x.updatedAt > p.updatedAt)  // a new write, so it wins over the old one
    } else {
      Issue.record("no profile op")
    }
  }

  /// A kind from a newer build is kept as it was: an edit that does not touch it sends it back.
  @Test func renamingKeepsAnUnknownKindAsWritten() async throws {
    let (svc, store, outbox, _) = makeService()
    var p = try await svc.create(name: "Sam", symbol: "🦉", colorHex: "#F6D6E1")
    p.kind = ListenerKind(rawValue: "teen")
    try await svc.update(p)
    var renamed = try #require(svc.profiles.first)
    renamed.name = "Samuel"
    try await svc.update(renamed)
    #expect(try await store.profiles().first?.kind.rawValue == "teen")
    if case .profile(let x) = try await outbox.pending(limit: 10).last?.op {
      #expect(x.kind.rawValue == "teen")
    } else {
      Issue.record("no profile op")
    }
  }

  @Test func renamingKeepsTheKind() async throws {
    let (svc, _, _, _) = makeService()
    var p = try await svc.create(name: "Sam", symbol: "🦉", colorHex: "#F6D6E1", kind: .grownUp)
    p.name = "Samuel"
    try await svc.update(p)
    #expect(svc.profiles.first?.kind == .grownUp)
  }

  @Test func sortOrderIsMaxPlusOne() async throws {
    let (svc, _, _, _) = makeService()
    let a = try await svc.create(name: "A", symbol: "🐰", colorHex: "#F6D6E1")
    let b = try await svc.create(name: "B", symbol: "🐰", colorHex: "#F6D6E1")
    let c = try await svc.create(name: "C", symbol: "🐰", colorHex: "#F6D6E1")
    let orders: [Int] = [a.sortOrder, b.sortOrder, c.sortOrder]
    #expect(orders == [0, 1, 2])
    #expect(svc.profiles.map(\.name) == ["A", "B", "C"])
  }

  @Test func updatedAtIsStrictlyIncreasingWithFrozenClock() async throws {
    let (svc, _, outbox, _) = makeService()
    // The outbox keeps only the latest op per profile, so read each one as it is queued.
    var stamps: [Date] = []
    func lastStamp() async throws {
      guard case .profile(let x) = try await outbox.pending(limit: 10).last?.op else {
        Issue.record("no profile op")
        return
      }
      stamps.append(x.updatedAt)
    }
    let p = try await svc.create(name: "Ivy", symbol: "🐰", colorHex: "#F6D6E1")
    try await lastStamp()
    var q = p
    q.name = "Ivy2"
    try await svc.update(q)
    try await lastStamp()
    try await svc.delete(id: p.id)
    try await lastStamp()
    #expect(stamps.count == 3)
    #expect(stamps[0] < stamps[1] && stamps[1] < stamps[2])
  }

  @Test func updateValidatesAndPersists() async throws {
    let (svc, store, outbox, _) = makeService()
    let p = try await svc.create(name: "Ivy", symbol: "🐰", colorHex: "#F6D6E1")
    var bad = p
    bad.name = ""
    await #expect(throws: ProfileValidationError.nameEmpty) { try await svc.update(bad) }
    var good = p
    good.name = " Ivy B "
    try await svc.update(good)
    #expect(try await store.profiles().first?.name == "Ivy B")
    let queued = try await outbox.pending(limit: 10)
    #expect(queued.count == 1)  // the update supersedes the queued create
    if case .profile(let x) = queued.first?.op { #expect(x.name == "Ivy B") }
  }

  @Test func deleteSoftDeletesAndSyncs() async throws {
    let (svc, store, outbox, _) = makeService()
    let p = try await svc.create(name: "Ivy", symbol: "🐰", colorHex: "#F6D6E1")
    try await svc.delete(id: p.id)
    #expect(try await store.profiles().isEmpty)
    #expect(svc.profiles.isEmpty)
    let ops = try await outbox.pending(limit: 10)
    #expect(ops.count == 1)  // the tombstone supersedes the queued create
    guard let last = ops.last, case .profile(let t) = last.op else {
      Issue.record("not profile")
      return
    }
    #expect(t.deleted && t.id == p.id)
  }

  @Test func deleteUnknownIdIsNoOp() async throws {
    let (svc, _, outbox, _) = makeService()
    try await svc.delete(id: "nope")
    #expect(try await outbox.pending(limit: 10).isEmpty)
  }
}

extension ProfileServiceTests {
  /// A profile last written by another device whose clock is ahead of ours.
  private func seedAhead(_ store: InMemoryFamilyStore, clock: StepClock) async throws -> Profile {
    let ahead = Profile(
      id: "p1", name: "Ivy", avatar: Avatar(symbol: "🐰", colorHex: "#F6D6E1"), sortOrder: 0,
      updatedAt: clock.now().addingTimeInterval(3600), deviceId: "other", deleted: false)
    try await store.upsert(ahead)
    return ahead
  }

  @Test func updateWithClockBehindStoredStampStillWins() async throws {
    let (svc, store, outbox, clock) = makeService()
    let p = try await seedAhead(store, clock: clock)
    var q = p
    q.name = "Ivy2"
    try await svc.update(q)
    #expect(try await store.profiles().first?.name == "Ivy2")
    let ops = try await outbox.pending(limit: 10)
    guard case .profile(let last) = ops.last!.op else { fatalError() }
    #expect(last.updatedAt > p.updatedAt)
  }

  @Test func deleteWithClockBehindStoredStampStillWins() async throws {
    let (svc, store, outbox, clock) = makeService()
    let p = try await seedAhead(store, clock: clock)
    try await svc.delete(id: p.id)
    #expect(try await store.profiles().isEmpty)
    let ops = try await outbox.pending(limit: 10)
    guard case .profile(let last) = ops.last!.op else { fatalError() }
    #expect(last.deleted && last.updatedAt > p.updatedAt)
  }

  @Test func concurrentCreatesGetDistinctSortOrders() async throws {
    let (svc, store, _, _) = makeService()
    async let a = svc.create(name: "A", symbol: "🐰", colorHex: "#F6D6E1")
    async let b = svc.create(name: "B", symbol: "🐰", colorHex: "#F6D6E1")
    let (pa, pb) = try await (a, b)
    #expect(pa.sortOrder != pb.sortOrder)
    #expect(Set([pa.sortOrder, pb.sortOrder]) == [0, 1])
    #expect(try await store.profiles().count == 2)
  }

  @Test func updateKeepsUnchangedLegacyFields() async throws {
    let (svc, store, _, _) = makeService()
    let legacy = Profile(
      id: "p1", name: "Ivy\u{200B}", avatar: Avatar(symbol: "🐰", colorHex: "#F6D6E1CC"),
      sortOrder: 0, updatedAt: Date(timeIntervalSince1970: 1), deviceId: "other", deleted: false)
    try await store.upsert(legacy)
    var q = legacy
    q.avatar.symbol = "🐻"
    try await svc.update(q)
    let got = try await store.profiles().first
    #expect(got?.avatar.symbol == "🐻")
    #expect(got?.avatar.colorHex == "#F6D6E1CC")
    #expect(got?.name == "Ivy\u{200B}")
  }
}

@Suite @MainActor struct ListenerSelectionTests {
  private func defaults() -> UserDefaults {
    UserDefaults(suiteName: "mwp.test.\(UUID().uuidString)")!
  }

  private func profile(_ id: String, _ order: Int, deleted: Bool = false) -> Profile {
    Profile(
      id: id, name: id, avatar: Avatar(symbol: "🐰", colorHex: "#F6D6E1"), sortOrder: order,
      updatedAt: Date(timeIntervalSince1970: 0), deviceId: "d", deleted: deleted)
  }

  @Test func titles() {
    let s = ListenerSelection(defaults: defaults())
    #expect(s.buttonTitle(names: []) == "Tap who's listening")
    #expect(s.buttonTitle(names: ["Ivy"]) == "Listen as Ivy")
    #expect(s.buttonTitle(names: ["Ivy", "Theo"]) == "Listen with Ivy and Theo")
    #expect(s.buttonTitle(names: ["Ivy", "Theo", "Mum"]) == "Listen with Ivy, Theo and Mum")
    #expect(s.buttonTitle(names: ["A", "B", "C", "D"]) == "Listen with A, B, C and D")
  }

  @Test func toggleOrdersBySortOrder() {
    let s = ListenerSelection(defaults: defaults())
    s.reconcile(with: [profile("a", 0), profile("b", 1), profile("c", 2)])
    s.toggle("c")
    s.toggle("a")
    #expect(s.selectedIds == ["a", "c"])
    s.toggle("a")
    #expect(s.selectedIds == ["c"])
  }

  @Test func reconcileDropsDeletedAndMissing() {
    let s = ListenerSelection(defaults: defaults())
    s.reconcile(with: [profile("a", 0), profile("b", 1)])
    s.toggle("a")
    s.toggle("b")
    s.reconcile(with: [profile("a", 0, deleted: true), profile("b", 1)])
    #expect(s.selectedIds == ["b"])
    s.reconcile(with: [])
    #expect(s.selectedIds.isEmpty)
  }

  @Test func reconcileBeforeProfilesLoadedKeepsSelection() {
    let d = defaults()
    d.set(["a", "b"], forKey: "mwp.listeners")
    let s = ListenerSelection(defaults: d)
    s.reconcile(with: [], loaded: false)
    #expect(s.selectedIds == ["a", "b"])
    #expect(d.stringArray(forKey: "mwp.listeners") == ["a", "b"])
    s.reconcile(with: [], loaded: true)
    #expect(s.selectedIds.isEmpty)
  }

  @Test func persistsAcrossInstances() {
    let d = defaults()
    let s = ListenerSelection(defaults: d)
    s.reconcile(with: [profile("a", 0), profile("b", 1)])
    s.toggle("b")
    #expect(d.stringArray(forKey: "mwp.listeners") == ["b"])
    #expect(ListenerSelection(defaults: d).selectedIds == ["b"])
  }
}

@Suite struct DeviceIdentityTests {
  private func key() -> String { "test.\(UUID().uuidString)" }

  @Test func notFoundGeneratesOnceAndPersistsLowercaseUUID() {
    let store = FakeSecureStore()
    let k = key()
    let a = DeviceIdentity.current(service: k, store: store)
    let b = DeviceIdentity.current(service: k, store: store)
    #expect(a == b)
    #expect(a == a.lowercased())
    #expect(UUID(uuidString: a) != nil)
    #expect(store.stored("device-id") == a)
    #expect(store.writeCount == 1)
  }

  @Test func existingValidValueIsUsed() {
    let store = FakeSecureStore()
    let existing = UUID().uuidString.lowercased()
    store.seed(existing, account: "device-id")
    #expect(DeviceIdentity.current(service: key(), store: store) == existing)
    #expect(store.writeCount == 0)
  }

  @Test func corruptValueIsReplacedAndPersisted() {
    let store = FakeSecureStore()
    store.seed("NOT-A-UUID", account: "device-id")
    let id = DeviceIdentity.current(service: key(), store: store)
    #expect(UUID(uuidString: id) != nil)
    #expect(store.stored("device-id") == id)
  }

  @Test func readFailureYieldsStableProcessIdAndNeverOverwrites() {
    let store = FakeSecureStore()
    let existing = UUID().uuidString.lowercased()
    store.seed(existing, account: "device-id")
    store.set(failReads: true)
    let k = key()
    let a = DeviceIdentity.current(service: k, store: store)
    let b = DeviceIdentity.current(service: k, store: store)
    #expect(a == b)
    #expect(store.writeCount == 0)
    #expect(store.stored("device-id") == existing)
  }

  @Test func unpersistedIdRetriesPersistingLater() {
    let store = FakeSecureStore()
    store.set(failWrites: true)
    let k = key()
    let a = DeviceIdentity.current(service: k, store: store)
    #expect(store.stored("device-id") == nil)
    store.set(failWrites: false)
    let b = DeviceIdentity.current(service: k, store: store)
    #expect(a == b)
    #expect(store.stored("device-id") == a)
  }

  @Test func standingTellsAnEarlierLaunchFromAFreshOrUnsettledId() {
    // An id an earlier launch stored.
    let had = FakeSecureStore()
    had.seed(UUID().uuidString.lowercased(), account: "device-id")
    let a = key()
    _ = DeviceIdentity.current(service: a, store: had)
    #expect(DeviceIdentity.standing(service: a) == .established)

    // Nothing stored (a first launch, or a restored phone: the item is this device only).
    let none = FakeSecureStore()
    let b = key()
    _ = DeviceIdentity.current(service: b, store: none)
    #expect(DeviceIdentity.standing(service: b) == .fresh)

    // The Keychain could not be read.
    let broken = FakeSecureStore()
    broken.set(failReads: true)
    let c = key()
    _ = DeviceIdentity.current(service: c, store: broken)
    #expect(DeviceIdentity.standing(service: c) == .unsettled)

    // Or written.
    let readOnly = FakeSecureStore()
    readOnly.set(failWrites: true)
    let d = key()
    _ = DeviceIdentity.current(service: d, store: readOnly)
    #expect(DeviceIdentity.standing(service: d) == .unsettled)
  }

  @Test func memoisedIdWinsWithinProcessEvenIfStoreChanges() {
    let store = FakeSecureStore()
    store.set(failReads: true)
    let k = key()
    let a = DeviceIdentity.current(service: k, store: store)
    store.set(failReads: false)
    store.seed(UUID().uuidString.lowercased(), account: "device-id")
    #expect(DeviceIdentity.current(service: k, store: store) == a)
  }
}

@Suite struct AvatarCatalogTests {
  @Test func sizesAndValidity() {
    #expect(AvatarCatalog.symbols.count == 12)
    #expect(AvatarCatalog.colors.count == 8)
    #expect(Set(AvatarCatalog.colors).count == 8)
    for c in AvatarCatalog.colors {
      #expect(c.utf8.count == 7 && c.hasPrefix("#") && c == c.uppercased())
    }
  }
}
