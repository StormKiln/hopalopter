import AppIntents
import MWPCore
import MWPKit

/// Phrases that work with no setup, beside "play <story> on Magic Woods" (`SiriPlayMediaHandler`):
/// "Play a story in Magic Woods" carries on, "Play <story> in Magic Woods" plays that one. Both
/// are `AudioPlaybackIntent`s (Siri keeps quiet around playing audio) that run in the app and play
/// through `SiriPlayback`, so nobody selected plays nothing here too.
struct MagicWoodsShortcuts: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(
      intent: ContinueStoryIntent(),
      phrases: [
        "Play a story in \(.applicationName)", "Play a story on \(.applicationName)",
        "Resume \(.applicationName)", "Carry on with \(.applicationName)",
      ],
      shortTitle: "Play a story", systemImageName: "play.circle")
    AppShortcut(
      intent: PlayStoryIntent(),
      phrases: [
        "Play \(\.$story) in \(.applicationName)", "Play \(\.$story) on \(.applicationName)",
      ],
      shortTitle: "Play", systemImageName: "book")
  }
}

struct ContinueStoryIntent: AudioPlaybackIntent {
  static let title: LocalizedStringResource = "Play a story"
  static let description = IntentDescription(
    "Carries on with the story that was playing, or the next one to listen to.")

  @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
    try await StoryPlayback.run(.continueListening)
  }
}

struct PlayStoryIntent: AudioPlaybackIntent {
  static let title: LocalizedStringResource = "Play a story by name"
  static let description = IntentDescription("Plays the story for whoever is listening.")
  static var parameterSummary: some ParameterSummary { Summary("Play \(\.$story)") }

  @Parameter(title: "Story") var story: StoryEntity

  init() {}
  init(story: StoryEntity) { self.story = story }

  @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
    try await StoryPlayback.run(.story(episodeId: story.id, title: story.title, reason: .title))
  }
}

struct StoryEntity: AppEntity {
  static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Story")
  static let defaultQuery = StoryQuery()

  let id: String
  let title: String
  var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)") }
}

/// Stories by name, matched the way a spoken request is (`StorySearch.spokenResults`).
struct StoryQuery: EntityStringQuery {
  @MainActor func entities(for identifiers: [String]) async throws -> [StoryEntity] {
    guard let index = await StoryPlayback.index() else { return [] }
    return identifiers.compactMap { id in
      index.episode(id).map { StoryEntity(id: $0.id, title: $0.title) }
    }
  }

  @MainActor func entities(matching string: String) async throws -> [StoryEntity] {
    guard let index = await StoryPlayback.index() else { return [] }
    return StorySearch(index).spokenResults(for: string).results.prefix(8).map {
      StoryEntity(id: $0.episode.id, title: $0.episode.title)
    }
  }

  @MainActor func suggestedEntities() async throws -> [StoryEntity] {
    guard let index = await StoryPlayback.index() else { return [] }
    return index.collections.flatMap { index.seasons(inCollection: $0.id) }
      .flatMap { index.episodes(inSeason: $0.id) }
      .map { StoryEntity(id: $0.id, title: $0.title) }
  }
}

/// What Siri says when a story can't be played: the thrown error's words are spoken.
struct StoryPlaybackError: Error, CustomLocalizedStringResourceConvertible {
  let localizedStringResource: LocalizedStringResource
}

@MainActor enum StoryPlayback {
  static func container() async -> AppContainer? {
    guard let container = AppDelegate.shared?.host.container, await container.readyForVoice()
    else { return nil }
    return container
  }

  static func index() async -> CatalogIndex? { await container()?.catalog.index }

  static func run(_ plan: PlayMediaPlan) async throws -> some IntentResult & ProvidesDialog {
    guard let container = await container() else {
      throw StoryPlaybackError(localizedStringResource: "Magic Woods isn't ready yet.")
    }
    switch await SiriPlayback(container: container).perform(plan) {
    case .playing(let title):
      return .result(
        dialog: IntentDialog(stringLiteral: title.map { "Playing \($0)" } ?? "Playing"))
    case .nobodySelected:
      throw StoryPlaybackError(
        localizedStringResource: "Choose who's listening in Magic Woods first.")
    case .nothingToPlay:
      throw StoryPlaybackError(localizedStringResource: "There's no story left to carry on with.")
    case .notFound, .unavailable:
      throw StoryPlaybackError(localizedStringResource: "Magic Woods couldn't play that.")
    }
  }
}
