import Foundation
import MWPCore
import Observation

/// How much a CarPlay list may hold: `CPListTemplate.maximumItemCount` (items across all
/// sections) and `maximumSectionCount`, read at runtime from the connected car.
public struct CarPlayLimits: Sendable, Equatable {
  public var maxItems: Int
  public var maxSections: Int

  public init(maxItems: Int, maxSections: Int) {
    self.maxItems = maxItems
    self.maxSections = maxSections
  }

  /// No car connected yet (and tests): nothing is cut.
  public static let unlimited = CarPlayLimits(maxItems: .max, maxSections: .max)
}

/// One row: a story, a season or a collection.
public struct CarPlayItem: Sendable, Equatable, Identifiable {
  public enum Kind: Sendable, Hashable { case story, season, collection }

  public var id: String
  public var title: String
  /// "Legends, season 1, story 12", "2 seasons", "24 stories, 10 heard",
  /// "Story 12, 15 min. Heard by Ivy".
  public var detail: String?
  public var artworkURL: URL?
  /// The story (or, for a season, the story being played) is loaded and playing (the list shows
  /// the playing indicator).
  public var isPlaying: Bool
  public var kind: Kind

  public init(
    id: String, title: String, detail: String?, artworkURL: URL?, isPlaying: Bool = false,
    kind: Kind = .story
  ) {
    self.id = id
    self.title = title
    self.detail = detail
    self.artworkURL = artworkURL
    self.isPlaying = isPlaying
    self.kind = kind
  }

  /// What a template row carries to find this item again (`CPListItem.userInfo`).
  public var ref: CarPlayRowRef { CarPlayRowRef(kind: kind, id: id) }
}

/// Identifies a row (a story, season or collection) so the app can ask whether it is playing.
public struct CarPlayRowRef: Sendable, Hashable {
  public var kind: CarPlayItem.Kind
  public var id: String
}

/// One list of a collection's drill-down: Stories → collection → seasons → stories. A
/// collection with a single season skips the seasons list.
public enum CarPlayLevel: Sendable, Hashable {
  /// The seasons of a collection (collection id).
  case seasons(collectionId: String)
  /// The stories of one season (season id).
  case stories(seasonId: String)
}

public struct CarPlaySection: Sendable, Equatable {
  public var header: String?
  public var items: [CarPlayItem]

  public init(header: String?, items: [CarPlayItem]) {
    self.header = header
    self.items = items
  }
}

/// A row in the Listeners tab.
public struct CarPlayListenerRow: Sendable, Equatable, Identifiable {
  public var id: String
  public var name: String
  public var symbol: String
  public var colorHex: String
  public var isSelected: Bool
}

/// What a list shows when it has nothing in it.
public struct CarPlayEmptyState: Sendable, Equatable {
  public var title: String
  public var subtitle: String
}

public enum CarPlayTab: Int, Sendable, CaseIterable {
  case `continue`, stories, listeners
}

/// What tapping a story does.
public enum CarPlayStoryAction: Sendable, Equatable {
  /// Start it for the selected listeners.
  case play
  /// It is the loaded story, paused: carry on.
  case resume
  /// It is already playing: just show Now Playing.
  case showNowPlaying
  /// Nobody is selected: never play for nobody, open the Listeners tab instead.
  case showListeners
}

/// The data behind the CarPlay templates: Continue (the continue story and up next), Stories
/// (collections, then a collection's seasons, then a season's stories) and Listeners. SDK-free;
/// the app turns it into `CPListTemplate`s and re-reads it when it changes (the drill-down
/// lists are async, as they read the store; the rest is computed from observable models, so
/// `withObservationTracking` follows it).
///
/// Continue and the collection list come from `HomeModel` (refreshed by the app as usual);
/// the playing state is read live from the engine.
@MainActor @Observable public final class CarPlayModel {
  /// The connected car's list limits; every list is cut to them.
  public var limits: CarPlayLimits

  @ObservationIgnored private let home: HomeModel
  @ObservationIgnored private let who: WhoListeningModel
  @ObservationIgnored private let catalog: CatalogStore
  @ObservationIgnored private let engine: PlaybackEngine
  @ObservationIgnored private let store: any FamilyStore

