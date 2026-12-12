import Foundation
import MWPCore
import Observation

/// The big "step back into the story" card.
public struct ContinueCard: Sendable, Equatable {
  public var episodeId: String
  public var title: String
  /// "Legends, season 1, story 12": the collection's `subtitle` (else its title).
  public var subtitle: String
  /// "9 minutes left"; nil when the story's length is unknown.
  public var remainingText: String?
  /// Where it resumes, in seconds.
  public var position: Double
  public var artworkURL: URL?

  public init(
    episodeId: String, title: String, subtitle: String, remainingText: String?,
    position: Double, artworkURL: URL?
  ) {
    self.episodeId = episodeId
    self.title = title
    self.subtitle = subtitle
    self.remainingText = remainingText
    self.position = position
    self.artworkURL = artworkURL
  }
}

/// A story in the "Up next", "Favourites" and "Heard the most" rows.
public struct StoryTile: Sendable, Equatable, Identifiable {
  public var id: String
  public var title: String
  /// "Story 13" (Up next), "Legends, season 1, story 12" (Favourites), "Heard 7 times" (Heard
  /// the most).
  public var detail: String
  public var artworkURL: URL?
}

public struct CollectionTile: Sendable, Equatable, Identifiable {
  public var id: String
  public var title: String
  /// "11 seasons", "1 season".
  public var detail: String
  public var artworkURL: URL?
}

/// What the "Play favourites" button says, when it is shown at all (see
/// `HomeModel.playFavouritesButton`).
public struct PlayFavouritesButton: Sendable, Equatable {
  /// Whether a tap plays the list shuffled (the shuffle toggle is on).
  public var isShuffled: Bool
  /// For VoiceOver: "Play favourites, in order" or "Play favourites, shuffled".
  public var label: String
}

/// What a tap on "Play favourites" did.
public enum PlayFavouritesOutcome: Sendable, Equatable {
  /// The list was handed to the player.
  case started
  /// The button isn't shown (no favourites), so nothing was done.
  case hidden
  /// Nobody is selected: nothing was started; the app asks who's listening, as for a story.
  case needsListeners
  /// A run was started a moment ago, or is still starting: this tap is the second of a double tap.
  case ignored
}

/// What the "Start bedtime" button on Home says (see `HomeModel.startBedtimeButton`).
public struct StartBedtimeButton: Sendable, Equatable {
  /// False with nobody selected: the button is shown but cannot be tapped.
  public var isEnabled: Bool
  /// How many stories a tap sets the sleep timer to.
  public var stories: Int
  /// For VoiceOver: "Start bedtime".
  public var label: String
  /// "2 stories": under the label.
  public var detail: String
  /// For VoiceOver: what a tap does, or (disabled) what to do first.
  public var hint: String
}

/// What a tap on "Start bedtime" did.
public enum StartBedtimeOutcome: Sendable, Equatable {
  /// The story is playing and the sleep timer is set to the count.
  case started
  /// Nobody is selected: nothing was started; the app asks who's listening, as for a story.
  case needsListeners
  /// The catalog has no story to play.
  case nothingToPlay
  /// The story did not start (offline and not downloaded, a failed load, or the tap was
  /// superseded). The player has said why, and the sleep timer is untouched.
  case notStarted
  /// A run was started a moment ago, or is still starting: this tap is the second of a double tap.
  case ignored
}

/// Home tab. Values are loaded by `refresh()` (they need store reads); the greeting is
/// computed from the injected clock.
///
/// "Current listeners" are `ListenerSelection.selectedIds` (greeting, Heard the most). The
/// continue card comes from `PlaybackEngine.continueTarget()`, which uses the engine's own
/// listeners, so the app must keep the engine's listeners in step with the selection
/// (`engine.changeListeners`).
@MainActor @Observable public final class HomeModel {
  public static let maxUpNext = 6
  public static let maxHeardMost = 6
  /// How many Favourites tiles Home shows before "See all".
  public static let maxFavouritesShown = 6
  /// Where the shuffle choice for "Play favourites" is kept (per device, in `UserDefaults`).
  public static let shuffleFavouritesKey = "mwp.favourites.shuffle"
  /// A second tap on "Play favourites" this soon after the first is the same double tap.
  static let doubleTapWindow: TimeInterval = 1
  /// Where the number of stories "Start bedtime" sets is kept (per device, in `UserDefaults`).
  public static let bedtimeStoriesKey = "mwp.bedtime.stories"
  /// The counts the Bedtime sheet offers.
  public static let bedtimeStoryRange = 1...5
  public static let defaultBedtimeStories = 2
  /// Where the "After bedtime" Spotify link is kept (per device, in `UserDefaults`, as
  /// `SpotifyLink.stored`). Not secret, but never logged.
  public static let bedtimeLinkKey = "mwp.bedtime.afterLink"

