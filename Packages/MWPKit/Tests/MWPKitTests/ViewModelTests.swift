import Foundation
import MWPCore
import Testing

@testable import MWPKit

// MARK: - Fixtures

private let ivy = "11111111-0000-0000-0000-000000000001"
private let theo = "22222222-0000-0000-0000-000000000002"
private let mum = "33333333-0000-0000-0000-000000000003"
private let t0 = Date(timeIntervalSince1970: 1_000_000_000)

private final class FixedClock: WallClock, @unchecked Sendable {
  private let date: Date
  init(_ date: Date) { self.date = date }
  func now() -> Date { date }
}

private let utc: Calendar = {
  var c = Calendar(identifier: .gregorian)
  c.timeZone = TimeZone(identifier: "UTC")!
  return c
}()

/// 2026-12-08 at `hour`:`minute` UTC.
private func at(_ hour: Int, _ minute: Int = 0) -> FixedClock {
  FixedClock(
    utc.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: hour, minute: minute))!)
}

/// legends: subtitle "Legends"; s1 = stories 10...18 (900 s, ids l1-10...), s2 = stories 1, 2.
/// tales: no subtitle, one season, one story (d1).
private func testCatalog() -> Catalog {
  var episodes: [Episode] = []
  func ep(_ id: String, _ season: String, _ n: Int, _ dur: Double = 900) -> Episode {
    Episode(
      id: id, seasonId: season, number: n, title: "Story \(id)", durationSec: dur,
      audioPath: "\(id).m4a", format: .m4a, sizeBytes: 1, sha256: "x", order: n)
  }
  for n in 10...18 { episodes.append(ep("l1-\(n)", "l1", n)) }
  episodes.append(ep("l2-1", "l2", 1))
  episodes.append(ep("l2-2", "l2", 2))
  episodes.append(ep("d1", "t1", 1, 30))
  return Catalog(
    version: 1,
    collections: [
      StoryCollection(
        id: "legends", title: "Legends of Magic Woods", subtitle: "Legends", artwork: "a.jpg",
        order: 1),
      StoryCollection(id: "tales", title: "Tales", order: 2),
    ],
    seasons: [
      Season(
        id: "l1", collectionId: "legends", number: 1, title: "Season 1", order: 1, sizeBytes: 1),
      Season(
        id: "l2", collectionId: "legends", number: 2, title: "Season 2", order: 2, sizeBytes: 1),
      Season(id: "t1", collectionId: "tales", number: 1, title: "Season 1", order: 1, sizeBytes: 1),
    ],
    episodes: episodes)
}

@MainActor private struct VMHarness {
  let catalog: CatalogStore
  let store = InMemoryFamilyStore()
  let service: ProfileService
  let favourites: FavouritesService
  let selection: ListenerSelection
  let engine: PlaybackEngine
  let player = FakeAudioPlayer()
  let defaultsName = UUID().uuidString
  /// Where the catalog is served from: rewrite `catalog.json` and `catalog.load()` to change it.
  let catalogDir: URL

  init(
    clock: any WallClock = at(12),
    random: any RandomNumberGenerator = SystemRandomNumberGenerator(),
    isOnline: @escaping @MainActor () -> Bool = { true }
  ) async throws {
    let dir = tempDir()
    catalogDir = dir
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try JSONEncoder().encode(testCatalog()).write(to: dir.appendingPathComponent("catalog.json"))
    catalog = CatalogStore(
      provider: FixedProvider(endpoint: ContentEndpoint(cdnBase: dir, audioKey: "")),
      cacheDirectory: dir)
    await catalog.load()
    try #require(catalog.index != nil)
    service = ProfileService(store: store, outbox: InMemoryOutbox(), deviceId: "dev", clock: clock)
    favourites = FavouritesService(
      store: store, outbox: InMemoryOutbox(), deviceId: "dev", clock: clock)
    selection = ListenerSelection(defaults: UserDefaults(suiteName: defaultsName)!)
    engine = PlaybackEngine(
      player: player, catalog: catalog, endpoint: FixedProvider(endpoint: audioCDN),
      files: FakeFiles(), prefetcher: nil, store: store, outbox: InMemoryOutbox(),
      deviceId: "dev", clock: TickingClock(), isOnline: isOnline, random: random)
    for (i, (id, name, symbol, color)) in [
      (ivy, "Ivy", "🐰", "#F6D6E1"), (theo, "Theo", "🐻", "#D5E6F7"),
      (mum, "Mum", "🦊", "#FAD7A0"),
    ].enumerated() {
      try await store.upsert(
        Profile(
          id: id, name: name, avatar: Avatar(symbol: symbol, colorHex: color), sortOrder: i,
          updatedAt: t0, deviceId: "dev", deleted: false))
    }
    try await service.refresh()
  }

  func select(_ ids: String...) async {
    for id in ids { selection.toggle(id) }
    selection.reconcile(with: service.profiles)
    await engine.changeListeners(selection.selectedIds)
  }

  /// The suite the selection and the Home model keep their settings in.
  var defaults: UserDefaults { UserDefaults(suiteName: defaultsName)! }

  func home(clock: any WallClock = at(12)) -> HomeModel {
    HomeModel(
      catalog: catalog, engine: engine, store: store, profiles: service, favourites: favourites,
      selection: selection, defaults: defaults, calendar: utc, clock: clock)
  }

  func collection(
    _ id: String = "legends", downloads: [String: DownloadState] = [:]
  ) -> CollectionModel {
    CollectionModel(
      collectionId: id, catalog: catalog, engine: engine, store: store, profiles: service,
      selection: selection, downloadState: { downloads[$0] })
  }

  func favouritesModel() -> FavouritesModel {
    FavouritesModel(favourites: favourites, profiles: service, selection: selection)
  }

  func search() -> SearchModel {
    SearchModel(
      catalog: catalog, engine: engine, store: store, profiles: service, selection: selection)
  }

  func nowPlaying() -> NowPlayingModel {
    NowPlayingModel(engine: engine, catalog: catalog, profiles: service)
  }

  func seed(_ profile: String, _ episode: String, position: Double) async throws {
    try await store.upsert(
      EpisodeProgress(
        profileId: profile, episodeId: episode, positionSec: position, updatedAt: t0,
        deviceId: "dev"))
  }

  func setState(_ profile: String, _ episode: String, _ at: Date = t0) async throws {
    try await store.upsert(
      ProfileState(profileId: profile, lastEpisodeId: episode, updatedAt: at, deviceId: "dev"))
  }

  func listen(_ profile: String, _ episode: String, times: Int) async throws {
    for _ in 0..<times {
      try await store.insert(
        ListenEvent(
          id: UUID(), profileId: profile, episodeId: episode, completedAt: t0, deviceId: "dev"))
    }
  }
}

/// Store whose `listenCount` can be held, to overlap two model refreshes deterministically.
private actor HeldListenStore: FamilyStore {
  let inner: InMemoryFamilyStore
  private var holding = false
  private var waiters: [CheckedContinuation<Void, Never>] = []
  init(_ inner: InMemoryFamilyStore) { self.inner = inner }

  /// Calls from now on wait until `release()`.
  func hold() { holding = true }
  /// Later calls pass; calls already waiting stay held.
  func passLaterCalls() { holding = false }
  func release() {
    holding = false
    for w in waiters { w.resume() }
    waiters = []
  }
  var waiting: Int { waiters.count }

  func profiles() async throws -> [Profile] { try await inner.profiles() }
  func upsert(_ p: Profile) async throws { try await inner.upsert(p) }
  func progress(profileId: String, episodeId: String) async throws -> EpisodeProgress? {
    try await inner.progress(profileId: profileId, episodeId: episodeId)
  }
  func upsert(_ p: EpisodeProgress) async throws { try await inner.upsert(p) }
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
    if holding { await withCheckedContinuation { waiters.append($0) } }
    return try await inner.listenCount(profileId: profileId, episodeId: episodeId)
  }
  func lastListen(profileId: String, episodeId: String) async throws -> Date? {
    try await inner.lastListen(profileId: profileId, episodeId: episodeId)
  }
  func removeAll() async throws { try await inner.removeAll() }
}

/// Starts `refresh` while the store holds reads, switches the selection from Ivy to Theo,
/// runs `refresh` again to completion, then lets the first (now stale) one finish.
@MainActor private func overlapRefreshes(
  _ h: VMHarness, _ store: HeldListenStore, _ refresh: @escaping @MainActor () async -> Void
) async {
  await h.select(ivy)
  await store.hold()
  let first = Task { @MainActor in await refresh() }
  while await store.waiting == 0 { await Task.yield() }
  await store.passLaterCalls()
  await h.select(ivy, theo)  // Ivy off, Theo on
  await refresh()
  await store.release()
  await first.value
}

// MARK: - Formatting

@Suite struct StoryTextTests {
  @Test func joinsNames() {
    #expect(StoryText.joinedNames([]) == "")
    #expect(StoryText.joinedNames(["Ivy"]) == "Ivy")
    #expect(StoryText.joinedNames(["Ivy", "Theo"]) == "Ivy and Theo")
    #expect(StoryText.joinedNames(["Ivy", "Theo", "Mum"]) == "Ivy, Theo and Mum")
  }

  @Test func clockFormats() {
    #expect(StoryText.clock(0) == "0:00")
    #expect(StoryText.clock(341.9) == "5:41")
    #expect(StoryText.clock(3599) == "59:59")
    #expect(StoryText.clock(3723) == "1:02:03")
    #expect(StoryText.clock(-4) == "0:00")
    #expect(StoryText.remainingClock(552) == "\u{2212}9:12")
    #expect(StoryText.remainingClock(551.2) == "\u{2212}9:12")
    #expect(StoryText.remainingClock(3723) == "\u{2212}1:02:03")
    #expect(StoryText.remainingClock(0) == "\u{2212}0:00")
  }

  @Test func minutesLeft() {
    #expect(StoryText.minutesLeft(9 * 60 - 1) == "9 minutes left")
    #expect(StoryText.minutesLeft(8 * 60 + 1) == "9 minutes left")
    #expect(StoryText.minutesLeft(9 * 60) == "9 minutes left")
    #expect(StoryText.minutesLeft(60) == "1 minute left")
    #expect(StoryText.minutesLeft(61) == "2 minutes left")
    #expect(StoryText.minutesLeft(59) == "Less than a minute left")
    #expect(StoryText.minutesLeft(0) == "Less than a minute left")
    #expect(StoryText.minutesLeft(-5) == "Less than a minute left")
  }

  @Test func shortDurationsAndRates() {
    #expect(StoryText.shortDuration(17 * 60 + 29) == "17 min")
    #expect(StoryText.shortDuration(17 * 60 + 30) == "18 min")
    #expect(StoryText.shortDuration(10) == "1 min")
    #expect(StoryText.shortLeft(8 * 60 + 1) == "9 min left")
    #expect(StoryText.shortLeft(1) == "1 min left")
    #expect(StoryText.heard(1) == "Heard once")
    #expect(StoryText.heard(7) == "Heard 7 times")
    #expect(StoryText.rate(1) == "1\u{00D7}")
    #expect(StoryText.rate(1.25) == "1.25\u{00D7}")
    #expect(StoryText.rate(0.8) == "0.8\u{00D7}")
    #expect(StoryText.rate(1.5) == "1.5\u{00D7}")
  }
}

// MARK: - WhoListening

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct WhoListeningModelTests {
  @Test func selectionTitleAndCanListen() async throws {
    let h = try await VMHarness()
    let m = WhoListeningModel(profiles: h.service, selection: h.selection)
    try await m.refresh()
    #expect(m.profiles.map(\.name) == ["Ivy", "Theo", "Mum"])
    #expect(!m.canListen)
    #expect(m.buttonTitle == "Tap who's listening")
    m.toggle(theo)
    #expect(m.isSelected(theo) && !m.isSelected(ivy))
    #expect(m.canListen)
    #expect(m.buttonTitle == "Listen as Theo")
    m.toggle(ivy)
    #expect(m.buttonTitle == "Listen with Ivy and Theo")  // profile order, not tap order
    m.toggle(mum)
    #expect(m.buttonTitle == "Listen with Ivy, Theo and Mum")
    m.toggle(theo)
    #expect(m.buttonTitle == "Listen with Ivy and Mum")
  }

  @Test func deletedProfilesAreLeftOutAndDropFromSelection() async throws {
    let h = try await VMHarness()
    let m = WhoListeningModel(profiles: h.service, selection: h.selection)
    try await m.refresh()
    m.toggle(theo)
    try await h.service.delete(id: theo)
    #expect(m.profiles.map(\.name) == ["Ivy", "Mum"])
    m.reconcile()
    #expect(!m.isSelected(theo))
    #expect(!m.canListen)
  }

  @Test func savedSelectionSurvivesUntilProfilesLoaded() async throws {
    let h = try await VMHarness()
    h.selection.toggle(ivy)
    // A fresh service that hasn't read the store yet: empty list must not wipe the selection.
    let fresh = ProfileService(
      store: h.store, outbox: InMemoryOutbox(), deviceId: "dev", clock: at(12))
    let m = WhoListeningModel(profiles: fresh, selection: h.selection)
    m.reconcile()
    #expect(h.selection.selectedIds == [ivy])
    #expect(!m.canListen)  // not trustworthy before the first refresh
    try await m.refresh()
    #expect(h.selection.selectedIds == [ivy])
    #expect(m.canListen)
  }
}

