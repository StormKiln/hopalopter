import Foundation
import MWPCore
import Testing

typealias StoreFactory = @Sendable () throws -> any FamilyStore

let storeFactories: [StoreFactory] = [
  { InMemoryFamilyStore() },
  { try SwiftDataFamilyStore.make(inMemory: true) },
]

/// Seconds since the epoch whose millisecond is awkward as a Double: not exactly representable,
/// just under a millisecond boundary, large, and at the boundaries of the wire's range.
let awkwardStamps: [Double] = [
  1_700_000_000.002,  // decodes as 1700000000.0019999...
  1_700_000_000.001, 1_700_000_000.007, 1_700_000_000.0295, 1_577_836_800.001, 1_924_991_999.999,
  0.001, 0.003, 5.0,
]

private let fixedUUID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

private func prog(
  pos: Double, at: Date, dev: String, profile: String = "p1", episode: String = "e1"
) -> EpisodeProgress {
  EpisodeProgress(
    profileId: profile, episodeId: episode, positionSec: pos, updatedAt: at, deviceId: dev)
}

private func heart(
  _ on: Bool = true, at: Date = t(1), dev: String = "a", profile: String = "p1",
  episode: String = "e1"
) -> Favourite {
  Favourite(
    profileId: profile, episodeId: episode, isFavourite: on, updatedAt: at, deviceId: dev)
}

private func event(
  id: UUID = UUID(), profile: String = "p1", episode: String = "e1"
) -> ListenEvent {
  ListenEvent(id: id, profileId: profile, episodeId: episode, completedAt: t(1), deviceId: "a")
}

private func profile(
  _ id: String = "p1", name: String = "Ada", sort: Int = 0, at: Date = t(1), dev: String = "a",
  deleted: Bool = false, kind: ListenerKind = .kid
) -> Profile {
  Profile(
    id: id, name: name, avatar: Avatar(symbol: "star", colorHex: "#FFAA00"), sortOrder: sort,
    updatedAt: at, deviceId: dev, deleted: deleted, kind: kind)
}

/// Expects the stored profiles to have these kinds, in order, and on a failure says which
/// profiles were stored (kind, stamp, device) so a CI log is enough to see why.
private func expectKinds(
  _ s: any FamilyStore, _ want: [ListenerKind], _ step: String,
  sourceLocation: SourceLocation = #_sourceLocation
) async throws {
  let ps = try await s.profiles()
  #expect(ps.map(\.kind) == want, "\(step): \(shown(ps))", sourceLocation: sourceLocation)
}

@Suite struct MergeTests {
  @Test func laterDateWins() {
    #expect(Merge.wins((t(2), "a"), over: (t(1), "z")))
    #expect(!Merge.wins((t(1), "z"), over: (t(2), "a")))
  }
  @Test func tieBreaksByDeviceId() {
    #expect(Merge.wins((t(1), "b"), over: (t(1), "a")))
    #expect(!Merge.wins((t(1), "a"), over: (t(1), "b")))
  }
  @Test func comparesAtMillisecondGranularity() {
    // 0.3 ms apart, same millisecond: later sub-ms from "a" must lose to "b".
    #expect(Merge.wins((t(1.0000), "b"), over: (t(1.0003), "a")))
    #expect(!Merge.wins((t(1.0003), "a"), over: (t(1.0000), "b")))
  }
  @Test func fullyEqualDoesNotWin() {
    #expect(!Merge.wins((t(1), "a"), over: (t(1), "a")))
  }
  /// A date that is not exactly its millisecond (a Double cannot hold most of them) is still that
  /// millisecond: two spellings of one stamp never win over each other, and the next millisecond
  /// always wins, whatever the device ids.
  @Test(arguments: awkwardStamps)
  func anAwkwardStampIsItsMillisecondOnly(stamp: Double) {
    let ms = Double(epochMillis(t(stamp)))
    let spellings = [t(stamp), t(ms / 1000), t((ms + 0.9) / 1000)]
    for a in spellings {
      for b in spellings {
        #expect(!Merge.wins((a, "a"), over: (b, "a")), "\(epochMillis(a)) vs \(epochMillis(b))")
        #expect(Merge.wins((a, "b"), over: (b, "a")))
        #expect(!Merge.wins((a, "a"), over: (b, "b")))
      }
      #expect(Merge.wins((t((ms + 1) / 1000), "a"), over: (a, "z")))
      #expect(!Merge.wins((t((ms - 1) / 1000), "z"), over: (a, "a")))
    }
  }
}