  public init(
    home: HomeModel, who: WhoListeningModel, catalog: CatalogStore, engine: PlaybackEngine,
    store: any FamilyStore, limits: CarPlayLimits = .unlimited
  ) {
    self.home = home
    self.who = who
    self.catalog = catalog
    self.engine = engine
    self.store = store
    self.limits = limits
  }

  public static let continueEmpty = CarPlayEmptyState(
    title: "Nothing to continue yet", subtitle: "Pick a story in Stories.")
  public static let storiesEmpty = CarPlayEmptyState(
    title: "No stories yet", subtitle: "Stories appear here once they're on the phone.")
  public static let listenersEmpty = CarPlayEmptyState(
    title: "No listeners yet", subtitle: "Add who's listening on the phone.")

  // MARK: Playing state

  /// The story is the loaded one and playing.
  public func isPlaying(_ episodeId: String) -> Bool {
    engine.isPlaying && engine.isLoaded && engine.current?.id == episodeId
  }

  // MARK: Continue

  /// "Continue" (the story to step back into) then "Up next", capped.
  public var continueSections: [CarPlaySection] {
    guard let card = home.continueCard else { return [] }
    let story = CarPlayItem(
      id: card.episodeId, title: card.title, detail: card.subtitle,
      artworkURL: card.artworkURL, isPlaying: isPlaying(card.episodeId))
    let index = catalog.index
    let upNext = home.upNext.map { tile in
      CarPlayItem(
        id: tile.id, title: tile.title,
        detail: index.flatMap { Self.storyLine(tile.id, index: $0) } ?? tile.detail,
        artworkURL: tile.artworkURL, isPlaying: isPlaying(tile.id))
    }
    return Self.capped(
      [
        CarPlaySection(header: "Continue", items: [story]),
        CarPlaySection(header: "Up next", items: upNext),
      ], to: limits)
  }

  /// "Legends, season 2, story 1".
  private static func storyLine(_ episodeId: String, index: CatalogIndex) -> String? {
    guard let episode = index.episode(episodeId), let season = index.season(episode.seasonId),
      let collection = index.collection(season.collectionId)
    else { return nil }
    return StoryText.storyLine(
      collection: collection, season: season.number, story: episode.number)
  }

  // MARK: Stories

  /// The collections, "2 seasons" each, capped.
  public var collectionSections: [CarPlaySection] {
    let items = home.collections.map {
      CarPlayItem(
        id: $0.id, title: $0.title, detail: $0.detail, artworkURL: $0.artworkURL,
        kind: .collection)
    }
    return Self.capped([CarPlaySection(header: nil, items: items)], to: limits)
  }

  public func collectionTitle(_ id: String) -> String {
    catalog.index?.collection(id)?.title ?? ""
  }

  /// The deepest template stack an audio app may build, root included (the tab bar is the
  /// root): CarPlay Developer Guide, 5 for audio apps. Stories → collection → seasons → stories
  /// is root + 2 (Now Playing is pushed from the root after the lists are popped, so it is
  /// root + 1). The app checks this before pushing and degrades to replacing the top list.
  public static let maxTemplateDepth = 5

  /// Whether another template may be pushed onto a stack that is `depth` templates deep.
  public static func canPush(onStackOfDepth depth: Int) -> Bool { depth < maxTemplateDepth }

  /// The list tapping a collection opens: its seasons, or straight to the stories when it has
  /// just one season. Nil when the collection isn't in the catalog or has no seasons.
  public func firstLevel(forCollection collectionId: String) -> CarPlayLevel? {
    guard let index = catalog.index else { return nil }
    let seasons = index.seasons(inCollection: collectionId)
    switch seasons.count {
    case 0: return nil
    case 1: return .stories(seasonId: seasons[0].id)
    default: return .seasons(collectionId: collectionId)
    }
  }