// MARK: - Home

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct HomeModelTests {
  @Test(
    arguments: [
      (4, 59, "Good evening"), (5, 0, "Good morning"), (11, 59, "Good morning"),
      (12, 0, "Good afternoon"), (16, 59, "Good afternoon"), (17, 0, "Good evening"),
      (23, 59, "Good evening"), (0, 0, "Good evening"),
    ])
  func greetingBoundaries(hour: Int, minute: Int, expected: String) async throws {
    let h = try await VMHarness()
    #expect(h.home(clock: at(hour, minute)).greetingPrefix == expected)
  }

  @Test func greetingNames() async throws {
    let h = try await VMHarness()
    let m = h.home(clock: at(18))
    #expect(m.greeting == "Good evening")
    await h.select(ivy, theo)
    #expect(m.greeting == "Good evening, Ivy and Theo")
    await h.select(mum)
    #expect(h.home(clock: at(8)).greeting == "Good morning, Ivy, Theo and Mum")
  }

  @Test func continueCardAndUpNext() async throws {
    let h = try await VMHarness()
    await h.select(ivy, theo)
    try await h.setState(ivy, "l1-12")
    try await h.seed(ivy, "l1-12", position: 360)
    try await h.seed(theo, "l1-12", position: 360)
    let m = h.home()
    await m.refresh()
    let card = try #require(m.continueCard)
    #expect(card.episodeId == "l1-12")
    #expect(card.title == "Story l1-12")
    #expect(card.subtitle == "Legends, season 1, story 12")
    #expect(card.remainingText == "9 minutes left")
    #expect(card.position == 360)
    // Up next: the following stories in sequence, at most 6, crossing into season 2.
    #expect(m.upNext.map(\.id) == ["l1-13", "l1-14", "l1-15", "l1-16", "l1-17", "l1-18"])
    #expect(m.upNext.first?.detail == "Story 13")
    #expect(m.upNextCaption == "Season 1")
  }

  @Test func upNextCrossesSeasonsAndCollectionsAndEndsAfterTheLastStory() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    try await h.setState(ivy, "l1-17")
    let m = h.home()
    await m.refresh()
    #expect(m.upNext.map(\.id) == ["l1-18", "l2-1", "l2-2", "d1"])
    #expect(m.upNext[1].detail == "Story 1")  // Legends season 2: same collection
    #expect(m.upNext[3].detail == "Tales, story 1")  // another collection says which
    try await h.setState(ivy, "d1", t0.addingTimeInterval(1))  // the library's last story
    await m.refresh()
    #expect(m.upNext.isEmpty)
    #expect(m.upNextCaption == nil)
  }

  /// Tiles from the next collection are pictured by that collection, not the story's own.
  @Test func upNextTilesIntoTheNextCollectionUseThatCollectionsArtwork() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    try await h.setState(ivy, "l2-1")
    let m = h.home()
    await m.refresh()
    #expect(m.upNext.map(\.id) == ["l2-2", "d1"])
    // Legends has artwork ("a.jpg"); Tales has none, and its story has none of its own.
    #expect(m.upNext[0].artworkURL == h.catalog.artworkURL("a.jpg"))
    #expect(m.upNext[0].artworkURL != nil)
    #expect(m.upNext[1].artworkURL == nil)
  }

  @Test func continueCardFallsBackToCollectionTitleWithoutSubtitle() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    try await h.setState(ivy, "d1")
    try await h.seed(ivy, "d1", position: 10)
    let m = h.home()
    await m.refresh()
    #expect(m.continueCard?.subtitle == "Tales, season 1, story 1")
    #expect(m.continueCard?.remainingText == "Less than a minute left")
    #expect(m.upNext.isEmpty)
  }

  @Test func noContinueCardWithoutHistory() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    let m = h.home()
    await m.refresh()
    #expect(m.continueCard == nil)
    #expect(m.upNext.isEmpty)
    #expect(m.upNextCaption == nil)
  }

  @Test func collectionsAreOrderedWithSeasonCounts() async throws {
    let h = try await VMHarness()
    let m = h.home()
    await m.refresh()
    #expect(m.collections.map(\.id) == ["legends", "tales"])
    #expect(m.collections.map(\.detail) == ["2 seasons", "1 season"])
    #expect(m.collections[1].artworkURL == nil)
  }

  @Test func heardMostSumsListenersOrdersAndBreaksTiesByStoryOrder() async throws {
    let h = try await VMHarness()
    await h.select(ivy, theo)
    try await h.listen(ivy, "l1-12", times: 3)
    try await h.listen(theo, "l1-12", times: 4)  // 7
    try await h.listen(ivy, "l1-15", times: 5)  // 5
    try await h.listen(theo, "l2-1", times: 5)  // 5, later in story order
    try await h.listen(ivy, "l1-10", times: 1)  // 1
    try await h.listen(mum, "l1-11", times: 9)  // not selected: ignored
    let m = h.home()
    await m.refresh()
    #expect(m.heardMost.map(\.id) == ["l1-12", "l1-15", "l2-1", "l1-10"])
    #expect(
      m.heardMost.map(\.detail) == [
        "Heard 7 times", "Heard 5 times", "Heard 5 times", "Heard once",
      ])
  }

  @Test func upNextCaptionOnlyWhenAllTilesShareASeason() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    try await h.setState(ivy, "l1-17")
    let m = h.home()
    await m.refresh()
    #expect(m.upNext.map(\.id) == ["l1-18", "l2-1", "l2-2", "d1"])
    #expect(m.upNextCaption == nil)  // two seasons, two collections
    try await h.setState(ivy, "l2-1", t0.addingTimeInterval(1))
    await m.refresh()
    #expect(m.upNext.map(\.id) == ["l2-2", "d1"])
    #expect(m.upNextCaption == nil)  // season 2 of Legends, then Tales: no one season to name
    try await h.setState(ivy, "l1-12", t0.addingTimeInterval(2))
    await m.refresh()
    #expect(m.upNextCaption == "Season 1")  // all six tiles are from the story's own season
  }

  /// Tiles that are all in one season of the next collection say which collection it is.
  @Test func upNextCaptionNamesTheCollectionWhenTheTilesAreInAnotherOne() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    try await h.setState(ivy, "l2-2")
    let m = h.home()
    await m.refresh()
    #expect(m.upNext.map(\.id) == ["d1"])
    #expect(m.upNextCaption == "Tales, season 1")
  }

  @Test func overlappingRefreshesKeepTheLatest() async throws {
    let h = try await VMHarness()
    try await h.listen(ivy, "l1-12", times: 3)
    try await h.listen(theo, "l1-13", times: 2)
    let store = HeldListenStore(h.store)
    let m = HomeModel(
      catalog: h.catalog, engine: h.engine, store: store, profiles: h.service,
      favourites: h.favourites, selection: h.selection, defaults: h.defaults, calendar: utc,
      clock: at(12))
    await overlapRefreshes(h, store) { await m.refresh() }
    #expect(m.heardMost.map(\.id) == ["l1-13"])
  }

  @Test func heardMostCapsAtSixAndFollowsSelection() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    for n in 10...18 { try await h.listen(ivy, "l1-\(n)", times: 1) }
    let m = h.home()
    await m.refresh()
    #expect(m.heardMost.count == 6)
    #expect(m.heardMost.map(\.id) == ["l1-10", "l1-11", "l1-12", "l1-13", "l1-14", "l1-15"])
    await h.select(ivy)  // deselect everyone
    await m.refresh()
    #expect(m.heardMost.isEmpty)
  }
}

// MARK: - Collection

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct CollectionModelTests {
  @Test func seasonsAndDefaultSelection() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    let m = h.collection()
    await m.refresh()
    #expect(m.seasons.map(\.number) == [1, 2])
    #expect(m.selectedSeasonId == "l1")
    #expect(m.rows.map(\.number) == Array(10...18))
    m.selectSeason("l2")
    #expect(m.rows.map(\.id) == ["l2-1", "l2-2"])
    m.selectSeason("nope")
    #expect(m.selectedSeasonId == "l2")
    await m.refresh()
    #expect(m.selectedSeasonId == "l2")  // an explicit pick survives a refresh
  }

  @Test func defaultsToContinueTargetSeason() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    try await h.setState(ivy, "l2-1")
    try await h.seed(ivy, "l2-1", position: 100)
    let m = h.collection()
    await m.refresh()
    #expect(m.selectedSeasonId == "l2")
    // A continue target in another collection doesn't change the default.
    let other = h.collection("tales")
    await other.refresh()
    #expect(other.selectedSeasonId == "t1")
  }

  @Test func showSeasonBeforeTheFirstRefreshOverridesTheDefault() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    let m = h.collection()
    m.show(season: "l2", episode: "l2-1")  // seasons aren't loaded yet
    #expect(m.selectedSeasonId == nil)
    await m.refresh()
    #expect(m.selectedSeasonId == "l2")
    #expect(m.rows.map(\.id) == ["l2-1", "l2-2"])
    await m.refresh()
    #expect(m.selectedSeasonId == "l2")  // asked for once, then it is the user's pick
  }

  @Test func showSeasonOverridesAnEarlierPickOnceLoaded() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    let m = h.collection()
    await m.refresh()
    m.selectSeason("l2")
    m.show(season: "l1", episode: nil)
    #expect(m.selectedSeasonId == "l1")
    m.show(season: "nope", episode: nil)  // a season that isn't there changes nothing
    #expect(m.selectedSeasonId == "l1")
    await m.refresh()
    #expect(m.selectedSeasonId == "l1")
  }

  @Test func showSeasonForASeasonThatNeverLoadsKeepsTheDefault() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    let m = h.collection()
    m.show(season: "nope", episode: nil)
    await m.refresh()
    #expect(m.selectedSeasonId == "l1")
    #expect(m.reveal == nil)
  }

  @Test func eachRequestToRevealAStoryIsNew() async throws {
    let h = try await VMHarness()
    let m = h.collection()
    #expect(m.reveal == nil)
    m.show(season: nil, episode: "l1-12")
    let first = try #require(m.reveal)
    #expect(first.episodeId == "l1-12")
    m.show(season: nil, episode: "l1-12")
    #expect(m.reveal?.serial != first.serial)  // asking again scrolls again
    #expect(m.reveal?.episodeId == "l1-12")
    // Once the screen has scrolled the request is spent; a newer one is not.
    let second = try #require(m.reveal)
    m.revealed(first)
    #expect(m.reveal == second)
    m.revealed(second)
    #expect(m.reveal == nil)
  }

  @Test func pickingASeasonDropsThePendingReveal() async throws {
    let h = try await VMHarness()
    let m = h.collection()
    await m.refresh()
    m.show(season: "l1", episode: "l1-12")
    #expect(m.reveal?.episodeId == "l1-12")
    m.selectSeason("l2")
    #expect(m.reveal == nil)
  }

  @Test func aRevealNobodyScrolledToIsDroppedWhenTheLastScreenGoes() async throws {
    let h = try await VMHarness()
    let m = h.collection()
    m.revealGrace = .milliseconds(20)
    m.screenDidAppear()
    m.show(season: nil, episode: "l1-12")
    m.screenDidDisappear()
    // Another screen of the collection came up right after (a tab switch): the request stays.
    m.screenDidAppear()
    try await Task.sleep(for: .milliseconds(80))
    #expect(m.reveal?.episodeId == "l1-12")
    m.screenDidDisappear()
    try await Task.sleep(for: .milliseconds(80))
    #expect(m.reveal == nil)  // coming back later doesn't jump
  }

  @Test func rowProgressUsesFurthestListenerAndFormatsTimes() async throws {
    let h = try await VMHarness()
    await h.select(ivy, theo)
    try await h.seed(ivy, "l1-10", position: 100)
    try await h.seed(theo, "l1-10", position: 360)  // furthest: 40% of 900 s
    let m = h.collection()
    await m.refresh()
    let row = try #require(m.rows.first)
    #expect(row.durationText == "15 min")
    #expect(row.progress == 0.4)
    #expect(row.remainingText == "9 min left")  // 540 s
    let untouched = m.rows[1]
    #expect(untouched.progress == 0)
    #expect(untouched.remainingText == nil)
  }

  @Test func finishedRowHasNoRemainingText() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    try await h.seed(ivy, "l1-10", position: 900)
    let m = h.collection()
    await m.refresh()
    #expect(m.rows[0].progress == 1)
    #expect(m.rows[0].remainingText == nil)
  }

  @Test func dotsPerListenerCappedAtFour() async throws {
    let h = try await VMHarness()
    await h.select(ivy, theo)
    try await h.listen(ivy, "l1-10", times: 2)
    try await h.listen(theo, "l1-10", times: 9)
    try await h.listen(mum, "l1-10", times: 3)  // not listening now: no dots
    let m = h.collection()
    await m.refresh()
    #expect(
      m.rows[0].dots == [
        ListenDots(profileId: ivy, colorHex: "#F6D6E1", count: 2),
        ListenDots(profileId: theo, colorHex: "#D5E6F7", count: 4),
      ])
    #expect(m.rows[1].dots.map(\.count) == [0, 0])
  }

  @Test func overlappingRefreshesKeepTheLatest() async throws {
    let h = try await VMHarness()
    let store = HeldListenStore(h.store)
    let m = CollectionModel(
      collectionId: "legends", catalog: h.catalog, engine: h.engine, store: store,
      profiles: h.service, selection: h.selection, downloadState: { _ in nil })
    await overlapRefreshes(h, store) { await m.refresh() }
    #expect(m.rows.first?.dots.map(\.profileId) == [theo])
  }

  @Test func downloadStateAndNowPlayingAreLive() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    let m = h.collection(downloads: ["l1-11": .downloading(0.5), "l1-12": .done])
    await m.refresh()
    #expect(m.rows[0].download == nil)
    #expect(m.rows[1].download == .downloading(0.5))
    #expect(m.rows[2].download == .done)
    #expect(m.rows.allSatisfy { !$0.isNowPlaying })
    await h.engine.play(episodeId: "l1-11", listeners: [ivy], reason: .userSelected)
    #expect(m.rows.map(\.isNowPlaying) == [false, true] + Array(repeating: false, count: 7))
  }
}

// MARK: - Search