@Suite struct FamilyStoreContractTests {
  @Test(arguments: storeFactories)
  func aBatchOfPlacesMergesEachLikeSingleUpserts(make: StoreFactory) async throws {
    let s = try make()
    try await s.upsert(prog(pos: 50, at: t(10), dev: "a", profile: "p1"))
    try await s.upsert(
      [
        prog(pos: 20, at: t(5), dev: "b", profile: "p1"),  // older: loses
        prog(pos: 30, at: t(5), dev: "b", profile: "p2"),
        prog(pos: 40, at: t(6), dev: "b", profile: "p3", episode: "e2"),
      ])
    #expect(try await s.progress(profileId: "p1", episodeId: "e1")?.positionSec == 50)
    #expect(try await s.progress(profileId: "p2", episodeId: "e1")?.positionSec == 30)
    #expect(try await s.progress(profileId: "p3", episodeId: "e2")?.positionSec == 40)
    try await s.upsert([EpisodeProgress]())  // nothing to write
    #expect(try await s.progress(profileId: "p2", episodeId: "e1")?.positionSec == 30)
  }

  @Test(arguments: storeFactories)
  func olderProgressDoesNotOverwrite(make: StoreFactory) async throws {
    let s = try make()
    try await s.upsert(prog(pos: 50, at: t(10), dev: "a"))
    try await s.upsert(prog(pos: 20, at: t(5), dev: "b"))
    #expect(try await s.progress(profileId: "p1", episodeId: "e1")?.positionSec == 50)
  }

  @Test(arguments: storeFactories)
  func equalTimestampTieBreaksByDeviceId(make: StoreFactory) async throws {
    let s1 = try make()
    try await s1.upsert(prog(pos: 10, at: t(5), dev: "a"))
    try await s1.upsert(prog(pos: 20, at: t(5), dev: "b"))
    #expect(try await s1.progress(profileId: "p1", episodeId: "e1")?.positionSec == 20)
    let s2 = try make()
    try await s2.upsert(prog(pos: 20, at: t(5), dev: "b"))
    try await s2.upsert(prog(pos: 10, at: t(5), dev: "a"))
    #expect(try await s2.progress(profileId: "p1", episodeId: "e1")?.positionSec == 20)
  }

  @Test(arguments: storeFactories)
  func exactDuplicateIsNoOp(make: StoreFactory) async throws {
    let s = try make()
    try await s.upsert(prog(pos: 10, at: t(5), dev: "a"))
    try await s.upsert(prog(pos: 99, at: t(5), dev: "a"))
    #expect(try await s.progress(profileId: "p1", episodeId: "e1")?.positionSec == 10)
  }

  @Test(arguments: storeFactories)
  func stateIsLastWriterWins(make: StoreFactory) async throws {
    let s = try make()
    try await s.upsert(
      ProfileState(profileId: "p1", lastEpisodeId: "e2", updatedAt: t(10), deviceId: "a"))
    try await s.upsert(
      ProfileState(profileId: "p1", lastEpisodeId: "e1", updatedAt: t(5), deviceId: "b"))
    #expect(try await s.state(profileId: "p1")?.lastEpisodeId == "e2")
    #expect(try await s.state(profileId: "none") == nil)
  }

  @Test(arguments: storeFactories)
  func stateTieBreaksByDeviceId(make: StoreFactory) async throws {
    let s = try make()
    try await s.upsert(
      ProfileState(profileId: "p1", lastEpisodeId: "ea", updatedAt: t(5), deviceId: "a"))
    try await s.upsert(
      ProfileState(profileId: "p1", lastEpisodeId: "eb", updatedAt: t(5), deviceId: "b"))
    try await s.upsert(
      ProfileState(profileId: "p1", lastEpisodeId: "ec", updatedAt: t(5), deviceId: "a"))
    #expect(try await s.state(profileId: "p1")?.lastEpisodeId == "eb")
  }

