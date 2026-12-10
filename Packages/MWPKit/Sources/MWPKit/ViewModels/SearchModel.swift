import Foundation
import MWPCore
import Observation

/// One search result: a story with where it lives and (once loaded) the current listeners'
/// place in it.
public struct SearchRow: Sendable, Equatable, Identifiable {
  /// The episode id: what `play` takes.
  public var id: String
  public var title: String
  /// The story's description, nil when it has none. For a story found only through it, the
  /// matched word is shown and marked.
  public var description: StoryDescription?
  /// "Legends · Season 1 · Story 12": the collection's `subtitle` (else its title).
  public var place: String
  /// "Legends, season 1, story 12": the same place as VoiceOver should say it.
  public var spokenPlace: String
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
  /// What the search field holds. Typing (or clearing) it makes it the child's own again: only
  /// what `setVoiceQuery` last wrote counts as a spoken query.
  public var query = "" {
    didSet {
      if query != voiceText {
        isVoiceQuery = false
        voiceAlternatives = []
      }
    }
  }
  /// Other readings of the speech behind a spoken query, best first (what the recogniser would
  /// have said otherwise): searched when the words as heard name no story.
  public private(set) var voiceAlternatives: [String] = []
  /// The query was spoken, not typed: the screen shows big covers a child who can't read can
  /// pick from.
  public private(set) var isVoiceQuery = false
  @ObservationIgnored private var voiceText: String?

  @ObservationIgnored private let catalog: CatalogStore
  @ObservationIgnored private let engine: PlaybackEngine
  @ObservationIgnored private let store: any FamilyStore
  @ObservationIgnored private let profiles: ProfileService
  @ObservationIgnored private let selection: ListenerSelection
  /// The search over one catalog version and the last query's results on it, so reading
  /// `rows` again (a place arrived, the engine moved on) doesn't search again.
  @ObservationIgnored private var memo: Memo?
  private struct Memo {
    var version: Int?
    var search: StorySearch
    var query: String?
    var results: [StorySearchResult] = []
    /// The words the results were found with: the query, or what was left of a spoken one
    /// without its filler.
    var usedQuery = ""
    /// Each result's description, built once per query: finding and marking the matches in a
    /// long description costs milliseconds, and `rows` is read again with every place that loads.
    var descriptions: [String: StoryDescription] = [:]
  }
  /// How many times a result's description was built: once per result per query.
  @ObservationIgnored private(set) var descriptionBuilds = 0

  /// A story's place for the listeners it was read for.
  private struct LoadedPlace {
    var listeners: [String]
    var place: StoryProgress
  }
  /// Loaded places by episode id. Observed, so a row updates when its place arrives.
  private var places: [String: LoadedPlace] = [:]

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

  /// Puts what voice search heard into the field.
  public func setVoiceQuery(_ text: String) {
    voiceText = text
    voiceAlternatives = []
    query = text
    isVoiceQuery = true
  }

  /// The recogniser's other readings of what `setVoiceQuery` last wrote. Ignored when the field
  /// has been changed since (it is typed then).
  public func setVoiceAlternatives(_ readings: [String]) {
    guard isVoiceQuery else { return }
    voiceAlternatives = readings
  }

  /// A typed query is searched as typed; a spoken one is `StorySearch.spokenResults`: as said
  /// first, then the recogniser's other readings and the sounds-like fallback when that names no
  /// story.
  private func search(_ search: StorySearch) -> (results: [StorySearchResult], usedQuery: String) {
    guard isVoiceQuery else { return (search.results(for: query), query) }
    let spoken = search.spokenResults(for: query, alternatives: voiceAlternatives)
    return (spoken.results, spoken.usedQuery)
  }

  /// True when the query has something to search for: the normal screen shows otherwise.
  public var isSearching: Bool { !StorySearch.normalize(query).isEmpty }

  /// The matching stories, best first; empty when not searching. A story's place shows only
  /// while it was read for the current listeners.
  public var rows: [SearchRow] {
    guard isSearching, let index = catalog.index else { return [] }
    let listeners = selection.selectedIds
    let found = results(index)
    let descriptions = memo?.descriptions ?? [:]
    return found.map { hit in
      let place = places[hit.episode.id].flatMap { $0.listeners == listeners ? $0.place : nil }
      return SearchRow(
        id: hit.episode.id, title: hit.episode.title,
        description: descriptions[hit.episode.id],
        place: StoryText.libraryPlace(
          collection: hit.collection, season: hit.season.number, story: hit.episode.number),
        spokenPlace: StoryText.storyLine(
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
  /// fresh: call again when listening or the listeners change. A read that was cancelled (the
  /// row went away) is dropped.
  public func loadPlace(for episodeId: String) async {
    guard let episode = catalog.index?.episode(episodeId) else { return }
    let byId = Dictionary(profiles.profiles.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    let ids = selection.selectedIds
    let place = await StoryProgress.load(
      episode, listeners: ids.compactMap { byId[$0] }, store: store)
    guard !Task.isCancelled else { return }
    places[episodeId] = LoadedPlace(listeners: ids, place: place)
  }

  private func results(_ index: CatalogIndex) -> [StorySearchResult] {
    var memo =
      self.memo.flatMap { $0.version == catalog.catalogVersion ? $0 : nil }
      ?? Memo(version: catalog.catalogVersion, search: StorySearch(index))
    let key =
      (isVoiceQuery ? "voice:" : "typed:") + query
      + (isVoiceQuery ? "\u{1F}" + voiceAlternatives.joined(separator: "\u{1F}") : "")
    if memo.query != key {
      (memo.results, memo.usedQuery) = search(memo.search)
      memo.descriptions = Dictionary(
        memo.results.compactMap { hit in
          StoryDescription(hit.episode.description, match: hit.match, query: memo.usedQuery)
            .map { (hit.episode.id, $0) }
        }, uniquingKeysWith: { first, _ in first })
      descriptionBuilds += memo.results.count
      memo.query = key
    }
    self.memo = memo
    return memo.results
  }
}
