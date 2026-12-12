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

/// What the "Play favourites" button shows and says, when it is shown at all.
public struct PlayFavouritesButton: Sendable, Equatable {
  /// What a tap with nobody selected says: the same words as playing a story with nobody selected
  /// (`PlaybackEngine.noListenersMessage`; a test keeps the two equal).
  public static let needsListenersMessage = "Tap who's listening first."

  /// Whether a tap plays the list shuffled (the shuffle toggle is on).
  public var isShuffled: Bool
  /// False when nobody is selected: there is no one to play it for.
  public var isEnabled: Bool
  /// For VoiceOver: "Play favourites, in order" or "Play favourites, shuffled".
  public var label: String
  /// Why it is disabled; nil while it is enabled.
  public var hint: String?
}

/// What a tap on "Play favourites" did.
public enum PlayFavouritesOutcome: Sendable, Equatable {
  /// The list was handed to the player.
  case started
  /// The button isn't shown (no favourites, or a Cast session), so nothing was done.
  case hidden
  /// Nobody is selected: nothing was started; the app asks who's listening, as for a story.
  case needsListeners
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

  public private(set) var continueCard: ContinueCard?
  public private(set) var upNext: [StoryTile] = []
  /// "Season 1" when every Up next tile is in that season; nil when they span seasons.
  public private(set) var upNextCaption: String?
  public private(set) var collections: [CollectionTile] = []
  public private(set) var heardMost: [StoryTile] = []
  /// The shuffle toggle next to "Play favourites": off (in order) until the person turns it on,
  /// and kept on this device. Change it with `setShuffleFavourites(_:)`.
  public private(set) var shuffleFavourites: Bool
  /// Whether a Cast session exists (the app wires it to `CastSessionModel.state`). The favourites
  /// list can't yet be followed on a speaker after a relaunch (#59), so the button is hidden then.
  @ObservationIgnored public var isCasting: @MainActor () -> Bool = { false }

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

  public init(
    catalog: CatalogStore, engine: PlaybackEngine, store: any FamilyStore,
    profiles: ProfileService, favourites: FavouritesService, selection: ListenerSelection,
    defaults: UserDefaults = .standard, calendar: Calendar = .current,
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
  /// no favourites (which includes nobody selected), or a Cast session.
  public var playFavouritesButton: PlayFavouritesButton? {
    guard !isCasting(), let index = catalog.index, !favouriteEpisodes(index).isEmpty else {
      return nil
    }
    let enabled = !selection.selectedIds.isEmpty
    return PlayFavouritesButton(
      isShuffled: shuffleFavourites, isEnabled: enabled,
      label: shuffleFavourites ? "Play favourites, shuffled" : "Play favourites, in order",
      hint: enabled ? nil : PlayFavouritesButton.needsListenersMessage)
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
    guard !isCasting(), let index = catalog.index else { return .hidden }
    // Nobody selected is checked first: a tap on a button that was showing when the last
    // listener was taken off must say so, not look like there are no favourites.
    let listeners = selection.selectedIds
    guard !listeners.isEmpty else { return .needsListeners }
    let ids = favouriteEpisodes(index).map(\.id)
    guard !ids.isEmpty else { return .hidden }
    let now = clock.now()
    if isStartingFavourites { return .ignored }
    if let last = favouritesStartedAt, now.timeIntervalSince(last) < Self.doubleTapWindow {
      return .ignored
    }
    favouritesStartedAt = now
    isStartingFavourites = true
    defer { isStartingFavourites = false }
    await start(ids, shuffleFavourites, listeners)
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

    // The stories after this one in library order: they may run on into the next collection,
    // so each tile takes its artwork from its own season and collection.
    var tiles: [StoryTile] = []
    var tileSeasons: [Season] = []
    var cursor = episode.id
    while tiles.count < Self.maxUpNext, let next = index.nextEpisode(after: cursor) {
      let nextSeason = index.season(next.seasonId)
      if let nextSeason { tileSeasons.append(nextSeason) }
      let nextCollection = nextSeason.flatMap { index.collection($0.collectionId) }
      // A story in another collection says which ("Tales, story 1").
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