  @Test(arguments: storeFactories)
  func progressIsIsolatedPerProfile(make: StoreFactory) async throws {
    let s = try make()
    try await s.upsert(prog(pos: 10, at: t(1), dev: "a", profile: "p1"))
    try await s.upsert(prog(pos: 99, at: t(9), dev: "a", profile: "p2"))
    #expect(try await s.progress(profileId: "p1", episodeId: "e1")?.positionSec == 10)
    #expect(try await s.progress(profileId: "p2", episodeId: "e1")?.positionSec == 99)
  }

  @Test(arguments: storeFactories)
  func stateIsIsolatedPerProfile(make: StoreFactory) async throws {
    let s = try make()
    try await s.upsert(
      ProfileState(profileId: "p1", lastEpisodeId: "e1", updatedAt: t(1), deviceId: "a"))
    try await s.upsert(
      ProfileState(profileId: "p2", lastEpisodeId: "e2", updatedAt: t(9), deviceId: "a"))
    #expect(try await s.state(profileId: "p1")?.lastEpisodeId == "e1")
    #expect(try await s.state(profileId: "p2")?.lastEpisodeId == "e2")
  }

  @Test(arguments: storeFactories)
  func profileLWWAndSorting(make: StoreFactory) async throws {
    let s = try make()
    try await s.upsert(profile("p1", name: "New", sort: 2, at: t(10)))
    try await s.upsert(profile("p1", name: "Old", sort: 2, at: t(5)))
    try await s.upsert(profile("p2", name: "Bee", sort: 1))
    let ps = try await s.profiles()
    #expect(ps.map(\.id) == ["p2", "p1"])
    #expect(ps.last?.name == "New")
  }

  @Test(arguments: storeFactories)
  func profileKindIsStoredAndMergesWithTheRestOfTheProfile(make: StoreFactory) async throws {
    let s = try make()
    try await s.upsert(profile("p1", at: t(5), kind: .grownUp))
    try await s.upsert(profile("p2", at: t(5)))
    #expect(try await s.profiles().map(\.kind) == [.grownUp, .kid])
    // A later write changes it; an older one does not.
    try await s.upsert(profile("p1", at: t(9), kind: .kid))
    try await s.upsert(profile("p1", at: t(7), kind: .grownUp))
    #expect(try await s.profiles().first?.kind == .kid)
  }

  @Test(arguments: storeFactories)
  func applyingAProfileOpSetsTheKind(make: StoreFactory) async throws {
    let s = try make()
    try await s.apply(.profile(profile("p1", at: t(5), kind: .grownUp)))
    try await s.apply(.profile(profile("p1", at: t(5), kind: .grownUp)))  // replay: a no-op
    #expect(try await s.profiles().map(\.kind) == [.grownUp])
    try await s.apply(.profile(profile("p1", at: t(3), kind: .kid)))  // older: loses
    #expect(try await s.profiles().map(\.kind) == [.grownUp])
  }

  /// A store that read a profile written before kinds holds it as a kid. The same write, replayed
  /// with its kind (equal stamp), fills the kind in; it never turns a grown-up back into a kid,
  /// and a different stamp merges as always.
  @Test(arguments: storeFactories)
  func aReplayedProfileWithTheSameStampFillsInTheKind(make: StoreFactory) async throws {
    let s = try make()
    try await s.upsert(profile("p1", name: "Ada", at: t(5), dev: "a"))  // read without a kind
    try await s.apply(.profile(profile("p1", name: "Ada", at: t(5), dev: "a", kind: .grownUp)))
    try await expectKinds(s, [.grownUp], "the same stamp fills the kind in")
    // Not downwards: the same stamp arriving as the default (a backend that dropped the kind).
    try await s.apply(.profile(profile("p1", name: "Ada", at: t(5), dev: "a")))
    try await expectKinds(s, [.grownUp], "the default never turns a grown-up back")
    // Only the kind is filled in, and only for the same write.
    try await s.upsert(profile("p2", name: "Bee", sort: 1, at: t(5), dev: "a"))
    try await s.apply(
      .profile(profile("p2", name: "Other", sort: 1, at: t(5), dev: "b", kind: .grownUp)))
    try await s.apply(
      .profile(profile("p2", name: "Other", sort: 1, at: t(4), dev: "a", kind: .grownUp)))
    // dev "b" is a later write
    try await expectKinds(s, [.grownUp, .grownUp], "a later write and an older one")
    let merged = try await s.profiles()
    #expect(merged.map(\.name) == ["Ada", "Other"], "\(shown(merged))")
    let unknown = ListenerKind(rawValue: "teen")
    try await s.upsert(profile("p3", sort: 2, at: t(5), dev: "a"))
    try await s.apply(.profile(profile("p3", sort: 2, at: t(5), dev: "a", kind: unknown)))
    let ps = try await s.profiles()
    #expect(ps.last?.kind == unknown, "an unknown kind fills in too: \(shown(ps))")
  }

