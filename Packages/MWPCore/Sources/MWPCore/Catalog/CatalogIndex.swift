import Foundation

/// Read-only lookup and navigation over a decoded `Catalog`.
public struct CatalogIndex: Sendable {
  private let episodesByID: [String: Episode]
  private let seasonsByID: [String: Season]
  private let collectionsByID: [String: StoryCollection]
  private let episodesBySeason: [String: [Episode]]
  private let seasonsByCollection: [String: [Season]]
  /// Episode ids in library play order (see `nextEpisode`), and each id's position in it.
  private let playOrder: [String]
  private let playOrderIndex: [String: Int]

  public init(_ catalog: Catalog) {
    episodesByID = Dictionary(catalog.episodes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    seasonsByID = Dictionary(catalog.seasons.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    collectionsByID = Dictionary(
      catalog.collections.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    episodesBySeason = Dictionary(grouping: episodesByID.values, by: \.seasonId)
      .mapValues { $0.sorted { ($0.order, $0.number, $0.id) < ($1.order, $1.number, $1.id) } }
    seasonsByCollection = Dictionary(grouping: seasonsByID.values, by: \.collectionId)
      .mapValues { $0.sorted { ($0.order, $0.number, $0.id) < ($1.order, $1.number, $1.id) } }
    // Every playable story, collection by collection, season by season. Episodes whose season
    // or collection is missing are left out (they have no place in the order).
    var order: [String] = []
    let byOrder = collectionsByID.values.sorted { ($0.order, $0.id) < ($1.order, $1.id) }
    for collection in byOrder {
      for season in seasonsByCollection[collection.id] ?? [] {
        order += (episodesBySeason[season.id] ?? []).map(\.id)
      }
    }
    playOrder = order
    playOrderIndex = Dictionary(
      order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
  }

  /// All collections, sorted by `order`.
  public var collections: [StoryCollection] {
    collectionsByID.values.sorted { ($0.order, $0.id) < ($1.order, $1.id) }
  }

  /// The catalog lists no stories at all (an empty or failed load, not a real library).
  public var hasNoEpisodes: Bool { episodesByID.isEmpty }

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

  /// The first story in library order: the first story of the first collection that has any;
  /// nil for a library with no stories.
  public var firstEpisode: Episode? { playOrder.first.flatMap { episodesByID[$0] } }

  /// The next story in library order: the next episode in the same season, else the first
  /// episode of the next non-empty season, else the first episode of the next collection
  /// (by `order`); nil after the library's last story.
  public func nextEpisode(after id: String) -> Episode? {
    guard let i = playOrderIndex[id], i + 1 < playOrder.count else { return nil }
    return episodesByID[playOrder[i + 1]]
  }

  /// The known episodes among `ids` in library order (the order `nextEpisode` walks), each
  /// once. Unknown ids, and episodes with no place in the library, are left out.
  public func inLibraryOrder(_ ids: some Sequence<String>) -> [Episode] {
    let known = Set(ids).compactMap { id in playOrderIndex[id].map { (index: $0, id: id) } }
    return known.sorted { $0.index < $1.index }.compactMap { episodesByID[$0.id] }
  }

  /// The previous story in library order (the mirror of `nextEpisode`); nil before the first.
  public func previousEpisode(before id: String) -> Episode? {
    guard let i = playOrderIndex[id], i > 0 else { return nil }
    return episodesByID[playOrder[i - 1]]
  }
}
