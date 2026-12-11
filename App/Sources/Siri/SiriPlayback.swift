import AppIntents
import Intents
import MWPCore
import MWPKit

extension PlayRequest {
  /// What Siri asked for, from the intent (and the media item an earlier phase resolved to).
  init(_ intent: INPlayMediaIntent) {
    let search = intent.mediaSearch
    self.init(
      mediaName: search?.mediaName,
      refersToCurrent: search.map { $0.reference != .unknown } ?? false,
      mediaIdentifier: intent.mediaItems?.first?.identifier ?? search?.mediaIdentifier)
  }
}

/// Plays what Siri asked for. The decisions are `SpokenStoryResolver` and `PlayMediaAction`
/// (MWPKit, tested); this only does them with the app's engine, listeners and CarPlay screens.
@MainActor struct SiriPlayback {
  let container: AppContainer

  enum Outcome: Equatable {
    case playing(title: String?)
    /// Nobody is selected: nothing plays, the screens ask who is listening.
    case nobodySelected
    case notFound
    /// Nothing to carry on with (the family has finished the library).
    case nothingToPlay
    /// The library isn't loaded, pairing is running, or the story wouldn't load.
    case unavailable
  }

  /// The plan for an intent. Nil when the library isn't loaded.
  func plan(for intent: INPlayMediaIntent) async -> PlayMediaPlan? {
    guard await container.readyForVoice(), let index = container.catalog.index else { return nil }
    return SpokenStoryResolver(index).plan(for: PlayRequest(intent))
  }

  /// Applies the same rule as a tap in CarPlay: nobody selected never plays.
  func perform(_ plan: PlayMediaPlan) async -> Outcome {
    guard await container.readyForVoice(), !container.isPairing else { return .unavailable }
    let engine = container.engine
    let action = PlayMediaAction.decide(
      plan, selectionEmpty: !container.who.canListen,
      loadedEpisodeId: engine.isLoaded ? engine.current?.id : nil, isPlaying: engine.isPlaying)
    switch action {
    case .askWhoIsListening:
      container.needsWhoListening = true
      await container.carPlayActions?.showListeners()
      return .nobodySelected
    case .storyNotFound:
      return .notFound
    case .start(let id):
      await container.play(id)
    case .resumeLoaded:
      await container.audio.resume()
    case .alreadyPlaying:
      break
    case .startContinueStory:
      guard let target = await engine.continueTarget() else { return .nothingToPlay }
      await container.play(target.episode.id)
    case .next:
      await container.audio.next()
    case .previous:
      await container.audio.previous()
    }
    guard engine.isLoaded else { return .unavailable }
    await container.carPlayActions?.showNowPlaying()
    return .playing(title: engine.current?.title)
  }

  /// What stops Siri playing at all, nil when nothing does: nobody selected (which also opens the
  /// screens that ask who is listening), pairing, a library that is not loaded.
  func blocker() async -> Outcome? {
    guard await container.readyForVoice() else { return .unavailable }
    guard !container.isPairing else { return .unavailable }
    guard container.who.canListen else {
      container.needsWhoListening = true
      await container.carPlayActions?.showListeners()
      return .nobodySelected
    }
    return nil
  }
}

/// Tells Siri the stories' names, so "Whisker on the Lam" is heard as a title and not as words
/// (and as the story in "Play <story> in Magic Woods").
enum SiriVocabulary {
  static func update(from index: CatalogIndex) {
    var titles: [String] = []
    var seen = Set<String>()
    for collection in index.collections {
      for season in index.seasons(inCollection: collection.id) {
        for episode in index.episodes(inSeason: season.id) where seen.insert(episode.title).inserted
        {
          titles.append(episode.title)
        }
      }
    }
    INVocabulary.shared().setVocabularyStrings(
      NSOrderedSet(array: titles), of: .mediaAudiobookTitle)
  }
}
