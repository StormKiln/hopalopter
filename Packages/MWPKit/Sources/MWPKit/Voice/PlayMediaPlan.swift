import Foundation
import MWPCore

/// What someone asked Siri to play ("Hey Siri, play Whisker on the Lam on Magic Woods"), reduced
/// to what matters here. SDK-free: the app builds it from an `INPlayMediaIntent`.
public struct PlayRequest: Sendable, Equatable {
  /// `mediaSearch.mediaName`: the words after "play", the app's name already taken off.
  public var mediaName: String?
  /// Other readings of the speech, best first, when the system offers any.
  public var alternatives: [String]
  /// `mediaSearch.reference` is "this" or "my": the story already playing, or the family's.
  public var refersToCurrent: Bool
  /// `mediaSearch.mediaIdentifier` or the identifier of a media item Siri carried from an earlier
  /// phase (`PlayMediaPlan.identifier`).
  public var mediaIdentifier: String?

  public init(
    mediaName: String? = nil, alternatives: [String] = [], refersToCurrent: Bool = false,
    mediaIdentifier: String? = nil
  ) {
    self.mediaName = mediaName
    self.alternatives = alternatives
    self.refersToCurrent = refersToCurrent
    self.mediaIdentifier = mediaIdentifier
  }
}

/// How a spoken name was matched, and the story it found, if any.
public struct SpokenStoryResolver: Sendable {
  /// Why a story was (or wasn't) chosen.
  public enum Reason: Sendable, Equatable {
    /// A title starts with the words, or has every one of them.
    case title
    /// The words are a few letters from a whole title ("whisker on the lamb").
    case closeTitle
    /// Every word matches a title word exactly or by a near miss of its spelling.
    case spelling
    /// Only a description says the words ("jerome", "to rome").
    case description
    /// No story matches.
    case nothingFound
    /// There was nothing to search for: no letters or digits.
    case emptyQuery
  }

  public struct Answer: Sendable, Equatable {
    /// The best match, nil when `reason` is `.nothingFound` or `.emptyQuery`.
    public var episode: Episode?
    public var reason: Reason
    /// The words the story was found with (what was heard, or what was left of it, or another
    /// reading): empty when nothing was found.
    public var usedQuery: String
  }

  private let index: CatalogIndex
  private let search: StorySearch
  private let appNames: Set<String>

  /// - Parameter appNames: what the app is called aloud. "Play Magic Woods" names no story.
  public init(_ index: CatalogIndex, appNames: [String] = [Brand.displayName]) {
    self.index = index
    search = StorySearch(index)
    self.appNames = Set(appNames.map { StorySearch.normalize($0) })
  }

  /// The best story for what was heard: `StorySearch.spokenResults` (filler words, close titles,
  /// the recogniser's other readings, names run together), first result.
  public func resolve(_ heard: String, alternatives: [String] = []) -> Answer {
    guard !StorySearch.normalize(heard).isEmpty else {
      return Answer(episode: nil, reason: .emptyQuery, usedQuery: "")
    }
    let found = search.spokenResults(for: heard, alternatives: alternatives)
    guard let top = found.results.first else {
      return Answer(episode: nil, reason: .nothingFound, usedQuery: "")
    }
    let reason: Reason
    switch top.match {
    case .titlePrefix, .titleWord, .titleSubstring: reason = .title
    case .closeTitle: reason = .closeTitle
    case .spelling: reason = .spelling
    case .description: reason = .description
    }
    return Answer(episode: top.episode, reason: reason, usedQuery: found.usedQuery)
  }

  /// What to do for a request: a story by identifier or name, carrying on, the next or previous
  /// story, or nothing found.
  public func plan(for request: PlayRequest) -> PlayMediaPlan {
    if let id = request.mediaIdentifier, let plan = PlayMediaPlan(identifier: id, index: index) {
      return plan
    }
    let name = request.mediaName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let bare = StorySearch.normalize(StorySearch.withoutFiller(name))
    if request.refersToCurrent || bare.isEmpty || appNames.contains(bare) {
      return .continueListening
    }
    switch bare {
    case "next": return .next
    case "previous": return .previous
    default: break
    }
    let answer = resolve(name, alternatives: request.alternatives)
    guard let episode = answer.episode else { return .notFound(heard: name) }
    return .story(episodeId: episode.id, title: episode.title, reason: answer.reason)
  }
}

/// The decision a request comes to, carried between Siri's phases as `identifier`.
public enum PlayMediaPlan: Sendable, Equatable {
  case story(episodeId: String, title: String, reason: SpokenStoryResolver.Reason)
  /// "Play Magic Woods", "resume" (no name): the loaded story, else the story to step back into.
  case continueListening
  case next
  case previous
  case notFound(heard: String)

  static let continueIdentifier = "mwp:continue"
  static let nextIdentifier = "mwp:next"
  static let previousIdentifier = "mwp:previous"

  /// What identifies the plan in Siri's media item: the episode id, or a fixed word.
  /// Empty for `.notFound`.
  public var identifier: String {
    switch self {
    case .story(let id, _, _): id
    case .continueListening: Self.continueIdentifier
    case .next: Self.nextIdentifier
    case .previous: Self.previousIdentifier
    case .notFound: ""
    }
  }

  /// The plan an identifier stands for; nil when it is neither a fixed word nor an episode of
  /// `index`.
  public init?(identifier: String, index: CatalogIndex) {
    switch identifier {
    case Self.continueIdentifier: self = .continueListening
    case Self.nextIdentifier: self = .next
    case Self.previousIdentifier: self = .previous
    default:
      guard let episode = index.episode(identifier) else { return nil }
      self = .story(episodeId: episode.id, title: episode.title, reason: .title)
    }
  }
}

/// What the app does for a plan, given who is listening and what is loaded: the same rule as a
/// tap in CarPlay (`CarPlayModel.actionForStoryTap`): nobody selected never plays.
public enum PlayMediaAction: Sendable, Equatable {
  /// Nobody is selected: ask who is listening, play nothing.
  case askWhoIsListening
  case start(episodeId: String)
  /// The story is loaded and paused: carry on.
  case resumeLoaded
  /// The story is already playing: nothing to do.
  case alreadyPlaying
  /// Nothing loaded: start the story to step back into (`PlaybackEngine.continueTarget`).
  case startContinueStory
  case next
  case previous
  case storyNotFound

  public static func decide(
    _ plan: PlayMediaPlan, selectionEmpty: Bool, loadedEpisodeId: String?, isPlaying: Bool
  ) -> PlayMediaAction {
    if selectionEmpty { return .askWhoIsListening }
    let loaded = loadedEpisodeId != nil
    switch plan {
    case .notFound:
      return .storyNotFound
    case .story(let id, _, _):
      guard loadedEpisodeId == id else { return .start(episodeId: id) }
      return isPlaying ? .alreadyPlaying : .resumeLoaded
    case .continueListening:
      guard loaded else { return .startContinueStory }
      return isPlaying ? .alreadyPlaying : .resumeLoaded
    case .next:
      return loaded ? .next : .startContinueStory
    case .previous:
      return loaded ? .previous : .startContinueStory
    }
  }
}
