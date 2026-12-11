import Foundation
import MWPCore
import Observation

public struct ListenerAvatar: Sendable, Equatable, Identifiable {
  public var id: String
  public var name: String
  public var symbol: String
  public var colorHex: String
}

/// Derived values for the Now Playing screen and the mini player. Everything is computed
/// from the engine, so it follows playback through Observation.
@MainActor @Observable public final class NowPlayingModel {
  @ObservationIgnored private let engine: PlaybackEngine
  @ObservationIgnored private let catalog: CatalogStore
  @ObservationIgnored private let profiles: ProfileService

  public init(engine: PlaybackEngine, catalog: CatalogStore, profiles: ProfileService) {
    self.engine = engine
    self.catalog = catalog
    self.profiles = profiles
  }

  public var hasStory: Bool { engine.current != nil }
  public var isPlaying: Bool { engine.isPlaying }
  public var episodeId: String? { engine.current?.id }
  public var title: String { engine.current?.title ?? "" }

  /// "Legends of Magic Woods, season 1, story 12" (the collection's full title).
  public var subtitle: String {
    guard let episode = engine.current, let index = catalog.index,
      let season = index.season(episode.seasonId),
      let collection = index.collection(season.collectionId)
    else { return "" }
    return "\(collection.title), \(StoryText.place(season: season.number, story: episode.number))"
  }

  /// Where the current story lives, for the link back to its season. Nil with nothing loaded.
  public var place: StoryPlace? {
    guard let id = engine.current?.id, let index = catalog.index else { return nil }
    return StoryPlace(episodeId: id, in: index)
  }

  /// The current story's description as a list shows it (tidied), nil when it has none. Built
  /// once per story: Now Playing re-reads the model with every tick of the clock.
  public var storyDescription: StoryDescription? {
    guard let episode = engine.current else { return nil }
    if let cached = descriptionCache, cached.id == episode.id,
      cached.source == episode.description
    {
      return cached.description
    }
    let built = StoryDescription(episode.description)
    descriptionCache = (episode.id, episode.description, built)
    return built
  }
  @ObservationIgnored private var descriptionCache:
    (id: String, source: String?, description: StoryDescription?)?

  /// Episode art, else its season's, else the collection's.
  public var artworkURL: URL? {
    guard let episode = engine.current, let index = catalog.index else { return nil }
    let season = index.season(episode.seasonId)
    let collection = season.flatMap { index.collection($0.collectionId) }
    let path = [episode.artwork, season?.artwork, collection?.artwork]
      .compactMap { $0 }.first { !$0.isEmpty }
    return catalog.artworkURL(path)
  }

  /// Current listeners in the engine's order; ids without a profile are skipped.
  public var listeners: [ListenerAvatar] {
    let byId = Dictionary(
      profiles.profiles.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    return engine.listeners.compactMap { id in
      byId[id].map {
        ListenerAvatar(
          id: $0.id, name: $0.name, symbol: $0.avatar.symbol, colorHex: $0.avatar.colorHex)
      }
    }
  }

  public var listenerNames: String { StoryText.joinedNames(listeners.map(\.name)) }

  private var duration: Double { engine.current?.durationSec ?? 0 }
  private var position: Double { min(max(0, engine.position), duration > 0 ? duration : .infinity) }

  /// "5:41"
  public var elapsed: String { StoryText.clock(position) }
  /// "−9:12"
  public var remaining: String { StoryText.remainingClock(max(0, duration - position)) }
  /// 0...1; 0 while the length is unknown.
  public var progress: Double { duration > 0 ? min(1, position / duration) : 0 }

  /// "1×", "1.25×". Always "1×" while casting: the speaker plays at normal speed.
  public var rateLabel: String { StoryText.rate(engine.effectiveRate) }
  /// Speed can be changed only while the story plays on this device.
  public var canChangeRate: Bool { engine.activePlayerKind == .local }
  /// Why the speed control is disabled (VoiceOver hint); nil while it works.
  public var rateUnavailableHint: String? {
    canChangeRate ? nil : "Speed isn't available on speakers"
  }

  /// "Sleep" when off, "End of story", "15 min", "2 stories", or "Story 1 of 2" once the run
  /// has started.
  public var sleepLabel: String {
    switch engine.sleepTimer.mode {
    case .off: "Sleep"
    case .endOfStory: "End of story"
    case .minutes(let m): "\(m) min"
    case .stories(let n):
      engine.sleepTimer.storiesStarted > 0
        ? "Story \(min(engine.sleepTimer.storiesStarted, n)) of \(n)"
        : (n == 1 ? "1 story" : "\(n) stories")
    }
  }
  public var sleepIsActive: Bool { engine.sleepTimer.mode != .off }
}