  /// The stamp is the millisecond, however the `Date` came by it: the wire floors a sub-millisecond
  /// date, and a decoded "...00.002Z" can be 0.0019999... of a second. Both stores must treat
  /// those as the same write, and the next millisecond as another.
  @Test(arguments: storeFactories, awkwardStamps)
  func aSameStampThatIsNotExactlyRepresentableStillFillsInTheKind(
    make: StoreFactory, stamp: Double
  ) async throws {
    let s = try make()
    let ms = Double(epochMillis(t(stamp)))
    let sameMs = [
      stamp, Date(timeIntervalSince1970: ms / 1000).timeIntervalSince1970,
      (ms + 0.9) / 1000,  // sub-millisecond: the wire would floor it to the same millisecond
    ]
    for (i, same) in sameMs.enumerated() {
      let id = "p\(i)"
      try await s.upsert(profile(id, sort: i, at: t(stamp), dev: "a"))
      try await s.apply(.profile(profile(id, sort: i, at: t(same), dev: "a", kind: .grownUp)))
    }
    try await expectKinds(s, [.grownUp, .grownUp, .grownUp], "same millisecond, stamp \(stamp)")
    // The next millisecond is a different write: it is not the same stamp, so only a win changes it.
    try await s.upsert(profile("q", sort: 9, at: t(stamp), dev: "a"))
    try await s.apply(
      .profile(
        profile("q", name: "Newer", sort: 9, at: t((ms - 1) / 1000), dev: "a", kind: .grownUp)))
    let ps = try await s.profiles()
    #expect(ps.last?.kind == .kid, "an earlier millisecond is not the same write: \(shown(ps))")
  }

  @Test(arguments: storeFactories)
  func anUnknownKindIsKept(make: StoreFactory) async throws {
    let s = try make()
    let unknown = ListenerKind(rawValue: "teen")
    try await s.upsert(profile("p1", kind: unknown))
    #expect(try await s.profiles().first?.kind == unknown)
  }

  @Test(arguments: storeFactories)
  func profileTieBreaksByDeviceId(make: StoreFactory) async throws {
    let s = try make()
    try await s.upsert(profile(name: "A", at: t(5), dev: "a"))
    try await s.upsert(profile(name: "B", at: t(5), dev: "b"))
    try await s.upsert(profile(name: "C", at: t(5), dev: "a"))
    #expect(try await s.profiles().first?.name == "B")
  }

  @Test(arguments: storeFactories)
  func deletedProfilesHidden(make: StoreFactory) async throws {
    let s = try make()
    try await s.upsert(profile(at: t(1)))
    try await s.upsert(profile(at: t(2), deleted: true))
    #expect(try await s.profiles().isEmpty)
    try await s.upsert(profile(at: t(1)))  // older revive ignored
    #expect(try await s.profiles().isEmpty)
  }

  @Test(arguments: storeFactories)
  func listenEventsAreIdempotent(make: StoreFactory) async throws {
    let s = try make()
    let e = event(id: fixedUUID)
    try await s.insert(e)
    try await s.insert(e)
    #expect(try await s.listenCount(profileId: "p1", episodeId: "e1") == 1)
  }

  @Test(arguments: storeFactories)
  func countsArePerProfile(make: StoreFactory) async throws {
    let s = try make()
    try await s.insert(event(profile: "p1"))
    try await s.insert(event(profile: "p1"))
    try await s.insert(event(profile: "p2"))
    #expect(try await s.listenCount(profileId: "p1", episodeId: "e1") == 2)
    #expect(try await s.listenCount(profileId: "p2", episodeId: "e1") == 1)
    #expect(try await s.listenCount(profileId: "p3", episodeId: "e1") == 0)
  }