  /// The lists of the loaded story's season, top first (what the Now Playing album/artist
  /// button opens): the collection's seasons, then the season's stories with the story marked
  /// as playing; just the stories for a collection with one season. Nil with nothing loaded or
  /// when the story isn't in the catalog.
  public var levelsForCurrentStory: [CarPlayLevel]? {
    guard let episode = engine.current, let index = catalog.index,
      let season = index.season(episode.seasonId)
    else { return nil }
    let stories = CarPlayLevel.stories(seasonId: season.id)
    guard index.seasons(inCollection: season.collectionId).count > 1 else { return [stories] }
    return [.seasons(collectionId: season.collectionId), stories]
  }

  /// The collection a level belongs to.
  public func collectionId(of level: CarPlayLevel) -> String? {
    switch level {
    case .seasons(let id): return id
    case .stories(let seasonId): return catalog.index?.season(seasonId)?.collectionId
    }
  }

  /// A list's title: the collection's for its seasons (and for the stories of a collection with
  /// one season), else the season's.
  public func title(for level: CarPlayLevel) -> String {
    guard let index = catalog.index else { return "" }
    switch level {
    case .seasons(let id): return collectionTitle(id)
    case .stories(let seasonId):
      guard let season = index.season(seasonId) else { return "" }
      if index.seasons(inCollection: season.collectionId).count == 1 {
        return collectionTitle(season.collectionId)
      }
      return Self.seasonTitle(season)
    }
  }

  /// The rows of a drill-down list, capped to the car's limits.
  public func sections(for level: CarPlayLevel) async -> [CarPlaySection] {
    switch level {
    case .seasons(let id): return await seasonSections(collectionId: id)
    case .stories(let id): return await storySections(seasonId: id)
    }
  }

  /// One collection's seasons: "Season 3", "24 stories, 10 heard" (heard by every selected
  /// listener), the season's artwork, and the playing indicator when the loaded story is in it.
  public func seasonSections(collectionId: String) async -> [CarPlaySection] {
    guard let index = catalog.index else { return [] }
    let collection = index.collection(collectionId)
    var items: [CarPlayItem] = []
    // Only the rows that fit are read from the store.
    for season in index.seasons(inCollection: collectionId).prefix(max(0, limits.maxItems)) {
      let episodes = index.episodes(inSeason: season.id)
      let heard = await heardByAll(episodes.map(\.id))
      items.append(
        CarPlayItem(
          id: season.id, title: Self.seasonTitle(season),
          detail: Self.seasonDetail(stories: episodes.count, heard: heard),
          artworkURL: catalog.artworkURL(
            [season.artwork, collection?.artwork].compactMap { $0 }.first { !$0.isEmpty }),
          isPlaying: isPlayingSeason(season.id), kind: .season))
    }
    return Self.capped([CarPlaySection(header: nil, items: items)], to: limits)
  }

  /// One season's stories: "Story 12, 15 min. Heard by Ivy" (which of the selected listeners
  /// have heard it). When the season doesn't fit the car's limit, the list starts at the continue
  /// story (if it's in this season), so where the family is in the story stays reachable;
  /// otherwise at the first story.
  public func storySections(seasonId: String) async -> [CarPlaySection] {
    guard let index = catalog.index, let season = index.season(seasonId) else { return [] }
    let collection = index.collection(season.collectionId)
    let episodes = index.episodes(inSeason: seasonId)
    var start = 0
    if episodes.count > limits.maxItems, let target = await engine.continueTarget(),
      let i = episodes.firstIndex(where: { $0.id == target.episode.id })
    {
      start = i
    }
    let items = episodes[start...].prefix(max(0, limits.maxItems)).map { e in
      CarPlayItem(
        id: e.id, title: e.title,
        detail: "Story \(e.number), \(StoryText.shortDuration(e.durationSec))",
        artworkURL: catalog.artworkURL(HomeModel.artworkPath(e, season, collection)))
    }
    var sections = Self.capped([CarPlaySection(header: nil, items: Array(items))], to: limits)
    let listeners = who.selectedProfiles
    for s in sections.indices {
      for i in sections[s].items.indices {
        let id = sections[s].items[i].id
        var heard: [String] = []
        for p in listeners {
          if await FamilyReads.listenCount(store, p.id, id) > 0 { heard.append(p.name) }
        }
        if !heard.isEmpty, let detail = sections[s].items[i].detail {
          sections[s].items[i].detail = "\(detail). Heard by \(StoryText.joinedNames(heard))"
        }
        sections[s].items[i].isPlaying = isPlaying(id)
      }
    }
    return sections
  }