  public private(set) var continueCard: ContinueCard?
  public private(set) var upNext: [StoryTile] = []
  /// "Season 1" when every Up next tile is in that season; nil when they span seasons.
  public private(set) var upNextCaption: String?
  public private(set) var collections: [CollectionTile] = []
  public private(set) var heardMost: [StoryTile] = []
  /// The shuffle toggle next to "Play favourites": off (in order) until the person turns it on,
  /// and kept on this device. Change it with `setShuffleFavourites(_:)`.
  public private(set) var shuffleFavourites: Bool
  /// How many stories "Start bedtime" plays before stopping: 2 until the person changes it in the
  /// Bedtime sheet, then kept on this device (never synced). Change it with
  /// `setBedtimeStories(_:)`.
  public private(set) var bedtimeStories: Int
  /// The Spotify album or playlist a grown-up saved to play after bedtime (see
  /// `setBedtimeLink(_:)`); nil when none. Kept on this device only.
  public private(set) var bedtimeLink: SpotifyLink?

  @ObservationIgnored private let catalog: CatalogStore
  @ObservationIgnored private let engine: PlaybackEngine
  @ObservationIgnored private let store: any FamilyStore
  @ObservationIgnored private let profiles: ProfileService
  @ObservationIgnored private let favouritesService: FavouritesService
  @ObservationIgnored private let selection: ListenerSelection
  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored private let calendar: Calendar
  @ObservationIgnored private let clock: any WallClock
  /// When "Play favourites" last started a run, and whether one is still starting.
  @ObservationIgnored private var favouritesStartedAt: Date?
  @ObservationIgnored private var isStartingFavourites = false
  /// The same, for "Start bedtime".
  @ObservationIgnored private var bedtimeStartedAt: Date?
  @ObservationIgnored private var isStartingBedtime = false

  public init(
    catalog: CatalogStore, engine: PlaybackEngine, store: any FamilyStore,
    profiles: ProfileService, favourites: FavouritesService, selection: ListenerSelection,
    defaults: UserDefaults, calendar: Calendar = .current,
    clock: any WallClock = SystemClock()
  ) {
    self.catalog = catalog
    self.engine = engine
    self.store = store
    self.profiles = profiles
    self.favouritesService = favourites
    self.selection = selection
    self.defaults = defaults
    shuffleFavourites = defaults.bool(forKey: Self.shuffleFavouritesKey)
    let stored = defaults.object(forKey: Self.bedtimeStoriesKey) as? Int
    bedtimeStories =
      stored.flatMap { Self.bedtimeStoryRange.contains($0) ? $0 : nil }
      ?? Self.defaultBedtimeStories
    bedtimeLink = defaults.string(forKey: Self.bedtimeLinkKey).flatMap(SpotifyLink.parse)
    self.calendar = calendar
    self.clock = clock
  }

  // MARK: Greeting

  /// "Good morning" 05:00-11:59, "Good afternoon" 12:00-16:59, "Good evening" 17:00-04:59.
  public var greetingPrefix: String {
    switch calendar.component(.hour, from: clock.now()) {
    case 5..<12: "Good morning"
    case 12..<17: "Good afternoon"
    default: "Good evening"
    }
  }

  /// "Ivy and Theo"; empty when nobody is selected.
  public var listenerNames: String { StoryText.joinedNames(currentProfiles.map(\.name)) }

  /// "Good evening, Ivy and Theo"; just the prefix when nobody is selected.
  public var greeting: String {
    let names = listenerNames
    return names.isEmpty ? greetingPrefix : "\(greetingPrefix), \(names)"
  }

