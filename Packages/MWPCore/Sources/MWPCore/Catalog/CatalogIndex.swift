import Foundation

/// Read-only lookup and navigation over a decoded `Catalog`.
public struct CatalogIndex: Sendable {
  private let episodesByID: [String: Episode]
  private let seasonsByID: [String: Season]
  private let collectionsByID: [String: StoryCollection]
  private let episodesBySeason: [String: [Episode]]
  private let seasonsByCollection: [String: [Season]]

  public init(_ catalog: Catalog) {
    episodesByID = Dictionary(catalog.episodes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    seasonsByID = Dictionary(catalog.seasons.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    collectionsByID = Dictionary(
      catalog.collections.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    episodesBySeason = Dictionary(grouping: episodesByID.values, by: \.seasonId)
      .mapValues { $0.sorted { ($0.order, $0.number, $0.id) < ($1.order, $1.number, $1.id) } }
    seasonsByCollection = Dictionary(grouping: seasonsByID.values, by: \.collectionId)
      .mapValues { $0.sorted { ($0.order, $0.number, $0.id) < ($1.order, $1.number, $1.id) } }
  }

  /// All collections, sorted by `order`.
  public var collections: [StoryCollection] {
    collectionsByID.values.sorted { ($0.order, $0.id) < ($1.order, $1.id) }
  }

  public func episode(_ id: String) -> Episode? { episodesByID[id] }
  public func season(_ id: String) -> Season? { seasonsByID[id] }
  public func collection(_ id: String) -> StoryCollection? { collectionsByID[id] }

  public func collection(forEpisode id: String) -> StoryCollection? {
    guard let ep = episode(id), let season = season(ep.seasonId) else { return nil }
    return collection(season.collectionId)
  }

  /// Episodes of a season, sorted by `order`.
  public func episodes(inSeason id: String) -> [Episode] { episodesBySeason[id] ?? [] }

  /// Seasons of a collection, sorted by `order`.
  public func seasons(inCollection id: String) -> [Season] { seasonsByCollection[id] ?? [] }

  /// The next episode in the same season, else the first episode of the next
  /// non-empty season in the same collection; nil at the collection's end.
  public func nextEpisode(after id: String) -> Episode? {
    guard let ep = episode(id), let season = season(ep.seasonId),
      collection(season.collectionId) != nil
    else { return nil }
    let siblings = episodes(inSeason: season.id)
    if let i = siblings.firstIndex(where: { $0.id == id }), i + 1 < siblings.count {
      return siblings[i + 1]
    }
    let seasons = seasons(inCollection: season.collectionId)
    guard let s = seasons.firstIndex(where: { $0.id == season.id }) else { return nil }
    for later in seasons[(s + 1)...] {
      if let first = episodes(inSeason: later.id).first { return first }
    }
    return nil
  }

  /// The previous episode in the same season, else the last episode of the nearest earlier
  /// non-empty season in the same collection; nil at the collection's start.
  public func previousEpisode(before id: String) -> Episode? {
    guard let ep = episode(id), let season = season(ep.seasonId),
      collection(season.collectionId) != nil
    else { return nil }
    let siblings = episodes(inSeason: season.id)
    if let i = siblings.firstIndex(where: { $0.id == id }), i > 0 { return siblings[i - 1] }
    let seasons = seasons(inCollection: season.collectionId)
    guard let s = seasons.firstIndex(where: { $0.id == season.id }) else { return nil }
    for earlier in seasons[..<s].reversed() {
      if let last = episodes(inSeason: earlier.id).last { return last }
    }
    return nil
  }
}