/// Writes the test catalog plus three stories to the harness's catalog directory and reloads it:
/// "Tomorrow, Or Today" (its description names Jerome), and two titles near "rome" in sound.
/// What a speech recogniser's "to rome" is meant to find is the first.
private func addJeromeLibrary(_ h: VMHarness) async throws {
  var next = testCatalog()
  next.version = 2
  let extra: [(String, String, String?)] = [
    ("j1", "Tomorrow, Or Today", "Jerome the vampire bat brings enemies back to life."),
    ("j2", "Some Things Are Better Left Untold", nil),
    ("j3", "Delirium, Come Forth Today", nil),
  ]
  for (n, story) in extra.enumerated() {
    next.episodes.append(
      Episode(
        id: story.0, seasonId: "l2", number: 3 + n, title: story.1, description: story.2,
        durationSec: 900, audioPath: "\(story.0).m4a", format: .m4a, sizeBytes: 1, sha256: "x",
        order: 3 + n))
  }
  try JSONEncoder().encode(next).write(to: h.catalogDir.appendingPathComponent("catalog.json"))
  await h.catalog.load()
}

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct SearchModelTests {

  @Test func noRowsUntilThereIsSomethingToSearchFor() async throws {
    let h = try await VMHarness()
    let m = h.search()
    #expect(!m.isSearching)
    #expect(m.rows.isEmpty)
    for blank in ["", "   ", "-", "\u{2019}"] {
      m.query = blank
      #expect(!m.isSearching, "\(blank)")
      #expect(m.rows.isEmpty, "\(blank)")
    }
    m.query = "story"
    #expect(m.isSearching)
    #expect(m.rows.count == 12)
  }

  @Test func rowsCarryTitlePlaceAndArtwork() async throws {
    let h = try await VMHarness()
    let m = h.search()
    m.query = "STORY l2"
    #expect(m.rows.map(\.id) == ["l2-1", "l2-2"])
    let row = try #require(m.rows.first)
    #expect(row.title == "Story l2-1")
    #expect(row.place == "Legends \u{00B7} Season 2 \u{00B7} Story 1")
    #expect(row.durationText == "15 min")
    #expect(row.artworkURL == h.catalog.artworkURL("a.jpg"))
    #expect(row.artworkURL != nil)

    m.query = "d1"
    let tales = try #require(m.rows.first)
    #expect(tales.place == "Tales \u{00B7} Season 1 \u{00B7} Story 1")  // no subtitle: the title
    #expect(tales.artworkURL == nil)
    #expect(tales.durationText == "1 min")
  }

  @Test func aSpokenQueryDropsTheWordsAroundTheName() async throws {
    let h = try await VMHarness()
    let m = h.search()
    for spoken in [
      "find me the story l2 please", "play l2", "I want to listen to l2 story",
      "can you put on the l2 one", "Play l2!",
    ] {
      m.setVoiceQuery(spoken)
      #expect(m.rows.map(\.id) == ["l2-1", "l2-2"], "\(spoken)")
      #expect(m.query == spoken)  // the field keeps what was heard
    }
  }

  @Test func aSpokenTitleThatHasFillerWordsIsSearchedWhole() async throws {
    let h = try await VMHarness()
    var next = testCatalog()
    next.version = 2
    for (n, title) in ["Rain Dance", "Listen to the Rain"].enumerated() {
      next.episodes.append(
        Episode(
          id: "r\(n + 1)", seasonId: "l2", number: 3 + n, title: title, durationSec: 900,
          audioPath: "r\(n + 1).m4a", format: .m4a, sizeBytes: 1, sha256: "x", order: 3 + n))
    }
    try JSONEncoder().encode(next).write(to: h.catalogDir.appendingPathComponent("catalog.json"))
    await h.catalog.load()
    let m = h.search()
    // Stripped, "listen to the rain" would be "rain", and "Rain Dance" would come first.
    m.setVoiceQuery("listen to the rain")
    #expect(m.rows.map(\.id) == ["r2"])
    m.query = "rain"
    #expect(m.rows.map(\.id) == ["r1", "r2"])
    // Nothing matches the whole phrase: now the words around the name go ("im" among them).
    m.setVoiceQuery("im looking for rain")
    #expect(m.rows.isEmpty)
    m.setVoiceQuery("im rain")
    #expect(m.rows.map(\.id) == ["r1", "r2"])
    m.setVoiceQuery("play me the rain please")
    #expect(m.rows.map(\.id) == ["r1", "r2"])
  }

  @Test func spokenNearMissesRankAboveADescriptionMentionAndTypedOnesBelow() async throws {
    let h = try await VMHarness()
    var next = testCatalog()
    next.version = 2
    let extra: [(String, String?)] = [
      ("The Lake", nil), ("Bake Day", nil), ("Badger’s Birthday", "Badger bakes a cake."),
    ]
    for (n, story) in extra.enumerated() {
      next.episodes.append(
        Episode(
          id: "c\(n + 1)", seasonId: "l2", number: 3 + n, title: story.0, description: story.1,
          durationSec: 900, audioPath: "c\(n + 1).m4a", format: .m4a, sizeBytes: 1, sha256: "x",
          order: 3 + n))
    }
    try JSONEncoder().encode(next).write(to: h.catalogDir.appendingPathComponent("catalog.json"))
    await h.catalog.load()
    let m = h.search()
    m.query = "cake"
    #expect(m.rows.map(\.id) == ["c3", "c1", "c2"])
    m.setVoiceQuery("cake")
    #expect(m.rows.map(\.id) == ["c1", "c2", "c3"])
  }

  @Test func aSpokenToRomeFindsTheJeromeStoryFirstAndATypedOneIsSearchedAsTyped() async throws {
    let h = try await VMHarness()
    try await addJeromeLibrary(h)
    let m = h.search()
    // Typed: "to rome" is words in descriptions and titles, and that is all it is.
    m.query = "to rome"
    let typed = m.rows.map(\.id)
    #expect(typed == ["j1", "j2", "j3"])
    // Spoken: heard as two words, a story named only in a description is what was meant.
    m.setVoiceQuery("to rome")
    #expect(m.rows.map(\.id) == ["j1"])
    // The matched word is marked in the description, as for "jerome".
    let description = try #require(m.rows.first?.description)
    #expect(description.collapsed.filter(\.isMatch).map(\.text) == ["Jerome"])
    // Back to typing: as typed again.
    m.query = "to rome "
    #expect(m.rows.map(\.id) == typed)
  }

  @Test func theRecognisersOtherReadingsAreTriedWhenTheFirstNamesNoStory() async throws {
    let h = try await VMHarness()
    try await addJeromeLibrary(h)
    let m = h.search()
    m.setVoiceQuery("quiet nights")
    #expect(m.rows.isEmpty)
    m.setVoiceAlternatives(["jerome", "tomorrow"])
    #expect(m.rows.map(\.id) == ["j1"])
    #expect(m.voiceAlternatives == ["jerome", "tomorrow"])
    // A new spoken query forgets them, and so does typing.
    m.setVoiceQuery("quiet nights")
    #expect(m.voiceAlternatives.isEmpty)
    #expect(m.rows.isEmpty)
    m.setVoiceAlternatives(["jerome"])
    m.query = "quiet nights now"
    #expect(m.voiceAlternatives.isEmpty)
    // Readings offered for a typed query are ignored.
    m.setVoiceAlternatives(["jerome"])
    #expect(m.rows.isEmpty)
  }

  @Test func aReadingThatNamesNoBetterStoryChangesNothing() async throws {
    let h = try await VMHarness()
    try await addJeromeLibrary(h)
    let m = h.search()
    m.setVoiceQuery("tomorrow or today")
    let before = m.rows.map(\.id)
    #expect(before.first == "j1")
    m.setVoiceAlternatives(["some things"])
    #expect(m.rows.map(\.id) == before)
  }

  @Test func aSpokenQueryOfOnlyFillerWordsIsKeptAsItIs() async throws {
    let h = try await VMHarness()
    let m = h.search()
    m.setVoiceQuery("story")  // filler too, but then it is all there is: searched as spoken
    #expect(m.rows.count == 12)
    m.setVoiceQuery("play me the story please")
    #expect(m.rows.isEmpty)  // searched as spoken: no title has all of these words
    m.setVoiceQuery("play")
    #expect(m.rows.isEmpty)
    #expect(m.isSearching)
    m.setVoiceQuery("play story l2")  // one name word left: that is searched
    #expect(m.rows.map(\.id) == ["l2-1", "l2-2"])
  }

  @Test func aTypedQueryIsNeverStripped() async throws {
    let h = try await VMHarness()
    let m = h.search()
    m.query = "find me l2"
    #expect(m.rows.isEmpty)
    m.setVoiceQuery("find me l2")
    #expect(m.rows.map(\.id) == ["l2-1", "l2-2"])
    m.query = "find me l2 now"  // edited by hand: typed from then on
    #expect(!m.isVoiceQuery)
    #expect(m.rows.isEmpty)
  }

  @Test func noMatchesIsEmptyWhileStillSearching() async throws {
    let h = try await VMHarness()
    let m = h.search()
    m.query = "zebra"
    #expect(m.isSearching)
    #expect(m.rows.isEmpty)
  }

  @Test func placesLoadPerRowAndFollowTheListeners() async throws {
    let h = try await VMHarness()
    await h.select(ivy, theo)
    try await h.seed(ivy, "l1-10", position: 100)
    try await h.seed(theo, "l1-10", position: 360)
    try await h.listen(theo, "l1-10", times: 9)
    let m = h.search()
    m.query = "l1 10"
    #expect(m.rows.map(\.id) == ["l1-10"])
    #expect(m.rows[0].progress == 0)  // not loaded yet
    #expect(m.rows[0].dots.isEmpty)

    await m.loadPlace(for: "l1-10")
    let row = try #require(m.rows.first)
    #expect(row.progress == 0.4)
    #expect(row.remainingText == "9 min left")
    #expect(
      row.dots == [
        ListenDots(profileId: ivy, colorHex: "#F6D6E1", count: 0),
        ListenDots(profileId: theo, colorHex: "#D5E6F7", count: 4),
      ])

    await h.select(theo)  // Theo off: only Ivy listens now
    await m.loadPlace(for: "l1-10")
    #expect(m.rows[0].progress == 100.0 / 900)
    #expect(m.rows[0].dots.map(\.profileId) == [ivy])
  }

  @Test func loadingAnUnknownStoryIsIgnored() async throws {
    let h = try await VMHarness()
    let m = h.search()
    await m.loadPlace(for: "gone")
    m.query = "story"
    #expect(m.rows.allSatisfy { $0.progress == 0 && $0.dots.isEmpty })
  }

  @Test func aPlaceReadForOtherListenersIsNotShown() async throws {
    let h = try await VMHarness()
    await h.select(ivy, theo)
    try await h.seed(ivy, "l1-10", position: 360)
    let m = h.search()
    m.query = "l1 10"
    await m.loadPlace(for: "l1-10")
    #expect(m.rows[0].progress == 0.4)
    #expect(m.rows[0].dots.count == 2)

    await h.select(theo)  // Theo off: the place just read is for Ivy and Theo, not Ivy alone
    #expect(m.rows[0].progress == 0)
    #expect(m.rows[0].dots.isEmpty)
    await m.loadPlace(for: "l1-10")
    #expect(m.rows[0].progress == 0.4)
    #expect(m.rows[0].dots.map(\.profileId) == [ivy])
  }

  @Test func aCancelledPlaceReadIsDropped() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    try await h.seed(ivy, "l1-10", position: 360)
    let held = HeldListenStore(h.store)
    let m = SearchModel(
      catalog: h.catalog, engine: h.engine, store: held, profiles: h.service,
      selection: h.selection)
    m.query = "l1 10"
    await held.hold()
    let read = Task { @MainActor in await m.loadPlace(for: "l1-10") }
    while await held.waiting == 0 { await Task.yield() }
    read.cancel()  // the row went away mid-read
    await held.release()
    await read.value
    #expect(m.rows[0].progress == 0)
    #expect(m.rows[0].dots.isEmpty)
  }

  @Test func rowsSpeakTheirPlaceLikeTheOtherScreens() async throws {
    let h = try await VMHarness()
    let m = h.search()
    m.query = "l2 1"
    #expect(m.rows.first?.spokenPlace == "Legends, season 2, story 1")
    m.query = "d1"
    #expect(m.rows.first?.spokenPlace == "Tales, season 1, story 1")
  }

  @Test func searchFollowsACatalogVersionChange() async throws {
    let h = try await VMHarness()
    let m = h.search()
    m.query = "story"
    #expect(m.rows.count == 12)
    #expect(m.rows.map(\.id).contains("l1-19") == false)

    var next = testCatalog()
    next.version = 2
    next.episodes.append(
      Episode(
        id: "l1-19", seasonId: "l1", number: 19, title: "Story l1-19 (new)", durationSec: 900,
        audioPath: "l1-19.m4a", format: .m4a, sizeBytes: 1, sha256: "x", order: 19))
    try JSONEncoder().encode(next).write(
      to: h.catalogDir.appendingPathComponent("catalog.json"))
    await h.catalog.load()
    #expect(h.catalog.catalogVersion == 2)
    #expect(m.rows.count == 13)  // the cached search was rebuilt, not reused
    #expect(m.rows.map(\.id).contains("l1-19"))
  }

  @Test func aResultPlaysFromItsSavedPlace() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    try await h.seed(ivy, "l1-10", position: 360)
    let m = h.search()
    m.query = "l1 10"
    await m.loadPlace(for: "l1-10")
    let row = try #require(m.rows.first)
    #expect(row.progress == 0.4)
    // What tapping it does (`AppContainer.play` -> the engine, as a season row does).
    await h.engine.play(episodeId: row.id, listeners: [ivy], reason: .userSelected)
    #expect(h.player.loads.last?.startAt == 360)
  }

  @Test func nowPlayingIsLive() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    let m = h.search()
    m.query = "l2"
    #expect(m.rows.allSatisfy { !$0.isNowPlaying })
    await h.engine.play(episodeId: "l2-2", listeners: [ivy], reason: .userSelected)
    #expect(m.rows.map(\.isNowPlaying) == [false, true])
  }
}

// MARK: - Now playing

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct NowPlayingModelTests {
  @Test func emptyState() async throws {
    let h = try await VMHarness()
    let m = h.nowPlaying()
    #expect(!m.hasStory)
    #expect(m.title == "" && m.subtitle == "")
    #expect(m.elapsed == "0:00" && m.progress == 0)
    #expect(m.rateLabel == "1\u{00D7}")
    #expect(m.sleepLabel == "Sleep" && !m.sleepIsActive)
  }

  @Test func titlesListenersAndTimes() async throws {
    let h = try await VMHarness()
    await h.select(ivy, theo)
    try await h.seed(ivy, "l1-12", position: 341)
    try await h.seed(theo, "l1-12", position: 341)
    let m = h.nowPlaying()
    await h.engine.play(episodeId: "l1-12", listeners: [ivy, theo], reason: .userSelected)
    #expect(m.hasStory && m.isPlaying)
    #expect(m.title == "Story l1-12")
    #expect(m.subtitle == "Legends of Magic Woods, season 1, story 12")
    #expect(m.listeners.map(\.name) == ["Ivy", "Theo"])
    #expect(m.listeners.map(\.symbol) == ["🐰", "🐻"])
    #expect(m.listeners.map(\.colorHex) == ["#F6D6E1", "#D5E6F7"])
    #expect(m.listenerNames == "Ivy and Theo")
    #expect(m.elapsed == "5:41")
    #expect(m.remaining == "\u{2212}9:19")
    h.player.emit(.time(348))
    await h.player.drain()
    #expect(m.elapsed == "5:48")
    #expect(m.remaining == "\u{2212}9:12")
    #expect(abs(m.progress - 348.0 / 900) < 1e-9)
  }

  @Test func theCurrentStorysDescriptionFollowsTheStoryAndIsNilWithoutOne() async throws {
    let h = try await VMHarness()
    try await addJeromeLibrary(h)
    await h.select(ivy)
    let m = h.nowPlaying()
    #expect(m.storyDescription == nil)  // nothing playing
    await h.engine.play(episodeId: "j1", listeners: [ivy], reason: .startOver)
    let description = try #require(m.storyDescription)
    #expect(description.text == "Jerome the vampire bat brings enemies back to life.")
    #expect(description.collapsed.allSatisfy { !$0.isMatch })  // nothing searched, nothing marked
    // The same value on every read (it is built once per story).
    #expect(m.storyDescription == description)
    await h.engine.play(episodeId: "j2", listeners: [ivy], reason: .startOver)  // no description
    #expect(m.storyDescription == nil)
    await h.engine.play(episodeId: "j1", listeners: [ivy], reason: .startOver)
    #expect(m.storyDescription == description)
  }

  @Test func placeFollowsTheLoadedStory() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    let m = h.nowPlaying()
    #expect(m.place == nil)
    await h.engine.play(episodeId: "l2-1", listeners: [ivy], reason: .startOver)
    #expect(m.place?.seasonId == "l2")
    #expect(m.place?.linkText == "Legends of Magic Woods \u{00B7} Season 2 \u{00B7} Story 1")
    await h.engine.play(episodeId: "d1", listeners: [ivy], reason: .startOver)
    #expect(m.place?.linkText == "Tales \u{00B7} Story 1")
  }

  @Test func artworkFallsBackThroughSeasonToCollection() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    await h.engine.play(episodeId: "l1-10", listeners: [ivy], reason: .startOver)
    // Only the collection has art (episode and season have none).
    #expect(h.nowPlaying().artworkURL?.lastPathComponent == "a.jpg")
    await h.engine.play(episodeId: "d1", listeners: [ivy], reason: .startOver)
    #expect(h.nowPlaying().artworkURL == nil)
  }

  @Test func speedIsOneAndFixedWhileCasting() async throws {
    let h = try await VMHarness()
    let m = h.nowPlaying()
    #expect(h.engine.setRate(1.5))
    #expect(m.canChangeRate)
    #expect(m.rateUnavailableHint == nil)
    await h.engine.switchPlayer(to: FakeAudioPlayer(), kind: .remote)
    #expect(m.rateLabel == "1\u{00D7}")  // the speaker plays at 1x
    #expect(!m.canChangeRate)
    #expect(m.rateUnavailableHint == "Speed isn't available on speakers")
    await h.engine.switchPlayer(to: FakeAudioPlayer(), kind: .local)
    #expect(m.rateLabel == "1.5\u{00D7}")
    #expect(m.canChangeRate)
  }

  @Test func rateAndSleepLabels() async throws {
    let h = try await VMHarness()
    let m = h.nowPlaying()
    #expect(h.engine.setRate(1.25))
    #expect(m.rateLabel == "1.25\u{00D7}")
    #expect(h.engine.setRate(0.8))
    #expect(m.rateLabel == "0.8\u{00D7}")
    h.engine.sleepTimer.set(.endOfStory)
    #expect(m.sleepLabel == "End of story" && m.sleepIsActive)
    h.engine.sleepTimer.set(.minutes(15))
    #expect(m.sleepLabel == "15 min")
    h.engine.sleepTimer.set(.off)
    #expect(m.sleepLabel == "Sleep")
  }

  @Test func sleepLabelForStoriesShowsWhereTheRunIs() async throws {
    let h = try await VMHarness()
    let m = h.nowPlaying()
    h.engine.sleepTimer.set(.stories(1))
    #expect(m.sleepLabel == "1 story" && m.sleepIsActive)
    h.engine.sleepTimer.set(.stories(2))
    #expect(m.sleepLabel == "2 stories")  // nothing is playing yet
    await h.engine.play(episodeId: "l1-11", listeners: [ivy], reason: .userSelected)
    #expect(m.sleepLabel == "Story 1 of 2")
    await h.engine.next()
    #expect(m.sleepLabel == "Story 2 of 2")
    await h.engine.next()  // past the count: never "3 of 2"
    #expect(m.sleepLabel == "Story 2 of 2")
    h.engine.sleepTimer.set(.stories(4))  // changed during a run: the count carries on
    #expect(m.sleepLabel == "Story 3 of 4")
    h.engine.sleepTimer.set(.stories(1))  // below the count: this story is the last
    #expect(m.sleepLabel == "Story 1 of 1")
    h.engine.sleepTimer.set(.off)
    #expect(m.sleepLabel == "Sleep" && !m.sleepIsActive)
  }

  @Test func sleepChoicesNameTheStoryCounts() {
    #expect(StoryText.sleepStories(2) == "After 2 stories")
    #expect(StoryText.sleepStories(1) == "After 1 story")
    #expect(SleepTimerMode.storyChoices == [2, 3, 4, 5, 6, 7, 8, 9])
    #expect(SleepTimerMode.storyChoices.allSatisfy { SleepTimerMode.storyRange.contains($0) })
  }

  @Test func overAnHourUsesHoursAndEmptyRemainingIsZero() async throws {
    let h = try await VMHarness()
    #expect(StoryText.clock(3723) == "1:02:03")
    #expect(StoryText.remainingClock(3723) == "\u{2212}1:02:03")
    #expect(h.nowPlaying().remaining == "\u{2212}0:00")
  }
}