  /// The selected profiles, for the avatar stack.
  public var currentProfiles: [Profile] {
    let byId = Dictionary(
      profiles.profiles.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    return selection.selectedIds.compactMap { byId[$0] }
  }

  // MARK: Favourites

  /// Every story a selected listener has hearted, once each, in library order. A heart on a
  /// story that has left the catalog is skipped. Read live from `FavouritesService` (not loaded
  /// by `refresh()`), so a heart set on Now Playing, a sync, or a change of listeners shows at
  /// once. Empty when nobody is selected.
  public var favourites: [StoryTile] {
    guard let index = catalog.index else { return [] }
    return favouriteEpisodes(index).map { episode in
      let season = index.season(episode.seasonId)
      let collection = season.flatMap { index.collection($0.collectionId) }
      let detail =
        if let season, let collection {
          StoryText.storyLine(collection: collection, season: season.number, story: episode.number)
        } else {
          "Story \(episode.number)"
        }
      return StoryTile(
        id: episode.id, title: episode.title, detail: detail,
        artworkURL: catalog.artworkURL(Self.artworkPath(episode, season, collection)))
    }
  }

  /// The favourites row's stories (see `favourites`), as catalog episodes.
  private func favouriteEpisodes(_ index: CatalogIndex) -> [Episode] {
    var ids = Set<String>()
    for id in selection.selectedIds {
      for episode in favouritesService.favourites(for: id, in: index) { ids.insert(episode.id) }
    }
    return index.inLibraryOrder(ids)
  }

  // MARK: Play favourites

  /// The "Play favourites" button on the Favourites row and "See all"; nil when it isn't shown:
  /// no favourites (which includes nobody selected, as for the row itself).
  public var playFavouritesButton: PlayFavouritesButton? {
    guard let index = catalog.index, !favouriteEpisodes(index).isEmpty else { return nil }
    return PlayFavouritesButton(
      isShuffled: shuffleFavourites,
      label: shuffleFavourites ? "Play favourites, shuffled" : "Play favourites, in order")
  }

  public func setShuffleFavourites(_ on: Bool) {
    shuffleFavourites = on
    defaults.set(on, forKey: Self.shuffleFavouritesKey)
  }

  /// Hands `start` the favourites in library order, whether to shuffle them, and who is
  /// listening: the engine shuffles once, when the run starts (`PlaybackEngine.play(list:)`), so
  /// the order holds for the run, and stops after the last story with no repeat. The app's
  /// `start` is `AppAudio.play(list:shuffled:listeners:)`.
  ///
  /// A tap is ignored while the last one is still starting and for a moment after it starts, so
  /// a double tap starts one run.
  @discardableResult
  public func playFavourites(
    using start: @MainActor (_ ids: [String], _ shuffled: Bool, _ listeners: [String]) async -> Void
  ) async -> PlayFavouritesOutcome {
    guard let index = catalog.index else { return .hidden }
    // Nobody selected is checked first: a tap on a button that was showing when the last
    // listener was taken off must say so, not look like there are no favourites.
    let listeners = selection.selectedIds
    guard !listeners.isEmpty else { return .needsListeners }
    let ids = favouriteEpisodes(index).map(\.id)
    guard !ids.isEmpty else { return .hidden }
    let now = clock.now()
    if isStartingFavourites { return .ignored }
    // A clock that was set back makes the interval negative: that is not a double tap.
    if let last = favouritesStartedAt {
      let elapsed = now.timeIntervalSince(last)
      if elapsed >= 0, elapsed < Self.doubleTapWindow { return .ignored }
    }
    favouritesStartedAt = now
    isStartingFavourites = true
    defer { isStartingFavourites = false }
    await start(ids, shuffleFavourites, listeners)
    return .started
  }

  // MARK: Start bedtime

  /// The "Start bedtime" button beside the Continue card; nil when the catalog has no story to
  /// start. With nobody selected it is there but disabled, and its hint says what to do first.
  public var startBedtimeButton: StartBedtimeButton? {
    guard let index = catalog.index, let title = continueCard?.title ?? firstStory(index)?.title
    else { return nil }
    let detail = bedtimeStories == 1 ? "1 story" : "\(bedtimeStories) stories"
    let canStart = !selection.selectedIds.isEmpty
    return StartBedtimeButton(
      isEnabled: canStart, stories: bedtimeStories, label: "Start bedtime", detail: detail,
      hint: canStart
        ? "Plays \(title), then stops after \(detail)." : "Choose who is listening first")
  }

  /// Saves the "After bedtime" link from what a grown-up pasted: a Spotify album or playlist link
  /// or URI (`SpotifyLink.parse`), kept as its plain web link, tracking dropped. Empty text
  /// removes the link. Returns false, changing nothing, when the text is not such a link.
  @discardableResult public func setBedtimeLink(_ text: String) -> Bool {
    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      bedtimeLink = nil
      defaults.removeObject(forKey: Self.bedtimeLinkKey)
      return true
    }
    guard let link = SpotifyLink.parse(text) else { return false }
    bedtimeLink = link
    defaults.set(link.stored, forKey: Self.bedtimeLinkKey)
    return true
  }

