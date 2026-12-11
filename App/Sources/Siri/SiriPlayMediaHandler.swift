import Intents
import MWPCore
import MWPKit
import MediaPlayer

/// "Hey Siri, play Whisker on the Lam on Magic Woods", handled in the app (iOS 14 and later; no
/// Intents extension, so the catalog, the listeners and the engine are right here).
///
/// - resolve: the spoken name (`mediaSearch.mediaName`) becomes one story by `SpokenStoryResolver`,
///   or "carry on" with no name, or "next" and "previous". A name that matches nothing is
///   unsupported, which Siri says aloud.
/// - confirm: ready, unless nobody is selected (which opens Listeners in CarPlay) or pairing runs.
/// - handle: starts it and answers `.success`. `.handleInApp` and `.continueInApp` are for an
///   Intents extension that hands the request to the app; this is the app.
///
/// Siri has no words of ours to say: the response code picks its sentence.
@MainActor final class SiriPlayMediaHandler: NSObject, @preconcurrency INPlayMediaIntentHandling {
  private let host: AppHost

  init(host: AppHost) {
    self.host = host
  }

  private var playback: SiriPlayback? { host.container.map(SiriPlayback.init) }

  func resolveMediaItems(for intent: INPlayMediaIntent) async
    -> [INPlayMediaMediaItemResolutionResult]
  {
    guard let playback, let plan = await playback.plan(for: intent) else {
      return [.unsupported(forReason: .serviceUnavailable)]
    }
    let title: String
    switch plan {
    case .notFound:
      return [INPlayMediaMediaItemResolutionResult(mediaItemResolutionResult: .unsupported())]
    case .story(_, let name, _): title = name
    case .continueListening: title = Brand.displayName
    case .next: title = "Next story"
    case .previous: title = "Previous story"
    }
    return INPlayMediaMediaItemResolutionResult.successes(with: [
      INMediaItem(identifier: plan.identifier, title: title, type: .audioBook, artwork: nil)
    ])
  }

  func confirm(intent: INPlayMediaIntent) async -> INPlayMediaIntentResponse {
    guard let playback else { return Self.response(.failure) }
    return Self.response(await playback.blocker() == nil ? .ready : .failure)
  }

  func handle(intent: INPlayMediaIntent) async -> INPlayMediaIntentResponse {
    guard let playback, let plan = await playback.plan(for: intent) else {
      return Self.response(.failure)
    }
    switch await playback.perform(plan) {
    case .playing(let title):
      let response = Self.response(.success)
      if let title { response.nowPlayingInfo = [MPMediaItemPropertyTitle: title] }
      return response
    case .nothingToPlay: return Self.response(.failureNoUnplayedContent)
    case .nobodySelected, .notFound, .unavailable: return Self.response(.failure)
    }
  }

  private static func response(_ code: INPlayMediaIntentResponseCode) -> INPlayMediaIntentResponse {
    INPlayMediaIntentResponse(code: code, userActivity: nil)
  }
}