// MARK: - CarPlay

extension VMHarness {
  /// A CarPlay model over a refreshed Home and a loaded "Who's listening?".
  func carPlay(_ limits: CarPlayLimits = .unlimited) async throws -> (CarPlayModel, HomeModel) {
    let home = home()
    let who = WhoListeningModel(profiles: service, selection: selection)
    try await who.refresh()
    await home.refresh()
    let model = CarPlayModel(
      home: home, who: who, catalog: catalog, engine: engine, store: store, limits: limits)
    return (model, home)
  }
}

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct CarPlayModelTests {
  @Test func continueSectionHasTheStoryThenUpNext() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    try await h.setState(ivy, "l1-17")
    try await h.seed(ivy, "l1-17", position: 60)
    let (m, _) = try await h.carPlay()
    #expect(m.continueSections.map(\.header) == ["Continue", "Up next"])
    let story = try #require(m.continueSections.first?.items.first)
    #expect(story.id == "l1-17")
    #expect(story.title == "Story l1-17")
    #expect(story.detail == "Legends, season 1, story 17")
    #expect(story.artworkURL != nil)
    #expect(!story.isPlaying)
    let upNext = m.continueSections[1].items
    // Runs on into the next collection, each row naming its own.
    #expect(upNext.map(\.id) == ["l1-18", "l2-1", "l2-2", "d1"])
    #expect(
      upNext.map(\.detail) == [
        "Legends, season 1, story 18", "Legends, season 2, story 1", "Legends, season 2, story 2",
        "Tales, season 1, story 1",
      ])
  }

  @Test func continueIsEmptyWithoutHistory() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    let (m, _) = try await h.carPlay()
    #expect(m.continueSections.isEmpty)
    #expect(CarPlayModel.continueEmpty.title == "Nothing to continue yet")
  }

  @Test func continueShowsWhatIsPlayingLive() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    try await h.setState(ivy, "l1-12")
    let (m, _) = try await h.carPlay()
    #expect(m.continueSections.flatMap(\.items).allSatisfy { !$0.isPlaying })
    await h.engine.play(episodeId: "l1-12", listeners: [ivy], reason: .userSelected)
    #expect(m.continueSections[0].items[0].isPlaying)
    #expect(m.isPlaying("l1-12") && !m.isPlaying("l1-13"))
    await h.engine.pause()
    #expect(!m.continueSections[0].items[0].isPlaying)
  }

  @Test func continueRespectsItemAndSectionCaps() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    try await h.setState(ivy, "l1-12")  // continue + 6 up next
    let (m, _) = try await h.carPlay(CarPlayLimits(maxItems: 4, maxSections: 10))
    #expect(m.continueSections.flatMap(\.items).map(\.id) == ["l1-12", "l1-13", "l1-14", "l1-15"])
    m.limits = CarPlayLimits(maxItems: 10, maxSections: 1)
    #expect(m.continueSections.map(\.header) == ["Continue"])
    m.limits = CarPlayLimits(maxItems: 1, maxSections: 10)
    #expect(m.continueSections.map(\.header) == ["Continue"])  // no empty "Up next"
  }

  @Test func collectionsListWithSeasonCountsCapped() async throws {
    let h = try await VMHarness()
    let (m, _) = try await h.carPlay()
    let items = m.collectionSections.flatMap(\.items)
    #expect(items.map(\.id) == ["legends", "tales"])
    #expect(items.map(\.title) == ["Legends of Magic Woods", "Tales"])
    #expect(items.map(\.detail) == ["2 seasons", "1 season"])
    m.limits = CarPlayLimits(maxItems: 1, maxSections: 1)
    #expect(m.collectionSections.flatMap(\.items).map(\.id) == ["legends"])
    #expect(m.collectionTitle("legends") == "Legends of Magic Woods")
  }

  @Test func collectionWithSeveralSeasonsOpensTheirList() async throws {
    let h = try await VMHarness()
    let (m, _) = try await h.carPlay()
    #expect(m.firstLevel(forCollection: "legends") == .seasons(collectionId: "legends"))
    #expect(m.title(for: .seasons(collectionId: "legends")) == "Legends of Magic Woods")
    #expect(m.collectionId(of: .seasons(collectionId: "legends")) == "legends")
    #expect(m.collectionSections.flatMap(\.items).map(\.kind) == [.collection, .collection])
  }

  @Test func singleSeasonCollectionGoesStraightToItsStories() async throws {
    let h = try await VMHarness()
    let (m, _) = try await h.carPlay()
    #expect(m.firstLevel(forCollection: "tales") == .stories(seasonId: "t1"))
    // Titled by the collection: there is no seasons list to come back to.
    #expect(m.title(for: .stories(seasonId: "t1")) == "Tales")
    #expect(m.collectionId(of: .stories(seasonId: "t1")) == "tales")
    #expect(m.firstLevel(forCollection: "nope") == nil)
    #expect(await m.sections(for: .stories(seasonId: "t1")).flatMap(\.items).map(\.id) == ["d1"])
  }

  @Test func seasonsListShowsTitleCountAndArtwork() async throws {
    let h = try await VMHarness()
    let (m, _) = try await h.carPlay()
    let sections = await m.sections(for: .seasons(collectionId: "legends"))
    #expect(sections.count == 1)
    let items = sections[0].items
    #expect(items.map(\.id) == ["l1", "l2"])
    #expect(items.map(\.title) == ["Season 1", "Season 2"])
    #expect(items.map(\.detail) == ["9 stories", "2 stories"])
    #expect(items.allSatisfy { $0.kind == .season && !$0.isPlaying })
    // The season has no art of its own: the collection's.
    #expect(items.allSatisfy { $0.artworkURL != nil })
    #expect(await m.sections(for: .seasons(collectionId: "nope")).isEmpty)
  }

  @Test func seasonsCountWhatEverySelectedListenerHeard() async throws {
    let h = try await VMHarness()
    // Nobody selected: just the count.
    var (m, _) = try await h.carPlay()
    #expect(
      await m.seasonSections(collectionId: "legends").flatMap(\.items).map(\.detail)
        == ["9 stories", "2 stories"])
    await h.select(ivy, theo)
    try await h.listen(ivy, "l1-10", times: 1)
    try await h.listen(theo, "l1-10", times: 2)
    try await h.listen(ivy, "l1-11", times: 1)  // only Ivy: not heard by everyone
    try await h.listen(ivy, "l2-1", times: 1)
    try await h.listen(theo, "l2-1", times: 1)
    try await h.listen(ivy, "l2-2", times: 1)
    try await h.listen(theo, "l2-2", times: 1)
    (m, _) = try await h.carPlay()
    #expect(
      await m.seasonSections(collectionId: "legends").flatMap(\.items).map(\.detail)
        == ["9 stories, 1 heard", "2 stories, all heard"])
    #expect(CarPlayModel.seasonDetail(stories: 1, heard: nil) == "1 story")
    #expect(CarPlayModel.seasonDetail(stories: 1, heard: 1) == "1 story, all heard")
    #expect(CarPlayModel.seasonDetail(stories: 3, heard: 0) == "3 stories")
  }

  @Test func seasonRowPlaysWhenItsStoryDoes() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    let (m, _) = try await h.carPlay()
    await h.engine.play(episodeId: "l2-1", listeners: [ivy], reason: .userSelected)
    let items = await m.seasonSections(collectionId: "legends").flatMap(\.items)
    #expect(items.map(\.isPlaying) == [false, true])
    #expect(m.isPlayingSeason("l2") && !m.isPlayingSeason("l1"))
    #expect(m.isPlaying(items[1].ref) && !m.isPlaying(items[0].ref))
    // The indicator follows the engine, not the rows built earlier.
    await h.engine.pause()
    #expect(!m.isPlaying(items[1].ref))
    #expect(!m.isPlaying(CarPlayRowRef(kind: .collection, id: "legends")))
  }

  @Test func seasonsRespectTheItemCap() async throws {
    let h = try await VMHarness()
    let (m, _) = try await h.carPlay(CarPlayLimits(maxItems: 1, maxSections: 1))
    #expect(
      await m.seasonSections(collectionId: "legends").flatMap(\.items).map(\.id) == ["l1"])
  }

  @Test func seasonTitleFallsBackToItsNumber() {
    let season = Season(
      id: "s", collectionId: "c", number: 3, title: "", order: 3, sizeBytes: 1)
    #expect(CarPlayModel.seasonTitle(season) == "Season 3")
  }

  @Test func storiesOfASeasonAndWhoHeardThem() async throws {
    let h = try await VMHarness()
    await h.select(ivy, theo)
    try await h.listen(ivy, "l1-10", times: 2)
    try await h.listen(theo, "l1-10", times: 1)
    try await h.listen(theo, "l1-11", times: 1)
    try await h.listen(mum, "l1-12", times: 1)  // not listening: not shown
    let (m, _) = try await h.carPlay()
    #expect(m.title(for: .stories(seasonId: "l1")) == "Season 1")
    #expect(m.collectionId(of: .stories(seasonId: "l1")) == "legends")
    let sections = await m.sections(for: .stories(seasonId: "l1"))
    #expect(sections.count == 1)
    #expect(sections[0].items.count == 9)
    let s1 = sections[0].items
    #expect(s1[0].title == "Story l1-10")
    #expect(s1[0].detail == "Story 10, 15 min. Heard by Ivy and Theo")
    #expect(s1[1].detail == "Story 11, 15 min. Heard by Theo")
    #expect(s1[2].detail == "Story 12, 15 min")
    #expect(s1.allSatisfy { $0.kind == .story })
    #expect(
      await m.sections(for: .stories(seasonId: "l2")).flatMap(\.items).map(\.id)
        == ["l2-1", "l2-2"])
    #expect(await m.sections(for: .stories(seasonId: "nope")).isEmpty)
  }

  @Test func aSeasonThatDoesntFitStartsAtTheContinueStory() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    try await h.setState(ivy, "l1-14")
    let (m, _) = try await h.carPlay(CarPlayLimits(maxItems: 3, maxSections: 5))
    #expect(
      await m.sections(for: .stories(seasonId: "l1")).flatMap(\.items).map(\.id)
        == ["l1-14", "l1-15", "l1-16"])
    // The continue story is in another season: from the first story, capped.
    try await h.setState(ivy, "d1", t0.addingTimeInterval(1))
    #expect(
      await m.sections(for: .stories(seasonId: "l1")).flatMap(\.items).map(\.id)
        == ["l1-10", "l1-11", "l1-12"])
    // Everything fits: the whole season.
    m.limits = .unlimited
    #expect(await m.sections(for: .stories(seasonId: "l1")).flatMap(\.items).count == 9)
  }

  @Test func storyRowsPlayWhenLoaded() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    let (m, _) = try await h.carPlay()
    await h.engine.play(episodeId: "l1-11", listeners: [ivy], reason: .userSelected)
    let items = await m.sections(for: .stories(seasonId: "l1")).flatMap(\.items)
    #expect(items.filter(\.isPlaying).map(\.id) == ["l1-11"])
  }

  @Test func theLoadedStoryOpensItsSeasonsThenItsStories() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    let (m, _) = try await h.carPlay()
    #expect(m.levelsForCurrentStory == nil)  // nothing loaded
    await h.engine.play(episodeId: "l2-2", listeners: [ivy], reason: .userSelected)
    let levels = try #require(m.levelsForCurrentStory)
    // Like the drill-down: the collection's seasons, then the season's stories.
    #expect(levels == [.seasons(collectionId: "legends"), .stories(seasonId: "l2")])
    #expect(m.title(for: levels[1]) == "Season 2")
    let seasons = await m.sections(for: levels[0]).flatMap(\.items)
    #expect(seasons.filter(\.isPlaying).map(\.id) == ["l2"])
    let items = await m.sections(for: levels[1]).flatMap(\.items)
    #expect(items.map(\.id) == ["l2-1", "l2-2"])
    #expect(items.filter(\.isPlaying).map(\.id) == ["l2-2"])  // the story is marked as playing
    // A one-season collection skips the seasons list, and the list is titled with the
    // collection, as the drill-down's is.
    await h.engine.play(episodeId: "d1", listeners: [ivy], reason: .userSelected)
    let single = try #require(m.levelsForCurrentStory)
    #expect(single == [.stories(seasonId: "t1")])
    #expect(m.title(for: single[0]) == "Tales")
  }

  @Test func templateDepthLeavesRoomForTheDrillDown() {
    // Tab bar (1) + seasons (2) + stories (3): below the audio limit; Now Playing is pushed
    // from the root.
    #expect(CarPlayModel.maxTemplateDepth == 5)
    #expect(CarPlayModel.canPush(onStackOfDepth: 1))
    #expect(CarPlayModel.canPush(onStackOfDepth: 2))
    #expect(CarPlayModel.canPush(onStackOfDepth: 4))
    #expect(!CarPlayModel.canPush(onStackOfDepth: 5))
  }

  @Test func listenersRowsFooterAndCaps() async throws {
    let h = try await VMHarness()
    let (m, _) = try await h.carPlay()
    #expect(m.listenerRows.map(\.name) == ["Ivy", "Theo", "Mum"])
    #expect(m.listenerRows.map(\.symbol) == ["🐰", "🐻", "🦊"])
    #expect(m.listenerRows.allSatisfy { !$0.isSelected })
    #expect(m.listenersFooter == "Tap who's listening")
    await h.select(ivy, theo)
    #expect(m.listenerRows.map(\.isSelected) == [true, true, false])
    #expect(m.listenersFooter == "Listen with Ivy and Theo")
    m.limits = CarPlayLimits(maxItems: 2, maxSections: 1)
    #expect(m.listenerRows.map(\.name) == ["Ivy", "Theo"])
  }

  @Test func listenersEmptyWithoutProfiles() async throws {
    let h = try await VMHarness()
    for p in h.service.profiles {
      var gone = p
      gone.deleted = true
      gone.updatedAt = t0.addingTimeInterval(1)
      try await h.store.upsert(gone)
    }
    let (m, _) = try await h.carPlay()
    #expect(m.listenerRows.isEmpty)
    #expect(CarPlayModel.listenersEmpty.title == "No listeners yet")
  }

  @Test func storyTapDecision() {
    #expect(CarPlayModel.actionForStoryTap(selectionEmpty: true) == .showListeners)
    #expect(CarPlayModel.actionForStoryTap(selectionEmpty: false) == .play)
    #expect(
      CarPlayModel.actionForStoryTap(selectionEmpty: true, isCurrent: true, isPlaying: true)
        == .showListeners)
    #expect(
      CarPlayModel.actionForStoryTap(selectionEmpty: false, isCurrent: true, isPlaying: false)
        == .resume)
    #expect(
      CarPlayModel.actionForStoryTap(selectionEmpty: false, isCurrent: true, isPlaying: true)
        == .showNowPlaying)
  }

  @Test func nobodySelectedRoutesToListeners() async throws {
    let h = try await VMHarness()
    let (m, _) = try await h.carPlay()
    #expect(m.initialTab == .listeners)
    #expect(m.action(forStory: "l1-10") == .showListeners)
    await h.select(ivy)
    #expect(m.initialTab == .continue)
    #expect(m.action(forStory: "l1-10") == .play)
    await h.engine.play(episodeId: "l1-10", listeners: [ivy], reason: .userSelected)
    #expect(m.action(forStory: "l1-10") == .showNowPlaying)
    await h.engine.pause()
    #expect(m.action(forStory: "l1-10") == .resume)
    #expect(m.action(forStory: "l1-11") == .play)
  }
}