  /// Clamped to `bedtimeStoryRange`.
  public func setBedtimeStories(_ n: Int) {
    let clamped = min(max(n, Self.bedtimeStoryRange.lowerBound), Self.bedtimeStoryRange.upperBound)
    bedtimeStories = clamped
    defaults.set(clamped, forKey: Self.bedtimeStoriesKey)
  }

  /// With no history yet: the very first story (first season of the first collection), which the
  /// Continue card invites and Start bedtime plays. Nil with no catalog or no story in it.
  public var firstStoryId: String? { catalog.index.flatMap(firstStory)?.id }

  /// With no history yet: the card that invites the very first story (`firstStoryId`), which
  /// Home shows in place of Continue. Nil with no catalog or no story in it.
  public var firstStoryCard: ContinueCard? {
    guard let index = catalog.index, let episode = firstStory(index),
      let season = index.season(episode.seasonId),
      let collection = index.collection(season.collectionId)
    else { return nil }
    return ContinueCard(
      episodeId: episode.id, title: episode.title,
      subtitle:
        "\(StoryText.shortName(collection)), season \(season.number), story \(episode.number)",
      remainingText: StoryText.shortDuration(episode.durationSec), position: 0,
      artworkURL: catalog.artworkURL(Self.artworkPath(episode, season, collection)))
  }

  private func firstStory(_ index: CatalogIndex) -> Episode? {
    guard let collection = index.collections.first,
      let season = index.seasons(inCollection: collection.id).first
    else { return nil }
    return index.episodes(inSeason: season.id).first
  }

  /// Plays the listeners' Continue story (else the first story of the first collection) with
  /// `play` (true when the start ran), then sets the sleep timer to `bedtimeStories` stories with `setTimer`, so the story
  /// that is playing is story 1. Nothing else: no dimming or locking. `play` is the app's
  /// ordinary play-a-story command, so Cast (a held command, a rejoined speaker, the queue on the
  /// speaker) and the offline message are the engine's own.
  ///
  /// The timer is set only once the story is loaded and nothing failed, so a story that could not
  /// start leaves nothing armed. A run already on is turned off first, so its count never
  /// carries into this one. A tap is ignored while the last one is still starting and for a
  /// moment after it starts, so a double tap starts one run.
  @discardableResult
  public func startBedtime(
    play: @MainActor (_ episodeId: String) async -> Bool,
    setTimer: @MainActor (SleepTimerMode) -> Void
  ) async -> StartBedtimeOutcome {
    guard let index = catalog.index else { return .nothingToPlay }
    // Nobody selected is checked first, as for Play favourites: a stale tap must say so.
    guard !selection.selectedIds.isEmpty else { return .needsListeners }
    let now = clock.now()
    if isStartingBedtime { return .ignored }
    if let last = bedtimeStartedAt {
      let elapsed = now.timeIntervalSince(last)
      if elapsed >= 0, elapsed < Self.doubleTapWindow { return .ignored }
    }
    bedtimeStartedAt = now
    isStartingBedtime = true
    defer { isStartingBedtime = false }
    guard let id = await engine.continueTarget()?.episode.id ?? firstStory(index)?.id else {
      return .nothingToPlay
    }
    let errors = engine.errorCount
    // The story already playing carries on from where it is.
    // `play` says whether the start ran: a start cancelled while held for the Cast session
    // (a pause, or a later play) did not, even when this story is the one still loaded.
    if !(engine.isPlaying && engine.current?.id == id), !(await play(id)) { return .notStarted }
    guard engine.current?.id == id, engine.isLoaded, engine.errorCount == errors else {
      return .notStarted
    }
    if case .stories = engine.sleepTimer.mode { setTimer(.off) }
    setTimer(.stories(bedtimeStories))
    return .started
  }

  // MARK: Loading

  /// Bumped by every `refresh()`; a refresh whose reads finish after a newer one started
  /// drops its (stale) results.
  @ObservationIgnored private var generation = 0

  /// Reloads everything. Overlapping calls are coalesced: only the most recently started
  /// refresh publishes its results.
  public func refresh() async {
    generation += 1
    let token = generation
    guard let index = catalog.index else {
      continueCard = nil
      upNext = []
      upNextCaption = nil
      collections = []
      heardMost = []
      return
    }
    let collectionTiles = index.collections.map { c in
      let n = index.seasons(inCollection: c.id).count
      return CollectionTile(
        id: c.id, title: c.title, detail: n == 1 ? "1 season" : "\(n) seasons",
        artworkURL: catalog.artworkURL(c.artwork))
    }
    let target = await engine.continueTarget()
    let most = await loadHeardMost(index: index)
    guard token == generation else { return }
    collections = collectionTiles
    loadContinue(target, index: index)
    heardMost = most
  }