  @Test(arguments: storeFactories)
  func theLastListenIsTheLatestOfTheProfilesOwn(make: StoreFactory) async throws {
    let s = try make()
    func heard(_ profile: String, _ episode: String, _ at: Double) async throws {
      try await s.insert(
        ListenEvent(
          id: UUID(), profileId: profile, episodeId: episode, completedAt: t(at), deviceId: "a"))
    }
    #expect(try await s.lastListen(profileId: "p1", episodeId: "e1") == nil)
    try await heard("p1", "e1", 5)
    try await heard("p1", "e1", 9)
    try await heard("p1", "e1", 7)
    try await heard("p1", "e2", 20)
    try await heard("p2", "e1", 30)
    #expect(try await s.lastListen(profileId: "p1", episodeId: "e1") == t(9))
  }

  @Test(arguments: storeFactories)
  func applyingSameOpTwiceIsNoOp(make: StoreFactory) async throws {
    let s = try make()
    let ev = event(id: fixedUUID)
    try await s.apply(.listen(ev))
    try await s.apply(.listen(ev))
    #expect(try await s.listenCount(profileId: "p1", episodeId: "e1") == 1)
    let p = prog(pos: 10, at: t(5), dev: "a")
    try await s.apply(.progress(p))
    try await s.apply(.progress(p))
    #expect(try await s.progress(profileId: "p1", episodeId: "e1") == p)
  }

  @Test(arguments: storeFactories)
  func applyOlderRemoteProgressLosesToNewerLocal(make: StoreFactory) async throws {
    let s = try make()
    try await s.upsert(prog(pos: 50, at: t(10), dev: "a"))
    try await s.apply(.progress(prog(pos: 20, at: t(5), dev: "b")))
    #expect(try await s.progress(profileId: "p1", episodeId: "e1")?.positionSec == 50)
  }

  @Test(arguments: storeFactories)
  func applyRoutesEveryOpType(make: StoreFactory) async throws {
    let s = try make()
    try await s.apply(.profile(profile()))
    try await s.apply(
      .state(ProfileState(profileId: "p1", lastEpisodeId: "e9", updatedAt: t(1), deviceId: "a")))
    #expect(try await s.profiles().count == 1)
    #expect(try await s.state(profileId: "p1")?.lastEpisodeId == "e9")
  }

  // MARK: Favourites

  @Test(arguments: storeFactories)
  func favouriteRoundTripsAndUnheartLeavesTheList(make: StoreFactory) async throws {
    let s = try make()
    try await s.setFavourite(heart(true, at: t(1)))
    #expect(try await s.favourite(profileId: "p1", episodeId: "e1") == heart(true, at: t(1)))
    #expect(try await s.favourites(profileId: "p1").map(\.episodeId) == ["e1"])
    try await s.setFavourite(heart(false, at: t(2)))
    // The cleared heart is kept (it must win LWW against older hearts) but not listed.
    #expect(try await s.favourite(profileId: "p1", episodeId: "e1")?.isFavourite == false)
    #expect(try await s.favourites(profileId: "p1").isEmpty)
    try await s.setFavourite(heart(true, at: t(3)))
    #expect(try await s.favourites(profileId: "p1").map(\.episodeId) == ["e1"])
  }

  @Test(arguments: storeFactories)
  func olderFavouriteDoesNotOverwriteNewer(make: StoreFactory) async throws {
    let s = try make()
    try await s.setFavourite(heart(false, at: t(10), dev: "a"))
    try await s.setFavourite(heart(true, at: t(5), dev: "b"))
    #expect(try await s.favourite(profileId: "p1", episodeId: "e1")?.isFavourite == false)
    try await s.setFavourite(heart(true, at: t(11), dev: "a"))
    #expect(try await s.favourite(profileId: "p1", episodeId: "e1")?.isFavourite == true)
  }

  @Test(arguments: storeFactories)
  func favouriteTieBreaksByDeviceIdInAnyOrder(make: StoreFactory) async throws {
    let low = heart(true, at: t(5), dev: "a")
    let high = heart(false, at: t(5), dev: "b")
    let s1 = try make()
    try await s1.setFavourite(low)
    try await s1.setFavourite(high)
    let s2 = try make()
    try await s2.setFavourite(high)
    try await s2.setFavourite(low)
    for s in [s1, s2] {
      #expect(try await s.favourite(profileId: "p1", episodeId: "e1") == high)
    }
  }

