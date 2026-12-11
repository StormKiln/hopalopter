import Foundation
import MWPCore

/// Where a story lives in the library (its collection and season) and the words for a link
/// back to it: Now Playing's "Legends of Magic Woods · Season 3 ›", the mini player's menu.
/// Pure: the app turns it into a route (the collection, with this season and story).
public struct StoryPlace: Sendable, Equatable {
  public let episodeId: String
  public let seasonId: String
  public let collectionId: String
  /// The collection's title, as its own screen shows it.
  public let collectionTitle: String
  /// The season's title, else "Season 3": as the season chips and CarPlay show it.
  public let seasonName: String
  /// A collection with a single season has nothing to pick between, so its links name only
  /// the collection.
  public let hasSeveralSeasons: Bool

  /// Nil when the story, its season or its collection isn't in the catalog.
  public init?(episodeId: String, in index: CatalogIndex) {
    guard let episode = index.episode(episodeId), let season = index.season(episode.seasonId),
      let collection = index.collection(season.collectionId)
    else { return nil }
    self.episodeId = episode.id
    seasonId = season.id
    collectionId = collection.id
    collectionTitle = collection.title
    seasonName = StoryText.seasonName(season)
    hasSeveralSeasons = index.seasons(inCollection: collection.id).count > 1
  }

  /// "Legends of Magic Woods · Season 3"; "Tales" for a collection with one season.
  public var linkText: String {
    hasSeveralSeasons ? "\(collectionTitle) \u{00B7} \(seasonName)" : collectionTitle
  }

  /// "Go to Season 3 of Legends of Magic Woods"; "Go to Tales" for a collection with one season.
  public var linkAccessibilityLabel: String {
    hasSeveralSeasons ? "Go to \(seasonName) of \(collectionTitle)" : "Go to \(collectionTitle)"
  }

  /// The mini player's menu item: "Go to Season", or "Go to Collection" when there is one season.
  public var menuTitle: String { hasSeveralSeasons ? "Go to Season" : "Go to Collection" }
}
