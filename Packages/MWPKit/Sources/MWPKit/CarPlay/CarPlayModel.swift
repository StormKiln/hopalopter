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

/// One row: a story or a collection.
public struct CarPlayItem: Sendable, Equatable, Identifiable {
  public var id: String
  public var title: String
  /// "Legends, season 1, story 12", "2 seasons", "Story 12, 15 min. Heard by Ivy".
  public var detail: String?
  public var artworkURL: URL?
  /// The story is loaded and playing (the list shows the playing indicator).
  public var isPlaying: Bool

  public init(
    id: String, title: String, detail: String?, artworkURL: URL?, isPlaying: Bool = false
  ) {
    self.id = id
    self.title = title
    self.detail = detail
    self.artworkURL = artworkURL
    self.isPlaying = isPlaying
  }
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
/// (collections, then one collection's seasons) and Listeners. SDK-free; the app turns it into
/// `CPListTemplate`s and re-reads it when it changes (everything but `storySections` is
/// computed from observable models, so `withObservationTracking` follows it).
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
      CarPlayItem(id: $0.id, title: $0.title, detail: $0.detail, artworkURL: $0.artworkURL)
    }
    return Self.capped([CarPlaySection(header: nil, items: items)], to: limits)
  }

  public func collectionTitle(_ id: String) -> String {
    catalog.index?.collection(id)?.title ?? ""
  }

  /// One collection's stories, a section per season: "Story 12, 15 min. Heard by Ivy" (which of
  /// the selected listeners have heard it). When the whole collection doesn't fit the car's
  /// limits, the list starts at the continue story's season (if it's in this collection), so
  /// where the family is in the story stays reachable; otherwise at the first season.
  public func storySections(collectionId: String) async -> [CarPlaySection] {
    guard let index = catalog.index else { return [] }
    let limits = limits
    let seasons = index.seasons(inCollection: collectionId)
    let collection = index.collection(collectionId)
    let all = seasons.map { season in
      CarPlaySection(
        header: season.title,
        items: index.episodes(inSeason: season.id).map { e in
          CarPlayItem(
            id: e.id, title: e.title,
            detail: "Story \(e.number), \(StoryText.shortDuration(e.durationSec))",
            artworkURL: catalog.artworkURL(HomeModel.artworkPath(e, season, collection)))
        })
    }
    var start = 0
    let fits =
      all.count <= limits.maxSections && all.reduce(0, { $0 + $1.items.count }) <= limits.maxItems
    if !fits, let target = await engine.continueTarget(),
      let i = seasons.firstIndex(where: { $0.id == target.episode.seasonId })
    {
      start = i
    }
    var sections = Self.capped(Array(all[start...]), to: limits)
    // Only the rows shown are read from the store.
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