  @Test(arguments: storeFactories)
  func exactDuplicateFavouriteIsNoOp(make: StoreFactory) async throws {
    let s = try make()
    try await s.setFavourite(heart(true, at: t(5), dev: "a"))
    try await s.setFavourite(heart(false, at: t(5), dev: "a"))
    #expect(try await s.favourite(profileId: "p1", episodeId: "e1")?.isFavourite == true)
  }

  @Test(arguments: storeFactories)
  func applyRoutesFavouritesWithLWWAndIsIdempotent(make: StoreFactory) async throws {
    let s = try make()
    let newer = heart(true, at: t(10), dev: "a")
    try await s.apply(.favourite(newer))
    try await s.apply(.favourite(newer))
    try await s.apply(.favourite(heart(false, at: t(5), dev: "b")))  // older remote loses
    #expect(try await s.favourite(profileId: "p1", episodeId: "e1") == newer)
    try await s.apply(.favourite(heart(false, at: t(20), dev: "b")))  // newer remote wins
    #expect(try await s.favourites(profileId: "p1").isEmpty)
  }

  @Test(arguments: storeFactories)
  func favouritesAreIsolatedPerProfileAndListed(make: StoreFactory) async throws {
    let s = try make()
    try await s.setFavourite(heart(profile: "p1", episode: "e2"))
    try await s.setFavourite(heart(profile: "p1", episode: "e1"))
    try await s.setFavourite(heart(profile: "p2", episode: "e3"))
    try await s.setFavourite(heart(false, profile: "p1", episode: "e4"))
    #expect(try await s.favourites(profileId: "p1").map(\.episodeId) == ["e1", "e2"])
    #expect(try await s.favourites(profileId: "p2").map(\.episodeId) == ["e3"])
    #expect(try await s.favourites(profileId: "p3").isEmpty)
  }

  @Test(arguments: storeFactories)
  func deletedProfilesFavouritesAreNotReturned(make: StoreFactory) async throws {
    let s = try make()
    try await s.upsert(profile("p1", at: t(1)))
    try await s.setFavourite(heart())
    #expect(try await s.favourites(profileId: "p1").count == 1)
    try await s.upsert(profile("p1", at: t(2), deleted: true))
    #expect(try await s.favourites(profileId: "p1").isEmpty)
    // A favourite that arrives for an unknown profile (op order) is kept for when it appears.
    try await s.setFavourite(heart(profile: "later"))
    #expect(try await s.favourites(profileId: "later").count == 1)
  }

  // MARK: Removing everything (switching family)

  @Test(arguments: storeFactories)
  func removeAllClearsEveryKindOfRecordAndTheStoreStaysUsable(make: StoreFactory) async throws {
    let s = try make()
    try await s.upsert(profile("p1", at: t(1)))
    try await s.upsert(profile("p2", at: t(1), deleted: true))  // a tombstone goes too
    try await s.upsert(prog(pos: 5, at: t(1), dev: "a"))
    try await s.upsert(
      ProfileState(profileId: "p1", lastEpisodeId: "e1", updatedAt: t(1), deviceId: "a"))
    try await s.setFavourite(heart())
    try await s.insert(event(id: fixedUUID))

    try await s.removeAll()

    #expect(try await s.profiles().isEmpty)
    #expect(try await s.progress(profileId: "p1", episodeId: "e1") == nil)
    #expect(try await s.state(profileId: "p1") == nil)
    #expect(try await s.favourite(profileId: "p1", episodeId: "e1") == nil)
    #expect(try await s.favourites(profileId: "p1").isEmpty)
    #expect(try await s.listenCount(profileId: "p1", episodeId: "e1") == 0)

    // Nothing of the old rows takes part in a later merge: an older write is accepted again, and
    // the same listen id is not "already seen".
    try await s.upsert(profile("p1", name: "Other", at: t(0)))
    #expect(try await s.profiles().map(\.name) == ["Other"])
    try await s.insert(event(id: fixedUUID))
    #expect(try await s.listenCount(profileId: "p1", episodeId: "e1") == 1)
  }
}
