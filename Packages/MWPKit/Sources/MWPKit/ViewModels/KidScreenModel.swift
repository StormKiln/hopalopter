import Foundation
import MWPCore
import Observation

/// What the kid screen shows: the child's Continue story (else the first story of the first
/// collection) as big art, and the next few stories as tiles. It reads `HomeModel`, whose
/// Continue story follows the engine's listeners, which in kid mode are the one child. Nothing
/// here changes anything: the screen plays through the app's ordinary commands.
@MainActor @Observable public final class KidScreenModel {
  /// How many tiles follow the big story.
  public static let maxNext = 4
  /// What an empty library says, for the grown-up who picks the phone up.
  public static let emptyMessage = "Ask a grown-up to add stories"

  @ObservationIgnored private let home: HomeModel
  @ObservationIgnored private let catalog: CatalogStore

  public init(home: HomeModel, catalog: CatalogStore) {
    self.home = home
    self.catalog = catalog
  }

  /// The big story: the child's Continue story, else the very first story. Nil with an empty
  /// library.
  public var story: ContinueCard? { home.continueCard ?? home.firstStoryCard }

  /// The stories after `story` in library order, at most `maxNext`.
  public var next: [StoryTile] {
    guard let story else { return [] }
    if home.continueCard != nil { return Array(home.upNext.prefix(Self.maxNext)) }
    guard let index = catalog.index, let collection = index.collection(forEpisode: story.episodeId)
    else { return [] }
    return home.nextTiles(after: story.episodeId, in: index, from: collection, limit: Self.maxNext)
      .tiles
  }

  public var isEmpty: Bool { story == nil }

  /// For VoiceOver: "Play The Lantern Path" or "Pause The Lantern Path".
  public static func playLabel(title: String, isPlaying: Bool) -> String {
    "\(isPlaying ? "Pause" : "Play") \(title)"
  }

  /// For VoiceOver: "Play The Quiet Pond".
  public static func tileLabel(title: String) -> String { "Play \(title)" }
}