// MARK: - Voice search

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct VoiceSearchModelTests {
  @MainActor fileprivate struct Rig {
    let h: VMHarness
    let search: SearchModel
    let speech = FakeSpeech()
    let audio = FakeListeningAudio()
    let sleeper = ManualSleeper()
    let model: VoiceSearchModel

    init() async throws {
      h = try await VMHarness()
      search = h.search()
      let sleeper = sleeper
      model = VoiceSearchModel(
        search: search, engine: h.engine, catalog: h.catalog, recognizer: speech, audio: audio,
        sleep: { try await sleeper.sleep($0) })
    }

    /// Taps the microphone and waits until it listens.
    func start() async {
      await model.toggle()
      await eventually { model.state == .listening }
      #expect(model.state == .listening)
    }

    func hear(_ text: String) async {
      speech.emit(.partial(text))
      await eventually { search.query == VoiceSearchModel.clean(text) }
    }

    func settle() async { await eventually { !model.state.isActive } }
  }

  // MARK: Words into the field

  @Test func theRecognisersOtherReadingsReachTheSearchWithTheFinalWords() async throws {
    let r = try await Rig()
    try await addJeromeLibrary(r.h)
    await r.start()
    await r.hear("quiet nights")
    r.speech.emit(.alternatives(["Jerome.", "  "]))
    #expect(r.search.voiceAlternatives.isEmpty)  // held until the words are final
    await r.model.toggle()
    await r.settle()
    #expect(r.search.query == "quiet nights")
    #expect(r.search.voiceAlternatives == ["Jerome"])
    #expect(r.search.rows.map(\.id) == ["j1"])
  }

  @Test func partialsFillTheFieldAndTheFinalResultSettlesIt() async throws {
    let r = try await Rig()
    await r.start()
    #expect(r.speech.starts.count == 1)
    await r.hear("story")
    #expect(r.search.query == "story")
    #expect(r.search.isVoiceQuery)
    await r.hear("story l2")
    #expect(r.search.rows.map(\.id) == ["l2-1", "l2-2"])

    r.speech.emit(.final("Story l2."))
    await r.settle()
    #expect(r.search.query == "story l2")  // the sentence's full stop (and capital) change nothing
    #expect(r.search.isVoiceQuery)
    #expect(r.model.state == .idle)
    #expect(r.audio.calls == ["begin", "end"])
    #expect(r.speech.starts.count == 1)
  }

  @Test func theCatalogsWordsAreTheRecognisersVocabulary() async throws {
    let r = try await Rig()
    await r.start()
    #expect(r.speech.starts.first?.contains("Story") == true)
    #expect(r.speech.starts.first?.count ?? 0 <= SpeechVocabulary.maximumPhrases)
  }

  @Test func typingAfterVoiceMakesTheQueryTheirOwnAgain() async throws {
    let r = try await Rig()
    await r.start()
    r.speech.emit(.final("story"))
    await r.settle()
    #expect(r.search.isVoiceQuery)
    r.search.query = "story l"
    #expect(!r.search.isVoiceQuery)
    r.search.setVoiceQuery("story l2")
    #expect(r.search.isVoiceQuery)
    r.search.query = ""
    #expect(!r.search.isVoiceQuery)
  }

  @Test func theSameWordsAgainAreNotANewQuery() async throws {
    let r = try await Rig()
    await r.start()
    await r.hear("story")
    await eventually { r.sleeper.pending.contains(.milliseconds(1_500)) }
    r.speech.emit(.partial("story"))
    r.speech.emit(.partial("Story,"))  // the same words (case and the comma don't count)
    r.speech.emit(.partial("story l2"))
    await eventually { r.search.query == "story l2" }
    #expect(r.search.query == "story l2")
    // Only the new words restarted the silence wait: one wait is pending, not three.
    await eventually { r.sleeper.pending.filter { $0 == .milliseconds(1_500) }.count == 1 }
    #expect(r.sleeper.pending.filter { $0 == .milliseconds(1_500) }.count == 1)
  }

  // MARK: Playback

  @Test func listeningPausesTheStoryThroughTheEngineAndSavesItsPlace() async throws {
    let r = try await Rig()
    await r.h.select(ivy)
    await r.h.engine.play(episodeId: "l1-10", listeners: [ivy], reason: .userSelected)
    r.h.player.currentTime = 42
    #expect(r.h.engine.isPlaying)
    var playingWhenTheMicStarted: Bool?
    r.audio.onBegin = { playingWhenTheMicStarted = r.h.engine.isPlaying }

    await r.start()
    #expect(!r.h.engine.isPlaying)
    #expect(playingWhenTheMicStarted == false)  // paused before the session switched
    #expect(try await r.h.store.progress(profileId: ivy, episodeId: "l1-10")?.positionSec == 42)
  }

  @Test func theStoryDoesNotStartAgainAfterListening() async throws {
    let r = try await Rig()
    await r.h.select(ivy)
    await r.h.engine.play(episodeId: "l1-10", listeners: [ivy], reason: .userSelected)
    await r.start()
    await r.hear("story")
    r.speech.emit(.final("story"))
    await r.settle()
    #expect(!r.h.engine.isPlaying)
    #expect(r.h.engine.current?.id == "l1-10")  // still loaded, paused: the child picks one
    #expect(r.h.player.playCount == 1)
  }

  @Test func aSpeakerOnCastPausesToo() async throws {
    let r = try await Rig()
    await r.h.select(ivy)
    await r.h.engine.play(episodeId: "l1-10", listeners: [ivy], reason: .userSelected)
    let speaker = FakeAudioPlayer()
    await r.h.engine.switchPlayer(to: speaker, kind: .remote)
    await r.start()
    #expect(!r.h.engine.isPlaying)
    #expect(r.audio.calls == ["begin"])
  }

  @Test func nothingPlayingMeansNothingToPause() async throws {
    let r = try await Rig()
    await r.start()
    #expect(r.h.player.pauseCount == 0)
  }

  // MARK: Stopping

  @Test func silenceAfterWordsStops() async throws {
    let r = try await Rig()
    await r.start()
    await r.hear("story")
    await eventually { r.sleeper.pending.contains(.milliseconds(1_500)) }
    r.sleeper.fire(.milliseconds(1_500))
    await r.settle()
    #expect(r.speech.stops == 1)
    #expect(r.search.query == "story")
    #expect(r.model.state == .idle)
    #expect(r.audio.calls == ["begin", "end"])
  }

  @Test func newWordsRestartTheSilenceWait() async throws {
    let r = try await Rig()
    await r.start()
    await r.hear("story")
    await r.hear("story l2")
    // One silence wait is left, and the first one was cancelled, not fired.
    await eventually { r.sleeper.pending.filter { $0 == .milliseconds(1_500) }.count == 1 }
    #expect(r.sleeper.pending.filter { $0 == .milliseconds(1_500) }.count == 1)
    #expect(r.speech.stops == 0)
  }

  @Test func theLongestSearchIsEightSeconds() async throws {
    let r = try await Rig()
    await r.start()
    await r.hear("story")
    await r.hear("story l2")
    r.sleeper.fire(.seconds(8))
    await r.settle()
    #expect(r.speech.stops == 1)
    #expect(r.search.query == "story l2")
  }

  @Test func nobodySpeakingGivesUpKindlyAfterTheWait() async throws {
    let r = try await Rig()
    r.search.query = "earlier"
    await r.start()
    await eventually { r.sleeper.pending.contains(.seconds(5)) }
    #expect(r.sleeper.pending.contains(.seconds(5)))
    r.sleeper.fire(.seconds(5))
    await r.settle()
    #expect(r.model.state == .heardNothing)
    #expect(r.search.query == "earlier")  // kept
    #expect(!r.search.isVoiceQuery)
    #expect(r.audio.calls == ["begin", "end"])
  }

  @Test func tappingAgainStopsAndKeepsWhatWasHeard() async throws {
    let r = try await Rig()
    await r.start()
    await r.hear("story l1")
    await r.model.toggle()
    await r.settle()
    #expect(r.speech.stops == 1)
    #expect(r.model.state == .idle)
    #expect(r.search.query == "story l1")
  }

  @Test func aRecogniserThatNeverFinishesIsGivenUpOnAfterTheGrace() async throws {
    let r = try await Rig()
    r.speech.finalizesOnStop = false
    await r.start()
    await r.hear("story")
    await r.model.toggle()
    #expect(r.model.state == .listening)  // waiting for the last words
    await eventually { r.sleeper.pending.contains(.seconds(2)) }
    r.sleeper.fire(.seconds(2))
    await r.settle()
    #expect(r.model.state == .idle)
    #expect(r.search.query == "story")
    #expect(r.audio.calls == ["begin", "end"])
  }

  @Test func aStreamThatEndsWithoutAFinalResultKeepsWhatWasHeard() async throws {
    let r = try await Rig()
    await r.start()
    await r.hear("story")
    r.speech.endStream()
    await r.settle()
    #expect(r.model.state == .idle)
    #expect(r.search.query == "story")
    #expect(r.audio.calls == ["begin", "end"])
  }

  @Test func cancelDropsTheRunAndGivesTheSessionBack() async throws {
    let r = try await Rig()
    await r.start()
    await r.hear("story")
    await r.model.cancel()
    #expect(r.model.state == .idle)
    #expect(r.audio.calls == ["begin", "end"])
    #expect(r.speech.cancels >= 1)
    r.speech.emit(.final("late"))  // nothing is listening any more
    await Task.yield()
    #expect(r.search.query == "story")
  }

  // MARK: Access, errors, CarPlay

  @Test func theFirstTapAsksForAccessOnce() async throws {
    let r = try await Rig()
    r.speech.access = .notDetermined
    await r.start()
    #expect(r.speech.requests == 1)
    r.speech.emit(.final("story"))
    await r.settle()
    await r.model.toggle()  // asked already: no second question
    await eventually { r.model.state == .listening }
    #expect(r.speech.requests == 1)
    #expect(r.model.state == .listening)
  }

  @Test func deniedRestrictedAndUnavailableSayWhyAndNeverListen() async throws {
    let cases: [(SpeechAccess, VoiceSearchState)] = [
      (.deniedMicrophone, .deniedMicrophone), (.deniedSpeech, .deniedSpeech),
      (.restricted, .restricted), (.unavailable, .unavailable),
    ]
    for (access, expected) in cases {
      let r = try await Rig()
      await r.h.select(ivy)
      await r.h.engine.play(episodeId: "l1-10", listeners: [ivy], reason: .userSelected)
      r.speech.access = access
      await r.model.toggle()
      #expect(r.model.state == expected, "\(access)")
      #expect(r.speech.starts.isEmpty)
      #expect(r.audio.calls.isEmpty)
      #expect(r.h.engine.isPlaying, "a refusal doesn't pause the story")
    }
  }

  @Test func refusingWhenAskedMapsToTheSameStates() async throws {
    let r = try await Rig()
    r.speech.access = .notDetermined
    r.speech.accessAfterAsking = .deniedSpeech
    await r.model.toggle()
    #expect(r.model.state == .deniedSpeech)
    #expect(r.model.state.offersSettings)
    // The grown-up fixes it in Settings; the next tap works.
    r.speech.access = .authorized
    await r.model.toggle()
    await eventually { r.model.state == .listening }
    #expect(r.model.state == .listening)
  }

  @Test func failuresMapToStatesAndGiveTheSessionBack() async throws {
    let cases: [(SpeechFailure, VoiceSearchState)] = [
      (.failed, .failed), (.unavailable, .unavailable),
      (.access(.deniedMicrophone), .deniedMicrophone),
    ]
    for (failure, expected) in cases {
      let r = try await Rig()
      await r.start()
      await r.hear("sto")
      r.speech.emit(.failed(failure))
      await eventually { r.model.state == expected }
      #expect(r.model.state == expected, "\(failure)")
      #expect(r.audio.calls == ["begin", "end"])
    }
  }

  // MARK: Getting ready

  @Test func theMicrophoneIsNotListeningUntilTheRecogniserSaysItIsReady() async throws {
    let r = try await Rig()
    r.speech.readyOnStart = false
    await r.model.toggle()
    await eventually { r.speech.starts.count == 1 }
    #expect(r.model.state == .preparing)  // "Getting ready": language data may still load
    // Only the give-up wait runs: a slow download can't end the search by silence before it began.
    await eventually { r.sleeper.pending == [.seconds(30)] }
    #expect(r.sleeper.pending == [.seconds(30)])
    r.speech.emit(.ready)
    await eventually { r.model.state == .listening }
    await eventually {
      r.sleeper.pending.contains(.seconds(5)) && r.sleeper.pending.contains(.seconds(8))
    }
    #expect(r.sleeper.pending.contains(.seconds(8)))
    #expect(!r.sleeper.pending.contains(.seconds(30)))  // ready: no more giving up
  }

  @Test func aRecogniserThatNeverGetsReadyIsGivenUpOn() async throws {
    let r = try await Rig()
    r.speech.readyOnStart = false
    await r.model.toggle()
    await eventually { r.sleeper.pending == [.seconds(30)] }
    r.sleeper.fire(.seconds(30))
    await r.settle()
    #expect(r.model.state == .failed)
    #expect(r.audio.calls == ["begin", "end"])  // the session is given back
    #expect(r.speech.cancels >= 1)
    // And a late `ready` from it changes nothing.
    r.speech.emit(.ready)
    await Task.yield()
    #expect(r.model.state == .failed)
  }

  @Test func aFailedLanguageDownloadSaysTheInternetIsNeeded() async throws {
    let r = try await Rig()
    r.speech.readyOnStart = false
    await r.model.toggle()
    await eventually { r.speech.starts.count == 1 }
    r.speech.emit(.failed(.offline))
    await eventually { r.model.state == .offline }
    #expect(r.model.state == .offline)
    #expect(
      r.model.state.message
        == "Voice search couldn\u{2019}t get ready. Check the internet and free space, "
        + "then try again.")
    #expect(r.audio.calls == ["begin", "end"])
  }

  @Test func tappingWhileGettingReadyCancelsTheSearch() async throws {
    let r = try await Rig()
    r.speech.readyOnStart = false
    await r.model.toggle()
    await eventually { r.speech.starts.count == 1 }
    await r.model.toggle()
    #expect(r.model.state == .idle)  // nothing was heard: no "I didn't hear anything"
    #expect(r.audio.calls == ["begin", "end"])
    #expect(r.speech.cancels >= 1)
    r.speech.emit(.ready)  // a late ready from the cancelled run does nothing
    await Task.yield()
    #expect(r.model.state == .idle)
  }

  @Test func aCancelDuringTheAccessRequestEndsTheAttemptAndTheMicNeverStarts() async throws {
    let r = try await Rig()
    r.speech.access = .notDetermined
    r.speech.holdsAccessRequest = true
    let tap = Task { await r.model.toggle() }
    await eventually { r.speech.isAskingForAccess }
    #expect(r.model.state == .preparing)
    // Stop, the background, CarPlay connecting, the view going away: all end up here.
    await r.model.cancel()
    #expect(r.model.state == .idle)
    r.speech.releaseAccessRequest()
    await tap.value
    #expect(r.model.state == .idle)
    #expect(r.speech.starts.isEmpty)
    #expect(r.audio.calls.isEmpty)  // the story was not paused, the session not touched
  }

  @Test func tappingStopDuringTheAccessRequestEndsTheAttempt() async throws {
    let r = try await Rig()
    r.speech.access = .notDetermined
    r.speech.holdsAccessRequest = true
    let tap = Task { await r.model.toggle() }
    await eventually { r.speech.isAskingForAccess }
    await r.model.toggle()
    r.speech.releaseAccessRequest()
    await tap.value
    #expect(r.model.state == .idle)
    #expect(r.speech.starts.isEmpty)
  }

  @Test func carPlayConnectingDuringTheAccessRequestEndsTheAttempt() async throws {
    let r = try await Rig()
    final class Flag { var on = false }
    let carPlay = Flag()
    r.model.isCarPlayActive = { carPlay.on }
    r.speech.access = .notDetermined
    r.speech.holdsAccessRequest = true
    let tap = Task { await r.model.toggle() }
    await eventually { r.speech.isAskingForAccess }
    carPlay.on = true  // connected, and nothing cancelled yet: the attempt still must not go on
    r.speech.releaseAccessRequest()
    await tap.value
    #expect(r.model.state == .idle)
    #expect(r.speech.starts.isEmpty)
    #expect(r.audio.calls.isEmpty)
  }

  @Test func aMessageCanBeDismissedButListeningCannot() async throws {
    let r = try await Rig()
    r.speech.access = .deniedMicrophone
    await r.model.toggle()
    #expect(r.model.state.message != nil)
    r.model.dismissNotice()
    #expect(r.model.state == .idle)

    r.speech.access = .authorized
    await r.start()
    r.model.dismissNotice()
    #expect(r.model.state == .listening)
  }

  @Test func anAudioSessionThatWontRecordIsAFailureWithoutListening() async throws {
    let r = try await Rig()
    r.audio.canListen = false
    await r.model.toggle()
    #expect(r.model.state == .failed)
    #expect(r.speech.starts.isEmpty)
  }

  @Test func carPlayDisablesTheMicrophone() async throws {
    let r = try await Rig()
    final class Flag { var on = true }
    let carPlay = Flag()
    r.model.isCarPlayActive = { carPlay.on }
    #expect(!r.model.isEnabled)
    await r.model.toggle()
    #expect(r.model.state == .idle)
    #expect(r.speech.requests == 0 && r.audio.calls.isEmpty)
    carPlay.on = false
    #expect(r.model.isEnabled)
    await r.model.toggle()
    await eventually { r.model.state == .listening }
    #expect(r.model.state == .listening)
  }

  @Test func tryingAgainAfterNothingWasHeardWorks() async throws {
    let r = try await Rig()
    await r.start()
    await eventually { r.sleeper.pending.contains(.seconds(5)) }
    r.sleeper.fire(.seconds(5))
    await r.settle()
    #expect(r.model.state == .heardNothing)
    await r.start()
    #expect(r.speech.starts.count == 2)
  }
}