  private func loadContinue(_ target: (episode: Episode, position: Double)?, index: CatalogIndex) {
    guard let target, let season = index.season(target.episode.seasonId),
      let collection = index.collection(season.collectionId)
    else {
      continueCard = nil
      upNext = []
      upNextCaption = nil
      return
    }
    let episode = target.episode
    continueCard = ContinueCard(
      episodeId: episode.id, title: episode.title,
      subtitle: StoryText.storyLine(
        collection: collection, season: season.number, story: episode.number),
      remainingText: episode.durationSec > 0
        ? StoryText.minutesLeft(episode.durationSec - target.position) : nil,
      position: target.position,
      artworkURL: catalog.artworkURL(Self.artworkPath(episode, season, collection)))

    let (tiles, tileSeasons) = nextTiles(
      after: episode.id, in: index, from: collection, limit: Self.maxUpNext)
    upNext = tiles
    // A caption only when every tile is from one season; a season of another collection than
    // the story's names its collection too ("Tales, season 1").
    if let first = tileSeasons.first, tileSeasons.count == tiles.count,
      tileSeasons.allSatisfy({ $0.id == first.id }),
      let tileCollection = index.collection(first.collectionId)
    {
      upNextCaption =
        tileCollection.id == collection.id
        ? "Season \(first.number)" : "\(tileCollection.title), season \(first.number)"
    } else {
      upNextCaption = nil
    }
  }

  /// The stories after `id` in library order, at most `limit`: they may run on into the next
  /// collection, so each tile takes its artwork from its own season and collection, and one in
  /// another collection than `collection` says which ("Tales, story 1"). Also their seasons.
  func nextTiles(
    after id: String, in index: CatalogIndex, from collection: StoryCollection, limit: Int
  )
    -> (tiles: [StoryTile], seasons: [Season])
  {
    var tiles: [StoryTile] = []
    var seasons: [Season] = []
    var cursor = id
    while tiles.count < limit, let next = index.nextEpisode(after: cursor) {
      let nextSeason = index.season(next.seasonId)
      if let nextSeason { seasons.append(nextSeason) }
      let nextCollection = nextSeason.flatMap { index.collection($0.collectionId) }
      var detail = "Story \(next.number)"
      if let nextCollection, nextCollection.id != collection.id {
        detail = "\(StoryText.shortName(nextCollection)), story \(next.number)"
      }
      tiles.append(
        StoryTile(
          id: next.id, title: next.title, detail: detail,
          artworkURL: catalog.artworkURL(Self.artworkPath(next, nextSeason, nextCollection))))
      cursor = next.id
    }
    return (tiles, seasons)
  }

  /// Top stories by listens summed over the current listeners; ties keep story order;
  /// stories nobody has heard are left out.
  private func loadHeardMost(index: CatalogIndex) async -> [StoryTile] {
    let ids = selection.selectedIds
    guard !ids.isEmpty else { return [] }
    var counted: [(episode: Episode, season: Season, collection: StoryCollection, count: Int)] = []
    for collection in index.collections {
      for season in index.seasons(inCollection: collection.id) {
        for episode in index.episodes(inSeason: season.id) {
          var total = 0
          for id in ids { total += await FamilyReads.listenCount(store, id, episode.id) }
          if total > 0 { counted.append((episode, season, collection, total)) }
        }
      }
    }
    // Stable by construction: `sorted` isn't guaranteed stable, so rank by story order.
    let ranked = counted.enumerated().sorted {
      ($1.element.count, $0.offset) < ($0.element.count, $1.offset)
    }
    return ranked.prefix(Self.maxHeardMost).map { _, e in
      StoryTile(
        id: e.episode.id, title: e.episode.title, detail: StoryText.heard(e.count),
        artworkURL: catalog.artworkURL(Self.artworkPath(e.episode, e.season, e.collection)))
    }
  }

  static func artworkPath(_ e: Episode, _ s: Season?, _ c: StoryCollection?) -> String? {
    [e.artwork, s?.artwork, c?.artwork].compactMap { $0 }.first { !$0.isEmpty }
  }
}

/// Store reads that treat a failure as "nothing saved", like the engine does.
enum FamilyReads {
  static func listenCount(_ store: any FamilyStore, _ profile: String, _ episode: String) async
    -> Int
  {
    (try? await store.listenCount(profileId: profile, episodeId: episode)) ?? 0
  }

  static func position(_ store: any FamilyStore, _ profile: String, _ episode: String) async
    -> Double?
  {
    (try? await store.progress(profileId: profile, episodeId: episode))?.positionSec
  }
}
