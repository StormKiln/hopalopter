import Foundation
import MWPCore
import Testing

@testable import MWPKit

/// What the downloader asked the manager for; everything the manager would know is set by hand.
@MainActor final class FakeAutoQueue: AutoDownloadQueue {
  var state: [String: DownloadState] = [:]
  var removed: Set<String> = []
  private(set) var requests: [[String]] = []
  func downloadAutomatically(episodes: [Episode]) async { requests.append(episodes.map(\.id)) }
  func isRemovedByUser(_ id: String) -> Bool { removed.contains(id) }
  func clearRequests() {
    requests = []
    reconciles = []
  }
  struct Reconcile: Equatable {
    var keep: Set<String>
    var stopRunning: Bool
  }
  private(set) var reconciles: [Reconcile] = []
  var backlog: Int64 = 0
  var automaticBytesRemaining: Int64 { backlog }
  func reconcileAutomatic(keeping keep: Set<String>, stopRunning: Bool) async {
    reconciles.append(Reconcile(keep: keep, stopRunning: stopRunning))
  }
  /// Every story asked for, in the order asked.
  var asked: [String] { requests.flatMap { $0 } }
}

/// A store whose reads for some profiles fail.
final class FlakyStore: FamilyStore, @unchecked Sendable {
  let inner = InMemoryFamilyStore()
  private let lock = NSLock()
  private var failing: Set<String> = []
  struct ReadFailed: Error {}
  func fail(_ profileId: String) { lock.withLock { _ = failing.insert(profileId) } }
  private func check(_ id: String) throws {
    if lock.withLock({ failing.contains(id) }) { throw ReadFailed() }
  }
  func profiles() async throws -> [Profile] { try await inner.profiles() }
  func upsert(_ p: Profile) async throws { try await inner.upsert(p) }
  func progress(profileId: String, episodeId: String) async throws -> EpisodeProgress? {
    try check(profileId)
    return try await inner.progress(profileId: profileId, episodeId: episodeId)
  }
  func upsert(_ p: EpisodeProgress) async throws { try await inner.upsert(p) }
  func state(profileId: String) async throws -> ProfileState? {
    try check(profileId)
    return try await inner.state(profileId: profileId)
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

@Suite(.serialized) @MainActor struct AutoDownloaderTests {
  static let mb: Int64 = 1_000_000
  static let gb: Int64 = 1_000_000_000

  /// One collection of ten stories, s01 to s10, 10 MB each.
  static let index: CatalogIndex = {
    let episodes = (1...10).map { n in
      Episode(
        id: String(format: "s%02d", n), seasonId: "season", number: n, title: "Story \(n)",
        durationSec: 600, audioPath: "s\(n).m4a", format: .m4a, sizeBytes: 10 * mb,
        sha256: String(repeating: "a", count: 64), order: n)
    }
    return CatalogIndex(
      Catalog(
        version: 1, collections: [StoryCollection(id: "c", title: "C", order: 1)],
        seasons: [
          Season(id: "season", collectionId: "c", number: 1, title: "S", order: 1, sizeBytes: 0)
        ],
        episodes: episodes))
  }()

  struct Setup {
    let downloader: AutoDownloader
    let queue: FakeAutoQueue
    let store: FlakyStore
    let defaults: UserDefaults
    let env: Env
  }

  /// What the device looks like right now.
  @MainActor final class Env {
    var downloaded: Set<String> = []
    var lowPower = false
    var clock = 100.0
    var space: VolumeSpace? = VolumeSpace(
      available: 100 * AutoDownloaderTests.gb, total: 200 * AutoDownloaderTests.gb)
    var index: CatalogIndex? = AutoDownloaderTests.index
  }

  func make(
    defaults: UserDefaults = freshDefaults(), profiles: [String] = ["ivy"], settled: Bool = true
  ) async throws -> Setup {
    let store = FlakyStore()
    for (n, id) in profiles.enumerated() {
      try await store.upsert(
        Profile(
          id: id, name: id, avatar: Avatar(symbol: "star", colorHex: "#FFFFFF"), sortOrder: n,
          updatedAt: Date(timeIntervalSince1970: 1), deviceId: "d", deleted: false))
    }
    let queue = FakeAutoQueue()
    let env = Env()
    let downloader = AutoDownloader(
      queue: queue, files: FakeEnvFiles(env), store: store, defaults: defaults,
      index: { env.index }, isLowPowerMode: { env.lowPower }, space: { env.space },
      log: { _ in })
    if settled {
      downloader.syncFinished()
      try await waitUntil("the first run") { !downloader.isBusy }
      queue.clearRequests()
    }
    return Setup(downloader: downloader, queue: queue, store: store, defaults: defaults, env: env)
  }

  /// The listener is on `story`, part way through it.
  func place(_ s: Setup, _ profile: String, on story: String, at position: Double = 30)
    async throws
  {
    s.env.clock += 1  // a later write wins
    try await s.store.upsert(
      ProfileState(
        profileId: profile, lastEpisodeId: story,
        updatedAt: Date(timeIntervalSince1970: s.env.clock),
        deviceId: "d"))
    try await s.store.upsert(
      EpisodeProgress(
        profileId: profile, episodeId: story, positionSec: position,
        updatedAt: Date(timeIntervalSince1970: s.env.clock), deviceId: "d"))
  }

  // MARK: What is downloaded

  @Test func aListenerAtStory5GetsStories5To7() async throws {
    let s = try await make()
    try await place(s, "ivy", on: "s05")
    await s.downloader.run()
    #expect(s.queue.requests == [["s05", "s06", "s07"]])
    #expect(s.downloader.status == .ready)
  }

  @Test func aListenerWithNoPlaceStartsAtTheFirstStory() async throws {
    let s = try await make()
    await s.downloader.run()
    #expect(s.queue.requests == [["s01", "s02", "s03"]])
  }

  @Test func whenThePlaceMovesOnAnotherDeviceTheNextStoryIsQueuedAfterTheSync() async throws {
    let s = try await make()
    try await place(s, "ivy", on: "s05")
    await s.downloader.run()
    s.env.downloaded = ["s05", "s06", "s07"]
    s.queue.state = [:]

    try await place(s, "ivy", on: "s06")  // the other device; this one syncs
    await s.downloader.run()
    #expect(s.queue.requests.last == ["s08"])
  }

  @Test func aStoryThatEndedMovesTheWindowToTheNextOne() async throws {
    let s = try await make()
    try await place(s, "ivy", on: "s05", at: 0)
    try await s.store.insert(
      ListenEvent(
        id: UUID(), profileId: "ivy", episodeId: "s05",
        completedAt: Date(timeIntervalSince1970: s.env.clock + 1), deviceId: "d"))
    await s.downloader.run()
    #expect(s.queue.requests == [["s06", "s07", "s08"]])
  }

  @Test func aStoryHeardBeforeAndStartedAgainStaysInTheWindow() async throws {
    let s = try await make()
    try await place(s, "ivy", on: "s05", at: 0)
    try await s.store.insert(
      ListenEvent(
        id: UUID(), profileId: "ivy", episodeId: "s05",
        completedAt: Date(timeIntervalSince1970: 6), deviceId: "d"))
    await s.downloader.run()
    #expect(s.queue.requests == [["s05", "s06", "s07"]])
  }

  @Test func storiesAlreadyOnTheDeviceAreNotAskedFor() async throws {
    let s = try await make()
    try await place(s, "ivy", on: "s05")
    s.env.downloaded = ["s05", "s06"]
    await s.downloader.run()
    #expect(s.queue.requests == [["s07"]])
  }

  @Test func aLibraryThatIsAlreadyDownloadedHasNothingToDo() async throws {
    let s = try await make()
    try await place(s, "ivy", on: "s05")
    s.env.downloaded = Set((1...10).map { String(format: "s%02d", $0) })
    await s.downloader.run()
    #expect(s.queue.requests.isEmpty)
    #expect(s.downloader.status == .ready)
  }

  @Test func theWindowSizeIsTheSettingAndStaysInOneToFive() async throws {
    let s = try await make()
    #expect(s.downloader.window == 3)
    s.downloader.window = 9
    #expect(s.downloader.window == 5)
    s.downloader.window = 0
    #expect(s.downloader.window == 1)
    s.downloader.window = 2
    await s.downloader.run()
    #expect(s.queue.requests.last == ["s01", "s02"])
  }

  @Test func changingTheWindowRunsAgainByItself() async throws {
    let s = try await make()
    s.downloader.window = 4
    try await waitUntil("a run") { s.queue.requests.last == ["s01", "s02", "s03", "s04"] }
  }

  // MARK: Several listeners

  @Test func everyListenersNextStoryComesBeforeAnyonesSecond() async throws {
    let s = try await make(profiles: ["ivy", "theo"])
    try await place(s, "ivy", on: "s02")
    try await place(s, "theo", on: "s08")
    await s.downloader.run()
    #expect(s.queue.requests == [["s02", "s08", "s03", "s09", "s04", "s10"]])
  }

  @Test func aProfileWhosePlaceCannotBeReadIsSkippedNotStartedFromTheBeginning() async throws {
    let s = try await make(profiles: ["ivy", "theo"])
    try await place(s, "ivy", on: "s02")
    try await place(s, "theo", on: "s08")
    s.store.fail("theo")
    await s.downloader.run()
    // Theo's read threw: nothing for him this run (not stories 1 to 3, which "no place" means).
    #expect(s.queue.requests == [["s02", "s03", "s04"]])
  }

  // MARK: When it runs

  @Test func nothingRunsUntilTheFirstSyncHasFinished() async throws {
    let s = try await make(settled: false)
    await s.downloader.run()
    s.downloader.requestRun()
    try await waitUntil("the request") { !s.downloader.isBusy }
    #expect(s.queue.requests.isEmpty)

    s.downloader.syncFinished()  // profiles and places have arrived
    try await waitUntil("a run") { !s.queue.requests.isEmpty }
    #expect(s.queue.requests == [["s01", "s02", "s03"]])
  }

  @Test func aCatalogThatIsNotLoadedYetPlansNothing() async throws {
    let s = try await make()
    s.env.index = nil
    await s.downloader.run()
    #expect(s.queue.requests.isEmpty)
  }

  @Test func runsThatOverlapAreCoalescedAndTheLastOneSeesTheLatestPlace() async throws {
    let s = try await make()
    try await place(s, "ivy", on: "s02")
    let a = Task { await s.downloader.run() }
    let b = Task { await s.downloader.run() }
    await a.value
    await b.value
    #expect(s.queue.requests.count <= 2)
    #expect(s.queue.requests.last == ["s02", "s03", "s04"])
  }

  // MARK: The switch

  @Test func withTheSwitchOffNothingStartsAndTheFilesStay() async throws {
    let defaults = freshDefaults()
    let s = try await make(defaults: defaults)
    s.env.downloaded = ["s01"]
    s.downloader.isEnabled = false
    await s.downloader.run()
    #expect(s.queue.requests.isEmpty)
    #expect(s.downloader.status == .off)
    #expect(s.env.downloaded == ["s01"])
  }

  @Test func turningTheSwitchOnRunsAtOnce() async throws {
    let defaults = freshDefaults()
    defaults.set(false, forKey: AutoDownloader.enabledKey)
    let s = try await make(defaults: defaults)
    await s.downloader.run()
    #expect(s.queue.requests.isEmpty)
    s.downloader.isEnabled = true
    try await waitUntil("a run") { !s.queue.requests.isEmpty }
  }

  @Test func theSwitchDefaultsToOnAndTheSettingsAreRemembered() async throws {
    let defaults = freshDefaults()
    let first = try await make(defaults: defaults)
    #expect(first.downloader.isEnabled)
    #expect(first.downloader.window == AutoDownloadPlanner.defaultWindow)
    first.downloader.isEnabled = false
    first.downloader.window = 5
    let second = try await make(defaults: defaults)
    #expect(!second.downloader.isEnabled)
    #expect(second.downloader.window == 5)
  }

  @Test func aSavedWindowOutsideOneToFiveIsBroughtBack() async throws {
    let defaults = freshDefaults()
    defaults.set(40, forKey: AutoDownloader.windowKey)
    #expect(try await make(defaults: defaults).downloader.window == 5)
    defaults.set(0, forKey: AutoDownloader.windowKey)
    #expect(try await make(defaults: defaults).downloader.window == 1)
  }

  // MARK: Low Power Mode and free space

  @Test func lowPowerModeStopsEverythingAndSaysWhy() async throws {
    let s = try await make()
    s.env.lowPower = true
    await s.downloader.run()
    #expect(s.queue.requests.isEmpty)
    #expect(s.downloader.status == .lowPowerMode)

    s.env.lowPower = false
    await s.downloader.run()
    #expect(s.queue.requests.count == 1)
    #expect(s.downloader.status == .ready)
  }

  @Test func lessSpaceThanTheRuleAllowsStopsEverythingAndSaysWhy() async throws {
    let s = try await make()
    // 8 GB disk with 1.02 GB free: the three 10 MB stories would leave 0.99 GB.
    s.env.space = VolumeSpace(available: Self.gb + 20 * Self.mb, total: 8 * Self.gb)
    await s.downloader.run()
    #expect(s.queue.requests.isEmpty)
    #expect(s.downloader.status == .notEnoughSpace)

    s.env.space = VolumeSpace(available: Self.gb + 30 * Self.mb, total: 8 * Self.gb)
    await s.downloader.run()
    #expect(s.queue.requests.count == 1)
    #expect(s.downloader.status == .ready)
  }

  @Test func spaceThatCannotBeReadCountsAsNotEnough() async throws {
    let s = try await make()
    s.env.space = nil
    await s.downloader.run()
    #expect(s.queue.requests.isEmpty)
    #expect(s.downloader.status == .notEnoughSpace)
  }

  @Test func onlyWhatIsStillToBeFetchedCountsAgainstTheSpace() async throws {
    let s = try await make()
    // Two of the three are already running or on the device: only 10 MB is still to come.
    s.env.downloaded = ["s01"]
    s.queue.state = ["s02": .downloading(0.5)]
    s.env.space = VolumeSpace(available: Self.gb + 11 * Self.mb, total: 8 * Self.gb)
    await s.downloader.run()
    #expect(s.queue.requests == [["s02", "s03"]])  // the running one is passed on, to keep its turn
  }

  @Test func aNothingToFetchRunNeverComplainsAboutSpace() async throws {
    let s = try await make()
    s.env.downloaded = ["s01", "s02", "s03"]
    s.env.space = VolumeSpace(available: 1, total: 8 * Self.gb)
    await s.downloader.run()
    #expect(s.downloader.status == .ready)
  }

  // MARK: Taking back what is no longer wanted

  @Test func everyRunFirstDropsWhatIsNoLongerInThePlan() async throws {
    let s = try await make()
    try await place(s, "ivy", on: "s05")
    await s.downloader.run()
    #expect(s.queue.reconciles == [.init(keep: ["s05", "s06", "s07"], stopRunning: false)])
  }

  @Test func switchingOffTakesBackEverythingAutomaticAtOnce() async throws {
    let s = try await make()
    s.downloader.isEnabled = false
    try await waitUntil("a run") { !s.downloader.isBusy }
    #expect(s.queue.reconciles.last == .init(keep: [], stopRunning: true))
    #expect(s.queue.requests.isEmpty)
  }

  @Test func lowPowerModeTakesBackEverythingAutomatic() async throws {
    let s = try await make()
    s.env.lowPower = true
    await s.downloader.run()
    #expect(s.queue.reconciles.last == .init(keep: [], stopRunning: true))
    #expect(s.downloader.status == .lowPowerMode)
  }

  @Test func notEnoughSpaceTakesBackEverythingAutomatic() async throws {
    let s = try await make()
    s.env.space = VolumeSpace(available: Self.gb, total: 8 * Self.gb)
    await s.downloader.run()
    #expect(s.queue.reconciles.last == .init(keep: [], stopRunning: true))
    #expect(s.downloader.status == .notEnoughSpace)
  }

  @Test func whatIsStillQueuedCountsAgainstTheSpace() async throws {
    let s = try await make()
    // Three stories of 10 MB are wanted and none is on its way yet: room for 30 MB.
    s.env.space = VolumeSpace(available: Self.gb + 45 * Self.mb, total: 8 * Self.gb)
    await s.downloader.run()
    #expect(s.queue.requests.count == 1)

    // 20 MB more is already queued or running: 50 MB in all does not fit.
    s.queue.clearRequests()
    s.queue.backlog = 20 * Self.mb
    await s.downloader.run()
    #expect(s.queue.requests.isEmpty)
    #expect(s.downloader.status == .notEnoughSpace)
  }

  // MARK: The sync gate closes again

  @Test func aSyncThatIsStartingClosesTheGateUntilItHasFinished() async throws {
    let s = try await make()
    s.downloader.syncStarting()  // pairing: the family's history is on its way
    try await place(s, "ivy", on: "s05")
    await s.downloader.run()
    s.downloader.requestRun()
    try await waitUntil("the request") { !s.downloader.isBusy }
    #expect(s.queue.requests.isEmpty)

    s.downloader.syncFinished()
    try await waitUntil("a run") { !s.queue.requests.isEmpty }
    #expect(s.queue.requests == [["s05", "s06", "s07"]])
  }

  // MARK: Removed stories

  @Test func aStoryTheUserRemovedIsNeitherAskedForNorCountedAgainstTheSpace() async throws {
    let s = try await make()
    s.queue.removed = ["s01"]
    // Room for two stories only.
    s.env.space = VolumeSpace(available: Self.gb + 21 * Self.mb, total: 8 * Self.gb)
    await s.downloader.run()
    #expect(s.queue.requests == [["s02", "s03"]])
    #expect(s.downloader.status == .ready)
  }
}

/// `FakeFiles`, following the test's own list of what is downloaded.
struct FakeEnvFiles: LocalFileResolving {
  let env: AutoDownloaderTests.Env
  init(_ env: AutoDownloaderTests.Env) { self.env = env }
  func localURL(for episode: Episode) async -> URL? {
    await MainActor.run {
      env.downloaded.contains(episode.id) ? URL(fileURLWithPath: "/tmp/\(episode.id)") : nil
    }
  }
}