// MARK: - Descriptions on rows

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct DescriptionRowTests {
  private static let far =
    String(repeating: "The woods were quiet and the lanterns were low. ", count: 8)
    + "Then Jerome the bat woke everyone with a very loud song."

  /// The test catalog plus: "Moon Song" (description names Jerome far in), "Bat Night" (empty
  /// description), "Jerome Returns" (title match, description without the name).
  private func harness() async throws -> VMHarness {
    let h = try await VMHarness()
    var next = testCatalog()
    next.version = 2
    let extra: [(String, String?)] = [
      ("Moon Song", Self.far), ("Bat Night", "  \n "), ("Jerome Returns", "Back to the woods."),
    ]
    for (n, story) in extra.enumerated() {
      next.episodes.append(
        Episode(
          id: "d\(n + 2)", seasonId: "l2", number: 3 + n, title: story.0, description: story.1,
          durationSec: 900, audioPath: "d\(n + 2).m4a", format: .m4a, sizeBytes: 1, sha256: "x",
          order: 3 + n))
    }
    try JSONEncoder().encode(next).write(to: h.catalogDir.appendingPathComponent("catalog.json"))
    await h.catalog.load()
    return h
  }

  @Test func seasonRowsCarryTheTidiedDescriptionOrNone() async throws {
    let h = try await harness()
    let m = h.collection()
    await m.refresh()
    m.selectSeason("l2")
    let rows = Dictionary(uniqueKeysWithValues: m.rows.map { ($0.id, $0) })
    let moon = try #require(rows["d2"]?.description)
    #expect(moon.text == Self.far)
    #expect(moon.collapsed == [DescriptionSegment(Self.far)])  // no query: nothing marked
    #expect(moon.expanded == moon.collapsed)
    #expect(rows["d3"]?.description == nil)  // white space only: hidden
    #expect(rows["l2-1"]?.description == nil)  // none at all
  }

  @Test func aDescriptionOnlyHitShowsTheExcerptWithTheWordMarked() async throws {
    let h = try await harness()
    let m = h.search()
    m.query = "jerome"
    #expect(m.rows.map(\.id) == ["d4", "d2"])  // the title match first
    let moon = try #require(m.rows.last?.description)
    #expect(moon.text == Self.far)
    #expect(moon.collapsed.first?.text.hasPrefix("\u{2026} ") == true)
    #expect(moon.collapsed.filter(\.isMatch) == [DescriptionSegment("Jerome", isMatch: true)])
    #expect(moon.collapsed.map(\.text).joined().hasSuffix("very loud song."))
    #expect(moon.collapsed.map(\.text).joined().count < Self.far.count / 2)  // the opening is cut
    // Expanded: everything, the word still marked.
    #expect(moon.expanded.map(\.text).joined() == Self.far)
    #expect(moon.expanded.filter(\.isMatch).map(\.text) == ["Jerome"])
  }

  @Test func aTitleHitShowsTheOpeningUnmarked() async throws {
    let h = try await harness()
    let m = h.search()
    m.query = "jerome"
    let returns = try #require(m.rows.first?.description)
    #expect(returns.collapsed == [DescriptionSegment("Back to the woods.")])
    #expect(returns.expanded == returns.collapsed)
  }

  @Test func descriptionsAreBuiltOncePerQueryNotOnEveryRead() async throws {
    let h = try await harness()
    let m = h.search()
    m.query = "jerome"
    let first = m.rows
    #expect(first.count == 2)
    #expect(m.descriptionBuilds == 2)
    // Reading again, and a place arriving (which changes what `rows` reads), builds nothing.
    _ = m.rows
    await m.loadPlace(for: "d2")
    let again = m.rows
    #expect(m.descriptionBuilds == 2)
    #expect(again.map(\.description) == first.map(\.description))
    // A new query builds the new results' descriptions, once.
    m.query = "moon"
    #expect(m.rows.count == 1)
    _ = m.rows
    #expect(m.descriptionBuilds == 3)
  }

  @Test func aSpokenQueryMarksTheNameAfterTheFillerIsDropped() async throws {
    let h = try await harness()
    let m = h.search()
    m.setVoiceQuery("find me the jerome story please")
    let moon = try #require(m.rows.first { $0.id == "d2" }?.description)
    #expect(moon.collapsed.filter(\.isMatch).map(\.text) == ["Jerome"])
  }
}

// MARK: - Favourites

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct HomeFavouritesTests {
  @Test func isEmptyWithNobodySelectedOrNoHearts() async throws {
    let h = try await VMHarness()
    let m = h.home()
    #expect(m.favourites.isEmpty)
    try await h.favourites.set(true, episodeId: "l1-12", for: [ivy])
    #expect(m.favourites.isEmpty)  // nobody selected
    await h.select(theo)
    #expect(m.favourites.isEmpty)  // Theo has none
  }

  @Test func listsHeartsInLibraryOrderNotHeartingOrder() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    for id in ["d1", "l2-1", "l1-15", "l1-11"] {
      try await h.favourites.set(true, episodeId: id, for: [ivy])
    }
    let m = h.home()
    #expect(m.favourites.map(\.id) == ["l1-11", "l1-15", "l2-1", "d1"])
    #expect(m.favourites.first?.title == "Story l1-11")
    #expect(m.favourites.first?.detail == "Legends, season 1, story 11")
  }

  @Test func aStoryHeartedByTwoListenersAppearsOnce() async throws {
    let h = try await VMHarness()
    await h.select(ivy, theo)
    try await h.favourites.set(true, episodeId: "l1-12", for: [ivy, theo])
    try await h.favourites.set(true, episodeId: "l1-10", for: [theo])
    #expect(h.home().favourites.map(\.id) == ["l1-10", "l1-12"])
  }

  @Test func onlyTheSelectedListenersHeartsShow() async throws {
    let h = try await VMHarness()
    try await h.favourites.set(true, episodeId: "l1-12", for: [ivy])
    try await h.favourites.set(true, episodeId: "l1-13", for: [theo])
    let m = h.home()
    await h.select(ivy)
    #expect(m.favourites.map(\.id) == ["l1-12"])
    await h.select(theo)  // Theo on as well
    #expect(m.favourites.map(\.id) == ["l1-12", "l1-13"])
    await h.select(ivy)  // Ivy off
    #expect(m.favourites.map(\.id) == ["l1-13"])
  }

  @Test func aStoryThatLeftTheCatalogIsSkippedNotAnError() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    try await h.favourites.set(true, episodeId: "gone", for: [ivy])
    try await h.favourites.set(true, episodeId: "l1-12", for: [ivy])
    #expect(h.home().favourites.map(\.id) == ["l1-12"])
  }

  @Test func followsAHeartSetOrClearedWithoutARefresh() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    let m = h.home()
    await m.refresh()
    #expect(m.favourites.isEmpty)
    try await h.favourites.set(true, episodeId: "l1-12", for: [ivy])
    #expect(m.favourites.map(\.id) == ["l1-12"])
    try await h.favourites.set(false, episodeId: "l1-12", for: [ivy])
    #expect(m.favourites.isEmpty)
  }

  @Test func keepsEveryHeartAndLeavesTheCapToTheScreen() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    for n in 10...18 { try await h.favourites.set(true, episodeId: "l1-\(n)", for: [ivy]) }
    let all = h.home().favourites
    #expect(all.count == 9)
    #expect(all.count > HomeModel.maxFavouritesShown)
    #expect(all.map(\.id).first == "l1-10")
  }
}

/// A clock the test moves by hand.
private final class StepClock: WallClock, @unchecked Sendable {
  private let lock = NSLock()
  private var date = Date(timeIntervalSince1970: 1_800_000_000)
  func now() -> Date { lock.withLock { date } }
  func advance(_ seconds: TimeInterval) { lock.withLock { date.addTimeInterval(seconds) } }
}

