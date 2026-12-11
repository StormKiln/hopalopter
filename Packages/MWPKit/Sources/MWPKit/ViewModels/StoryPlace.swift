import Foundation
import MWPCore

/// Where a story lives in the library (its collection and season) and the words for a link
/// back to it: Now Playing's "Legends of Magic Woods · Season 3 · Story 10 ›", the mini
/// player's menu. Pure: the app turns it into a navigation (the collection, on this season,
/// scrolled to this story).
public struct StoryPlace: Sendable, Equatable {
  public let episodeId: String
  public let seasonId: String
  public let collectionId: String
  /// The collection's title, as its own screen shows it.
  public let collectionTitle: String
  /// The season's title, else "Season 3": as the season chips and CarPlay show it.
  public let seasonName: String
  public let storyNumber: Int
  /// A collection with a single season has nothing to pick between, so its links name only
  /// the collection.
  public let hasSeveralSeasons: Bool
  /// False when the story's own title already carries a number ("Q&A #12"): not said twice.
  public let showsStoryNumber: Bool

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
    storyNumber = episode.number
    hasSeveralSeasons = index.seasons(inCollection: collection.id).count > 1
    showsStoryNumber = episode.title.range(of: #"#\s*\d"#, options: .regularExpression) == nil
  }

  /// "Legends of Magic Woods · Season 3 · Story 10"; "Tales · Story 1" for a collection with
  /// one season. The story's part is left out when its title already has a number.
  public var linkText: String {
    var parts = [collectionTitle]
    if hasSeveralSeasons { parts.append(seasonName) }
    if showsStoryNumber { parts.append("Story \(storyNumber)") }
    return parts.joined(separator: " \u{00B7} ")
  }

  /// "Go to Season 3 of Legends of Magic Woods, story 10 playing"; "Go to Tales, story 1
  /// playing" for a collection with one season.
  public var linkAccessibilityLabel: String {
    let target = hasSeveralSeasons ? "\(seasonName) of \(collectionTitle)" : collectionTitle
    return "Go to \(target)" + (showsStoryNumber ? ", story \(storyNumber) playing" : ", playing")
  }

  /// The mini player's menu item: "Go to Season", or "Go to Collection" when there is one season.
  public var menuTitle: String { hasSeveralSeasons ? "Go to Season" : "Go to Collection" }
}
