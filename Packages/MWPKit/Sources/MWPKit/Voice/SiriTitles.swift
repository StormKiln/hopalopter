import Foundation
import MWPCore

/// The story titles Siri is told (as vocabulary, and as the names "Play <story> in Magic Woods"
/// understands), and whether they changed since it was last told.
public struct SiriTitles: Sendable {
  private var last: Int?

  public init() {}

  /// Every title once, in library order.
  public static func titles(in index: CatalogIndex) -> [String] {
    var seen = Set<String>()
    var titles: [String] = []
    for collection in index.collections {
      for season in index.seasons(inCollection: collection.id) {
        for episode in index.episodes(inSeason: season.id) where seen.insert(episode.title).inserted
        {
          titles.append(episode.title)
        }
      }
    }
    return titles
  }

  /// True the first time and whenever `titles` differ from the last call's: Siri then needs
  /// telling. (Per run of the app: Siri forgets nothing, but a new run starts over.)
  public mutating func needsUpdate(for titles: [String]) -> Bool {
    let digest = titles.hashValue
    defer { last = digest }
    return last != digest
  }
}