/// What a "Play favourites" tap handed to the player.
@MainActor private final class StartRecorder {
  struct Call: Equatable {
    var ids: [String]
    var shuffled: Bool
    var listeners: [String]
  }
  private(set) var calls: [Call] = []
  func record(_ ids: [String], _ shuffled: Bool, _ listeners: [String]) async {
    calls.append(Call(ids: ids, shuffled: shuffled, listeners: listeners))
  }
}

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct PlayFavouritesTests {
  /// Ivy listening, with hearts on three stories set out of library order.
  fileprivate func rig(_ random: any RandomNumberGenerator = SystemRandomNumberGenerator())
    async throws
    -> (VMHarness, HomeModel)
  {
    let h = try await VMHarness(random: random)
    await h.select(ivy)
    for id in ["d1", "l1-15", "l2-1"] {
      try await h.favourites.set(true, episodeId: id, for: [ivy])
    }
    return (h, h.home())
  }

  // MARK: The button

  @Test func isHiddenWithNoFavouritesOrNobodySelected() async throws {
    let h = try await VMHarness()
    let m = h.home()
    #expect(m.playFavouritesButton == nil)
    try await h.favourites.set(true, episodeId: "l1-12", for: [ivy])
    #expect(m.playFavouritesButton == nil)  // nobody selected
    await h.select(theo)
    #expect(m.playFavouritesButton == nil)  // Theo has none
    await h.select(ivy)
    #expect(m.playFavouritesButton != nil)
    try await h.favourites.set(false, episodeId: "l1-12", for: [ivy])
    #expect(m.playFavouritesButton == nil)
  }

  @Test func saysInOrderOrShuffledForVoiceOver() async throws {
    let (_, m) = try await rig()
    let button = try #require(m.playFavouritesButton)
    #expect(button.label == "Play favourites, in order")
    m.setShuffleFavourites(true)
    #expect(m.playFavouritesButton?.label == "Play favourites, shuffled")
    m.setShuffleFavourites(false)
    #expect(m.playFavouritesButton?.label == "Play favourites, in order")
  }

  @Test func theShuffleChoiceDefaultsToInOrderAndIsKeptOnThisDevice() async throws {
    let (h, m) = try await rig()
    #expect(!m.shuffleFavourites)
    m.setShuffleFavourites(true)
    #expect(h.home().shuffleFavourites)  // a new model (a relaunch) reads it back
    let other = try await VMHarness()
    #expect(!other.home().shuffleFavourites)  // another device's settings
    m.setShuffleFavourites(false)
    #expect(!h.home().shuffleFavourites)
  }

  // MARK: Building the list

  @Test func theListIsTheCurrentListenersFavouritesInLibraryOrder() async throws {
    let (h, m) = try await rig()
    try await h.favourites.set(true, episodeId: "l1-12", for: [theo])  // not selected
    try await h.favourites.set(true, episodeId: "gone", for: [ivy])  // left the catalog
    let recorder = StartRecorder()
    #expect(await m.playFavourites(using: recorder.record) == .started)
    #expect(
      recorder.calls == [
        .init(ids: ["l1-15", "l2-1", "d1"], shuffled: false, listeners: [ivy])
      ])
  }

  @Test func bothListenersFavouritesAreInTheListOnceEach() async throws {
    let (h, m) = try await rig()
    await h.select(theo)
    try await h.favourites.set(true, episodeId: "l2-1", for: [theo])
    try await h.favourites.set(true, episodeId: "l1-11", for: [theo])
    let recorder = StartRecorder()
    _ = await m.playFavourites(using: recorder.record)
    #expect(recorder.calls.first?.ids == ["l1-11", "l1-15", "l2-1", "d1"])
    #expect(recorder.calls.first?.listeners == [ivy, theo])
  }

  @Test func inOrderModeThreeFavouritesPlayInLibraryOrderAndStopAfterTheThird() async throws {
    let (h, m) = try await rig()
    #expect(await m.playFavourites(using: h.engine.play(list:shuffled:listeners:)) == .started)
    #expect(h.engine.current?.id == "l1-15")
    #expect(h.engine.playList?.ids == ["l1-15", "l2-1", "d1"])
    await h.engine.next()
    #expect(h.engine.current?.id == "l2-1")
    await h.engine.next()
    #expect(h.engine.current?.id == "d1")
    #expect(!h.engine.hasNext)  // the library's own last story is not what ends it: the list is
    await h.engine.next()
    #expect(h.engine.current?.id == "d1")
  }

  @Test func shuffledModeIsAPermutationFixedForTheRun() async throws {
    let source = ["l1-15", "l2-1", "d1"]
    let seed = try #require(
      (1...50 as ClosedRange<UInt64>).first { seed in
        var g = SeededGenerator(seed: seed)
        return source.shuffled(using: &g) != source
      })
    var g = SeededGenerator(seed: seed)
    let expected = source.shuffled(using: &g)
    let (h, m) = try await rig(SeededGenerator(seed: seed))
    m.setShuffleFavourites(true)
    #expect(await m.playFavourites(using: h.engine.play(list:shuffled:listeners:)) == .started)
    let list = try #require(h.engine.playList)
    #expect(list.isShuffled)
    #expect(list.ids == expected)
    #expect(Set(list.ids) == Set(source))
    var played = [try #require(h.engine.current?.id)]
    for _ in 1..<source.count {
      await h.engine.next()
      played.append(try #require(h.engine.current?.id))
    }
    #expect(played == expected)  // the order held for the whole run
  }

  // MARK: Guards

  /// The button is hidden with nobody selected (so is the Favourites row); this is a tap that
  /// was already on its way when the last listener was taken off.
  @Test func aStaleTapWithNobodySelectedStartsNothingAndAsksWhoIsListening() async throws {
    let (h, m) = try await rig()
    #expect(m.playFavouritesButton != nil)
    await h.select(ivy)  // Ivy off: nobody is selected
    #expect(m.playFavouritesButton == nil)
    let recorder = StartRecorder()
    #expect(await m.playFavourites(using: recorder.record) == .needsListeners)
    #expect(recorder.calls.isEmpty)
  }

  @Test func noFavouritesStartsNothing() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    let recorder = StartRecorder()
    #expect(await h.home().playFavourites(using: recorder.record) == .hidden)
    #expect(recorder.calls.isEmpty)
  }

  @Test func aSecondTapRightAfterTheFirstStartsNoSecondRun() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    try await h.favourites.set(true, episodeId: "l1-12", for: [ivy])
    let clock = StepClock()
    let m = h.home(clock: clock)
    let recorder = StartRecorder()
    #expect(await m.playFavourites(using: recorder.record) == .started)
    clock.advance(0.3)
    #expect(await m.playFavourites(using: recorder.record) == .ignored)
    #expect(recorder.calls.count == 1)
    clock.advance(2)  // a deliberate tap later is a new run
    #expect(await m.playFavourites(using: recorder.record) == .started)
    #expect(recorder.calls.count == 2)
  }

  @Test func aTapExactlyOneSecondAfterTheFirstStartsANewRun() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    try await h.favourites.set(true, episodeId: "l1-12", for: [ivy])
    let clock = StepClock()
    let m = h.home(clock: clock)
    let recorder = StartRecorder()
    #expect(await m.playFavourites(using: recorder.record) == .started)
    clock.advance(0.999)
    #expect(await m.playFavourites(using: recorder.record) == .ignored)
    clock.advance(0.001)  // exactly one second after the first tap
    #expect(await m.playFavourites(using: recorder.record) == .started)
    #expect(recorder.calls.count == 2)
  }

  @Test func aClockThatStepsBackDoesNotBlockTheNextTap() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    try await h.favourites.set(true, episodeId: "l1-12", for: [ivy])
    let clock = StepClock()
    let m = h.home(clock: clock)
    let recorder = StartRecorder()
    #expect(await m.playFavourites(using: recorder.record) == .started)
    clock.advance(-3600)  // an hour back: a time change, or the clock being set
    #expect(await m.playFavourites(using: recorder.record) == .started)
    #expect(recorder.calls.count == 2)
  }

  @Test func aSecondTapWhileTheFirstIsStillStartingStartsNoSecondRun() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    try await h.favourites.set(true, episodeId: "l1-12", for: [ivy])
    let clock = StepClock()
    let m = h.home(clock: clock)
    let recorder = StartRecorder()
    var release: CheckedContinuation<Void, Never>?
    let first = Task { @MainActor in
      await m.playFavourites { ids, shuffled, listeners in
        await withCheckedContinuation { release = $0 }
        await recorder.record(ids, shuffled, listeners)
      }
    }
    while release == nil { await Task.yield() }
    clock.advance(5)  // well past the quick-double-tap window, but the start hasn't finished
    #expect(await m.playFavourites(using: recorder.record) == .ignored)
    release?.resume()
    #expect(await first.value == .started)
    #expect(recorder.calls.count == 1)
  }
}

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct FavouritesModelTests {
  @Test func nobodySelectedDisablesTheHeartAndWritesNothing() async throws {
    let h = try await VMHarness()
    let m = h.favouritesModel()
    let state = m.heart(for: "l1-12")
    #expect(!state.isEnabled)
    #expect(state.fill == .empty)
    #expect(try await m.toggle("l1-12") == nil)
    #expect(!h.favourites.isFavourite("l1-12", for: ivy))
  }

  @Test func anEmptyHeartOffersToAddAndFillsForEverySelectedListener() async throws {
    let h = try await VMHarness()
    await h.select(ivy, theo)
    let m = h.favouritesModel()
    let before = m.heart(for: "l1-12")
    #expect(before.isEnabled && before.fill == .empty)
    #expect(before.label == "Add to favourites")
    #expect(before.value == "")
    #expect(try await m.toggle("l1-12") == true)
    let after = m.heart(for: "l1-12")
    #expect(after.fill == .full)
    #expect(after.label == "Remove from favourites")
    #expect(after.value == "Favourite for Ivy and Theo")
    #expect(try await m.toggle("l1-12") == false)
    #expect(m.heart(for: "l1-12").fill == .empty)
  }

  @Test func someButNotAllIsHalfFullAndNamesWhoHasIt() async throws {
    let h = try await VMHarness()
    await h.select(ivy, theo)
    try await h.favourites.set(true, episodeId: "l1-12", for: [ivy])
    let m = h.favouritesModel()
    let state = m.heart(for: "l1-12")
    #expect(state.fill == .partial)
    #expect(state.value == "Favourite for Ivy, not for Theo")
    #expect(state.label == "Add to favourites")
    // A tap completes it for everyone rather than clearing Ivy's.
    #expect(try await m.toggle("l1-12") == true)
    #expect(m.heart(for: "l1-12").fill == .full)
  }

  @Test func namesComeFromTheProfilesAtRunTime() async throws {
    let h = try await VMHarness()
    await h.select(ivy, theo, mum)
    try await h.favourites.set(true, episodeId: "l1-12", for: [theo])
    let state = h.favouritesModel().heart(for: "l1-12")
    #expect(state.value == "Favourite for Theo, not for Ivy and Mum")
  }

  @Test func aSingleListenerHeartsAndClearsJustForThem() async throws {
    let h = try await VMHarness()
    await h.select(theo)
    let m = h.favouritesModel()
    #expect(try await m.toggle("l1-12") == true)
    #expect(h.favourites.isFavourite("l1-12", for: theo))
    #expect(!h.favourites.isFavourite("l1-12", for: ivy))
    #expect(m.heart(for: "l1-12").value == "Favourite for Theo")
  }

  @Test func aTapDoesWhatTheHeartShowedEvenWhenTheStoreHasMovedOn() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    let m = h.favouritesModel()
    #expect(m.heart(for: "l1-12").fill == .empty)
    // A heart that arrived by sync and that the in-memory copy has not picked up yet.
    try await h.store.setFavourite(
      Favourite(
        profileId: ivy, episodeId: "l1-12", isFavourite: true, updatedAt: t0, deviceId: "other"))
    #expect(try await m.toggle("l1-12") == true)  // the empty heart was tapped: it sets
    let stored = try #require(try await h.store.favourite(profileId: ivy, episodeId: "l1-12"))
    #expect(stored.isFavourite)
    #expect(stored.deviceId == "dev")  // this device's write, not the remote one
    #expect(m.heart(for: "l1-12").fill == .full)
  }

  @Test func theHeartFollowsTheSelection() async throws {
    let h = try await VMHarness()
    try await h.favourites.set(true, episodeId: "l1-12", for: [ivy])
    let m = h.favouritesModel()
    await h.select(ivy)
    #expect(m.heart(for: "l1-12").fill == .full)
    await h.select(theo)  // Theo on as well
    #expect(m.heart(for: "l1-12").fill == .partial)
    await h.select(ivy)  // Ivy off: Theo alone
    #expect(m.heart(for: "l1-12").fill == .empty)
  }
}

