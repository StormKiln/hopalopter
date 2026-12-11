import Foundation
import MWPCore

/// The rows of CarPlay's search (the keyboard template, used when the car is parked): a typed
/// query run through `StorySearch`, cut to what the car's lists may hold. SDK-free; the app turns
/// the rows into `CPListItem`s.
public struct CarPlaySearch: Sendable {
  private let search: StorySearch

  public init(_ index: CatalogIndex) {
    search = StorySearch(index)
  }

  /// Stories matching `query`, best first, at most `limit`. `artworkURL` gives each row's cover.
  public func rows(
    for query: String, limit: Int,
    artworkURL: (Episode, Season, StoryCollection) -> URL? = { _, _, _ in nil }
  ) -> [CarPlayItem] {
    guard limit > 0 else { return [] }
    return search.results(for: query).prefix(limit).map { found in
      CarPlayItem(
        id: found.episode.id, title: found.episode.title,
        detail: StoryText.storyLine(
          collection: found.collection, season: found.season.number, story: found.episode.number),
        artworkURL: artworkURL(found.episode, found.season, found.collection))
    }
  }
}