  /// A season's name: its title, else "Season 3".
  static func seasonTitle(_ season: Season) -> String { StoryText.seasonName(season) }

  /// "1 story", "24 stories", "24 stories, 10 heard", "24 stories, all heard".
  static func seasonDetail(stories: Int, heard: Int?) -> String {
    let count = stories == 1 ? "1 story" : "\(stories) stories"
    guard let heard, heard > 0 else { return count }
    return heard >= stories ? "\(count), all heard" : "\(count), \(heard) heard"
  }

  /// How many of the stories every selected listener has heard; nil when nobody is selected.
  private func heardByAll(_ episodeIds: [String]) async -> Int? {
    let listeners = who.selectedProfiles
    guard !listeners.isEmpty else { return nil }
    var heard = 0
    for id in episodeIds {
      var all = true
      for p in listeners where await FamilyReads.listenCount(store, p.id, id) == 0 {
        all = false
        break
      }
      if all { heard += 1 }
    }
    return heard
  }

  /// The loaded story is playing and is one of this season's.
  public func isPlayingSeason(_ seasonId: String) -> Bool {
    engine.isPlaying && engine.isLoaded && engine.current?.seasonId == seasonId
  }

  /// Whether a row shows the playing indicator now (read live from the engine).
  public func isPlaying(_ ref: CarPlayRowRef) -> Bool {
    switch ref.kind {
    case .story: return isPlaying(ref.id)
    case .season: return isPlayingSeason(ref.id)
    case .collection: return false
    }
  }

  // MARK: Listeners

  /// Everyone (not deleted), with who is selected, capped.
  public var listenerRows: [CarPlayListenerRow] {
    who.profiles.prefix(max(0, limits.maxItems)).map { p in
      CarPlayListenerRow(
        id: p.id, name: p.name, symbol: p.avatar.symbol, colorHex: p.avatar.colorHex,
        isSelected: who.isSelected(p.id))
    }
  }

  /// "Listen with Ivy and Theo"; "Tap who's listening" when nobody is selected.
  public var listenersFooter: String { who.buttonTitle }

  // MARK: Decisions

  /// The tab to show on connect: Listeners when nobody is selected, else Continue.
  public var initialTab: CarPlayTab { who.canListen ? .continue : .listeners }

  /// What tapping the story does now.
  public func action(forStory episodeId: String) -> CarPlayStoryAction {
    Self.actionForStoryTap(
      selectionEmpty: !who.canListen,
      isCurrent: engine.isLoaded && engine.current?.id == episodeId,
      isPlaying: engine.isPlaying)
  }

  /// Nobody selected always opens Listeners (never play for nobody). Otherwise the loaded
  /// story carries on (or just shows Now Playing when already playing); any other starts.
  public static func actionForStoryTap(
    selectionEmpty: Bool, isCurrent: Bool = false, isPlaying: Bool = false
  ) -> CarPlayStoryAction {
    if selectionEmpty { return .showListeners }
    guard isCurrent else { return .play }
    return isPlaying ? .showNowPlaying : .resume
  }

  // MARK: Limits

  /// Keeps sections in order up to `maxSections` and items up to `maxItems` in total; drops
  /// sections left empty.
  static func capped(_ sections: [CarPlaySection], to limits: CarPlayLimits) -> [CarPlaySection] {
    var left = max(0, limits.maxItems)
    var result: [CarPlaySection] = []
    for section in sections where !section.items.isEmpty {
      guard result.count < limits.maxSections, left > 0 else { break }
      let items = Array(section.items.prefix(left))
      left -= items.count
      result.append(CarPlaySection(header: section.header, items: items))
    }
    return result
  }
}