/// What a "Start bedtime" tap handed to the player and the timer.
@MainActor private final class BedtimeRecorder {
  private(set) var played: [String] = []
  private(set) var timers: [SleepTimerMode] = []
  private let engine: PlaybackEngine
  private let listeners: [String]
  init(_ engine: PlaybackEngine, listeners: [String]) {
    self.engine = engine
    self.listeners = listeners
  }
  /// Records the story, then plays it as the app does.
  func play(_ id: String) async -> Bool {
    played.append(id)
    return await engine.play(episodeId: id, listeners: listeners, reason: .userSelected)
  }
  func setTimer(_ mode: SleepTimerMode) {
    timers.append(mode)
    engine.sleepTimer.set(mode)
  }
}

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct StartBedtimeTests {
  /// Ivy listening, last on "l1-12" (a saved place), so that is her Continue story.
  fileprivate func rig() async throws -> (VMHarness, HomeModel) {
    let h = try await VMHarness()
    await h.select(ivy)
    try await h.setState(ivy, "l1-12")
    try await h.seed(ivy, "l1-12", position: 360)
    let m = h.home()
    await m.refresh()
    return (h, m)
  }

  // MARK: The button

  @Test func isDisabledWithNobodySelectedAndSaysWhy() async throws {
    let h = try await VMHarness()
    let button = try #require(h.home().startBedtimeButton)
    #expect(!button.isEnabled)
    #expect(button.label == "Start bedtime")
    #expect(button.hint == "Choose who is listening first")
  }

  @Test func isEnabledWithListenersAndNamesTheStoryAndTheCount() async throws {
    let (_, m) = try await rig()
    let button = try #require(m.startBedtimeButton)
    #expect(button.isEnabled)
    #expect(button.stories == 2)
    #expect(button.detail == "2 stories")
    #expect(button.hint == "Plays Story l1-12, then stops after 2 stories.")
    m.setBedtimeStories(1)
    #expect(m.startBedtimeButton?.detail == "1 story")
    #expect(m.startBedtimeButton?.hint == "Plays Story l1-12, then stops after 1 story.")
  }

  @Test func withNoHistoryItNamesTheFirstStoryOfTheFirstCollection() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    let m = h.home()
    await m.refresh()
    #expect(m.continueCard == nil)
    #expect(m.firstStoryId == "l1-10")
    #expect(m.startBedtimeButton?.hint == "Plays Story l1-10, then stops after 2 stories.")
  }

  // MARK: The count

  @Test func theCountStartsAtTwoAndTheChoiceIsKeptOnThisDevice() async throws {
    let (h, m) = try await rig()
    #expect(m.bedtimeStories == 2)
    m.setBedtimeStories(3)
    #expect(m.bedtimeStories == 3)
    #expect(h.home().bedtimeStories == 3)  // a new model (a relaunch) reads it back
    let other = try await VMHarness()
    #expect(other.home().bedtimeStories == 2)  // another device's settings
  }

  @Test func theCountStaysBetweenOneAndFive() async throws {
    let (h, m) = try await rig()
    m.setBedtimeStories(0)
    #expect(m.bedtimeStories == 1)
    m.setBedtimeStories(6)
    #expect(m.bedtimeStories == 5)
    h.defaults.set(9, forKey: HomeModel.bedtimeStoriesKey)  // a stored value out of range
    #expect(h.home().bedtimeStories == 2)
  }

  // MARK: The After bedtime link

  @Test func noLinkIsSavedUntilOneIsSet() async throws {
    let (h, m) = try await rig()
    #expect(m.bedtimeLink == nil)
    #expect(h.defaults.string(forKey: HomeModel.bedtimeLinkKey) == nil)
  }

  @Test func aValidLinkIsKeptWithoutTrackingAndSurvivesARelaunch() async throws {
    let (h, m) = try await rig()
    let id = "AbCdEf0123456789xyzXYZ"
    #expect(m.setBedtimeLink("  https://open.spotify.com/album/\(id)?si=abc&utm_source=x  "))
    #expect(m.bedtimeLink?.id == id && m.bedtimeLink?.kind == .album)
    #expect(
      h.defaults.string(forKey: HomeModel.bedtimeLinkKey) == "https://open.spotify.com/album/\(id)")
    #expect(h.home().bedtimeLink == m.bedtimeLink)  // a new model (a relaunch) reads it back
    let other = try await VMHarness()
    #expect(other.home().bedtimeLink == nil)  // another device's settings
  }

  @Test func aSpotifyURIIsKeptAsTheWebLink() async throws {
    let (h, m) = try await rig()
    #expect(m.setBedtimeLink("spotify:playlist:AbCdEf0123456789xyzXYZ"))
    #expect(
      h.defaults.string(forKey: HomeModel.bedtimeLinkKey)
        == "https://open.spotify.com/playlist/AbCdEf0123456789xyzXYZ")
  }

  @Test func anInvalidLinkChangesNothing() async throws {
    let (h, m) = try await rig()
    #expect(m.setBedtimeLink("spotify:album:AbCdEf0123456789xyzXYZ"))
    let before = m.bedtimeLink
    #expect(!m.setBedtimeLink("https://example.com/album/AbCdEf0123456789xyzXYZ"))
    #expect(m.bedtimeLink == before)
    #expect(h.home().bedtimeLink == before)
  }

  @Test func anEmptyEntryRemovesTheLink() async throws {
    let (h, m) = try await rig()
    #expect(m.setBedtimeLink("spotify:album:AbCdEf0123456789xyzXYZ"))
    #expect(m.setBedtimeLink("  "))
    #expect(m.bedtimeLink == nil)
    #expect(h.defaults.string(forKey: HomeModel.bedtimeLinkKey) == nil)
    #expect(h.home().bedtimeLink == nil)
  }

  @Test func aBadStoredValueIsIgnored() async throws {
    let (h, _) = try await rig()
    h.defaults.set("https://example.com/not-spotify", forKey: HomeModel.bedtimeLinkKey)
    #expect(h.home().bedtimeLink == nil)
  }

  @Test func theLinkDoesNotChangeWhatStartBedtimeDoes() async throws {
    let (_, m) = try await rig()
    let before = m.startBedtimeButton
    #expect(m.setBedtimeLink("spotify:album:AbCdEf0123456789xyzXYZ"))
    #expect(m.startBedtimeButton == before)
  }

  // MARK: Starting

  @Test func startsTheContinueStoryWithTwoStories() async throws {
    let (h, m) = try await rig()
    let outcome = await m.startBedtime(
      play: { await h.engine.play(episodeId: $0, listeners: [ivy], reason: .userSelected) },
      setTimer: { h.engine.sleepTimer.set($0) })
    #expect(outcome == .started)
    await h.engine.flush()  // the timer counts the story that is loaded when the engine gets to it
    #expect(h.engine.current?.id == "l1-12")
    #expect(h.engine.isPlaying)
    #expect(h.engine.sleepTimer.mode == .stories(2))
    #expect(h.engine.sleepTimer.storiesStarted == 1)
    #expect(h.nowPlaying().sleepLabel == "Story 1 of 2")
  }

  @Test func theNextTapUsesTheChangedCount() async throws {
    let (h, m) = try await rig()
    m.setBedtimeStories(3)
    await m.startBedtime(
      play: { await h.engine.play(episodeId: $0, listeners: [ivy], reason: .userSelected) },
      setTimer: { h.engine.sleepTimer.set($0) })
    await h.engine.flush()
    #expect(h.engine.sleepTimer.mode == .stories(3))
    #expect(h.nowPlaying().sleepLabel == "Story 1 of 3")
  }

  @Test func withNoContinueStoryItStartsTheFirstStoryOfTheFirstCollection() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    let m = h.home()
    let recorder = BedtimeRecorder(h.engine, listeners: [ivy])
    #expect(await m.startBedtime(play: recorder.play, setTimer: recorder.setTimer) == .started)
    #expect(recorder.played == ["l1-10"])
  }

  @Test func aRunAlreadyOnIsReplacedByANewOneAtStoryOne() async throws {
    let (h, m) = try await rig()
    h.engine.sleepTimer.set(.stories(2))
    await h.engine.play(episodeId: "l1-15", listeners: [ivy], reason: .userSelected)
    await h.engine.next()
    #expect(h.engine.sleepTimer.storiesStarted == 2)
    await m.startBedtime(
      play: { await h.engine.play(episodeId: $0, listeners: [ivy], reason: .userSelected) },
      setTimer: { h.engine.sleepTimer.set($0) })
    await h.engine.flush()
    #expect(h.engine.sleepTimer.mode == .stories(2))
    #expect(h.engine.sleepTimer.storiesStarted == 1)
  }

  /// Kid mode ended on the story that plays for the child (`theo`), Ivy now selected: Start
  /// bedtime carries it on without `play`, so nothing may drop the hand-over, and the stories after
  /// it are Ivy's.
  @Test func startingBedtimeOnAHeldStoryKeepsTheHandOverToTheGrownUps() async throws {
    let (h, m) = try await rig()
    await h.engine.play(episodeId: "l1-12", listeners: [theo], reason: .userSelected)
    h.engine.handOverListeners(KidModeFlow.handOver(story: "l1-12", selected: [ivy]))
    let recorder = BedtimeRecorder(h.engine, listeners: [ivy])
    #expect(await m.startBedtime(play: recorder.play, setTimer: recorder.setTimer) == .started)
    #expect(recorder.played.isEmpty)  // carried on: no play
    #expect(h.engine.listeners == [theo])
    #expect(h.engine.listenerHandOver == ListenerHandOver(storyId: "l1-12", listeners: [ivy]))
    await h.player.drain()
    h.player.emit(.ended)  // auto-advance
    await h.player.drain()
    #expect(h.engine.current?.id != "l1-12")
    #expect(h.engine.listeners == [ivy])
  }

  @Test func whenTheContinueStoryIsAlreadyPlayingItIsNotRestarted() async throws {
    let (h, m) = try await rig()
    await h.engine.play(episodeId: "l1-12", listeners: [ivy], reason: .userSelected)
    let recorder = BedtimeRecorder(h.engine, listeners: [ivy])
    #expect(await m.startBedtime(play: recorder.play, setTimer: recorder.setTimer) == .started)
    #expect(recorder.played.isEmpty)
    #expect(recorder.timers == [.stories(2)])
  }

  // MARK: Nothing risky

  @Test func nobodySelectedStartsNothing() async throws {
    let h = try await VMHarness()
    let recorder = BedtimeRecorder(h.engine, listeners: [])
    #expect(
      await h.home().startBedtime(play: recorder.play, setTimer: recorder.setTimer)
        == .needsListeners)
    #expect(recorder.played.isEmpty && recorder.timers.isEmpty)
  }

  @Test func aStoryThatIsNotDownloadedLeavesTheTimerOffAndSaysSo() async throws {
    let h = try await VMHarness(isOnline: { false })
    await h.select(ivy)
    let m = h.home()
    let outcome = await m.startBedtime(
      play: { await h.engine.play(episodeId: $0, listeners: [ivy], reason: .userSelected) },
      setTimer: { h.engine.sleepTimer.set($0) })
    #expect(outcome == .notStarted)
    #expect(h.engine.lastError == PlaybackEngine.notDownloadedMessage)
    #expect(h.engine.current == nil)
    #expect(h.engine.sleepTimer.mode == .off)
  }

  // MARK: A start that does not run

  /// A is the Continue story, loaded and paused.
  fileprivate func pausedOnA() async throws -> (VMHarness, HomeModel) {
    let (h, m) = try await rig()
    await h.engine.play(episodeId: "l1-12", listeners: [ivy], reason: .userSelected)
    await h.engine.pause()
    #expect(h.engine.current?.id == "l1-12" && !h.engine.isPlaying)
    return (h, m)
  }

  /// Holds the next start in `beforeStartingPlayback`, as the Cast session does while it settles,
  /// and taps Start bedtime; returns once the tap is waiting.
  fileprivate func tapWhileHeld(_ h: VMHarness, _ m: HomeModel, _ gate: Gate) async
    -> Task<StartBedtimeOutcome, Never>
  {
    h.engine.beforeStartingPlayback = {
      await gate.pass()
      return .held
    }
    let tap = Task { @MainActor in
      await m.startBedtime(
        play: { await h.engine.play(episodeId: $0, listeners: [ivy], reason: .userSelected) },
        setTimer: { h.engine.sleepTimer.set($0) })
    }
    await gate.arrived()
    return tap
  }

  @Test func aStartCancelledByPauseWhileHeldLeavesTheTimerOffEvenThoughTheStoryIsLoaded()
    async throws
  {
    let (h, m) = try await pausedOnA()
    let gate = Gate()
    let tap = await tapWhileHeld(h, m, gate)
    await h.engine.pause()  // cancels the starts held
    await gate.release()
    #expect(await tap.value == .notStarted)
    await h.engine.flush()
    #expect(h.engine.sleepTimer.mode == .off)
    #expect(!h.engine.isPlaying)
  }

  @Test func aStartSupersededByALaterPlayWhileHeldLeavesTheTimerOff() async throws {
    let (h, m) = try await pausedOnA()
    let gate = Gate()
    let tap = await tapWhileHeld(h, m, gate)
    let later = Task { @MainActor in
      await h.engine.play(episodeId: "l1-12", listeners: [ivy], reason: .userSelected)
    }
    await Task.yield()
    await gate.release()
    #expect(await tap.value == .notStarted)
    _ = await later.value
    await h.engine.flush()
    #expect(h.engine.sleepTimer.mode == .off)
  }

  @Test func aHeldStartThatIsLeftAloneStartsAndSetsTheTimer() async throws {
    let (h, m) = try await pausedOnA()
    let gate = Gate()
    let tap = await tapWhileHeld(h, m, gate)
    await gate.release()
    #expect(await tap.value == .started)
    await h.engine.flush()
    #expect(h.engine.isPlaying)
    #expect(h.engine.sleepTimer.mode == .stories(2))
  }

  @Test func aFailedStartWhileTheStoryIsStillLoadedLeavesTheTimerOffAndSaysSo() async throws {
    let network = Network(online: true)
    let h = try await VMHarness(isOnline: { network.online })
    await h.select(ivy)
    try await h.setState(ivy, "l1-12")
    try await h.seed(ivy, "l1-12", position: 360)
    let m = h.home()
    // A is loaded from a stream, paused; then the device goes offline, and A is not downloaded.
    await h.engine.play(episodeId: "l1-12", listeners: [ivy], reason: .userSelected)
    await h.engine.pause()
    network.online = false
    let outcome = await m.startBedtime(
      play: { await h.engine.play(episodeId: $0, listeners: [ivy], reason: .userSelected) },
      setTimer: { h.engine.sleepTimer.set($0) })
    #expect(outcome == .notStarted)
    #expect(h.engine.lastError == PlaybackEngine.notDownloadedMessage)
    #expect(h.engine.current?.id == "l1-12")  // still loaded: only the error check can tell
    #expect(h.engine.sleepTimer.mode == .off)
  }

  @Test func aSecondTapRightAfterTheFirstStartsNoSecondRun() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    let clock = StepClock()
    let m = h.home(clock: clock)
    let recorder = BedtimeRecorder(h.engine, listeners: [ivy])
    #expect(await m.startBedtime(play: recorder.play, setTimer: recorder.setTimer) == .started)
    clock.advance(0.3)
    #expect(await m.startBedtime(play: recorder.play, setTimer: recorder.setTimer) == .ignored)
    #expect(recorder.played.count == 1)
    clock.advance(2)  // a deliberate tap later is a new run
    #expect(await m.startBedtime(play: recorder.play, setTimer: recorder.setTimer) == .started)
  }
}

/// The kid screen's content: the child's Continue story (else the first story), the next few
/// stories, and the words for an empty library.
@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct KidScreenModelTests {
  fileprivate func model(_ h: VMHarness) -> (KidScreenModel, HomeModel) {
    let home = h.home()
    return (KidScreenModel(home: home, catalog: h.catalog), home)
  }

  @Test func showsTheKidsContinueStoryAndTheNextFour() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    try await h.setState(ivy, "l1-12")
    try await h.seed(ivy, "l1-12", position: 360)
    let (kid, home) = model(h)
    await home.refresh()
    let story = try #require(kid.story)
    #expect(story.episodeId == "l1-12")
    #expect(story.title == "Story l1-12")
    #expect(kid.next.map(\.id) == ["l1-13", "l1-14", "l1-15", "l1-16"])
    #expect(KidScreenModel.maxNext == 4)
    #expect(!kid.isEmpty)
  }

  @Test func withNoHistoryItShowsTheFirstStoryOfTheFirstCollectionAndWhatFollows() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    let (kid, home) = model(h)
    await home.refresh()
    #expect(home.continueCard == nil)
    let story = try #require(kid.story)
    #expect(story.episodeId == "l1-10")
    #expect(story.title == "Story l1-10")
    #expect(story.position == 0)
    #expect(kid.next.map(\.id) == ["l1-11", "l1-12", "l1-13", "l1-14"])
  }

  @Test func theNextRowRunsOnIntoTheNextSeasonAndShowsWhereItIs() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    try await h.setState(ivy, "l1-17")
    try await h.seed(ivy, "l1-17", position: 10)
    let (kid, home) = model(h)
    await home.refresh()
    #expect(kid.next.map(\.id) == ["l1-18", "l2-1", "l2-2", "d1"])
    #expect(kid.next.last?.detail == "Tales, story 1")
  }

  @Test func theLastStoriesHaveFewerTilesAndNoneAfterTheLibraryEnds() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    try await h.setState(ivy, "l2-2")
    try await h.seed(ivy, "l2-2", position: 10)
    let (kid, home) = model(h)
    await home.refresh()
    #expect(kid.next.map(\.id) == ["d1"])
    try await h.setState(ivy, "d1", t0.addingTimeInterval(60))
    try await h.seed(ivy, "d1", position: 5)
    await home.refresh()
    #expect(kid.story?.episodeId == "d1")
    #expect(kid.next.isEmpty)
  }

  @Test func anEmptyLibraryAsksForAGrownUp() async throws {
    let h = try await VMHarness()
    await h.select(ivy)
    var empty = testCatalog()
    empty.version = 2
    empty.collections = []
    empty.seasons = []
    empty.episodes = []
    try JSONEncoder().encode(empty).write(to: h.catalogDir.appendingPathComponent("catalog.json"))
    await h.catalog.load()
    let (kid, home) = model(h)
    await home.refresh()
    #expect(kid.story == nil)
    #expect(kid.next.isEmpty)
    #expect(kid.isEmpty)
    #expect(KidScreenModel.emptyMessage == "Ask a grown-up to add stories")
  }

  @Test func theKidsStoryIsTheirOwnNotAnotherListenersAndTheNextRowFollowsIt() async throws {
    let h = try await VMHarness()
    try await h.setState(ivy, "l1-12")
    try await h.seed(ivy, "l1-12", position: 360)
    try await h.setState(theo, "l1-14")
    try await h.seed(theo, "l1-14", position: 100)
    await h.select(theo)
    let (kid, home) = model(h)
    await home.refresh()
    #expect(kid.story?.episodeId == "l1-14")
    #expect(kid.next.first?.id == "l1-15")
  }

  @Test func labelsReadThePlayAndTheTitle() {
    #expect(
      KidScreenModel.playLabel(title: "The Lantern Path", isPlaying: false)
        == "Play The Lantern Path")
    #expect(
      KidScreenModel.playLabel(title: "The Lantern Path", isPlaying: true)
        == "Pause The Lantern Path")
    #expect(KidScreenModel.tileLabel(title: "The Quiet Pond") == "Play The Quiet Pond")
  }

  @Test func theFirstStoryCardNamesItsCollectionSeasonAndStory() async throws {
    let h = try await VMHarness()
    let card = try #require(h.home().firstStoryCard)
    #expect(card.episodeId == "l1-10")
    #expect(card.subtitle == "Legends, season 1, story 10")
    #expect(card.remainingText == "15 min")
    #expect(card.position == 0)
  }

  @Test func theFirstStoryCardFallsBackToTheCollectionTitleWithoutASubtitle() async throws {
    let h = try await VMHarness()
    var only = testCatalog()
    only.version = 2
    only.collections.removeAll { $0.id == "legends" }
    only.seasons.removeAll { $0.collectionId == "legends" }
    only.episodes.removeAll { $0.seasonId.hasPrefix("l") }
    try JSONEncoder().encode(only).write(to: h.catalogDir.appendingPathComponent("catalog.json"))
    await h.catalog.load()
    let card = try #require(h.home().firstStoryCard)
    #expect(card.episodeId == "d1")
    #expect(card.subtitle == "Tales, season 1, story 1")
  }

  @Test func theFirstStoryCardSkipsEmptyArtworkPathsForTheNextOneUp() async throws {
    let h = try await VMHarness()
    var art = testCatalog()
    art.version = 2
    art.episodes[0].artwork = ""
    art.seasons[0].artwork = ""
    try JSONEncoder().encode(art).write(to: h.catalogDir.appendingPathComponent("catalog.json"))
    await h.catalog.load()
    let card = try #require(h.home().firstStoryCard)
    #expect(card.artworkURL?.lastPathComponent == "a.jpg")  // the collection's
  }
}
