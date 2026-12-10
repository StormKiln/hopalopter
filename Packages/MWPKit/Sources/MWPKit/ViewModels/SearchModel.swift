import Foundation
import MWPCore
import Observation

/// One search result: a story with where it lives and (once loaded) the current listeners'
/// place in it.
public struct SearchRow: Sendable, Equatable, Identifiable {
  /// The episode id: what `play` takes.
  public var id: String
  public var title: String
  /// "Legends · Season 1 · Story 12": the collection's `subtitle` (else its title).
  public var place: String
  /// "17 min"
  public var durationText: String
  public var artworkURL: URL?
  public var accentHex: String?
  /// 0...1 as on a season row; 0 until the places have loaded.
  public var progress: Double
  /// "9 min left" while in progress; otherwise nil.
  public var remainingText: String?
  /// One entry per current listener, in selection order; empty until loaded.
  public var dots: [ListenDots]
  public var isNowPlaying: Bool
}

/// Search over the whole library: the query, and the matching stories as list rows.
///
/// Matching is `StorySearch`, in memory, on every keystroke. Saved places and listen counts
/// need store reads, so they are loaded per row (`loadPlace(for:)`, from the row as it appears)
/// and kept until the next load, so rows never wait on them and only visible rows pay.
@MainActor @Observable public final class SearchModel {
  /// What the search field holds.
  public var query = ""

  @ObservationIgnored private let catalog: CatalogStore
  @ObservationIgnored private let engine: PlaybackEngine
  @ObservationIgnored private let store: any FamilyStore
  @ObservationIgnored private let profiles: ProfileService
  @ObservationIgnored private let selection: ListenerSelection
  /// Built for one catalog version, rebuilt when that changes.
  @ObservationIgnored private var searcher: (version: Int?, search: StorySearch)?
  /// Loaded places by episode id. Observed, so a row updates when its place arrives.
  private var places: [String: StoryProgress] = [:]

  public init(
    catalog: CatalogStore, engine: PlaybackEngine, store: any FamilyStore,
    profiles: ProfileService, selection: ListenerSelection
  ) {
    self.catalog = catalog
    self.engine = engine
    self.store = store
    self.profiles = profiles
    self.selection = selection
  }

  /// True when the query has something to search for: the normal screen shows otherwise.
  public var isSearching: Bool { !StorySearch.normalize(query).isEmpty }

  /// The matching stories, best first; empty when not searching.
  public var rows: [SearchRow] {
    guard isSearching, let index = catalog.index else { return [] }
    return search(index).results(for: query).map { hit in
      let place = places[hit.episode.id]
      return SearchRow(
        id: hit.episode.id, title: hit.episode.title,
        place: StoryText.libraryPlace(
          collection: hit.collection, season: hit.season.number, story: hit.episode.number),
        durationText: StoryText.shortDuration(hit.episode.durationSec),
        artworkURL: catalog.artworkURL(
          HomeModel.artworkPath(hit.episode, hit.season, hit.collection)),
        accentHex: hit.collection.accentColor,
        progress: place?.progress ?? 0, remainingText: place?.remainingText,
        dots: place?.dots ?? [], isNowPlaying: engine.current?.id == hit.episode.id)
    }
  }

  /// Reads one story's saved place and listen counts for the current listeners. Always reads
  /// fresh: call again when listening or the listeners change.
  public func loadPlace(for episodeId: String) async {
    guard let episode = catalog.index?.episode(episodeId) else { return }
    let byId = Dictionary(profiles.profiles.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    let listeners = selection.selectedIds.compactMap { byId[$0] }
    let place = await StoryProgress.load(episode, listeners: listeners, store: store)
    places[episodeId] = place
  }

  private func search(_ index: CatalogIndex) -> StorySearch {
    if let searcher, searcher.version == catalog.catalogVersion { return searcher.search }
    let built = StorySearch(index)
    searcher = (catalog.catalogVersion, built)
    return built
  }
}
