import Foundation

/// Whether the app may listen and turn speech into words. Both the microphone and speech
/// recognition need a grown-up's yes, and Screen Time can switch either off.
public enum SpeechAccess: Sendable, Equatable {
  /// Not asked yet: the first tap on the microphone asks.
  case notDetermined
  case authorized
  case deniedMicrophone
  case deniedSpeech
  /// Switched off for this device (Screen Time, a managed device).
  case restricted
  /// No recogniser for this language or device (the Simulator, an unsupported language).
  case unavailable
}

/// Why listening stopped without words.
public enum SpeechFailure: Error, Sendable, Equatable {
  case access(SpeechAccess)
  /// No on-device recogniser to use, or its language data could not be installed.
  case unavailable
  /// Its language data is a one-time download, and it couldn't be fetched or installed (no
  /// internet, or no room).
  case offline
  /// The microphone or the recogniser stopped working part-way.
  case failed
}

/// What a listening run reports, in order: `ready` once the microphone is really running (the
/// recogniser may first need its language data, which can take a while), then any number of
/// `partial`s (the words heard so far, replacing the last partial), and the run ends with
/// exactly one `final` or `failed`. Just before the `final`, a recogniser that can may send
/// `alternatives`: other readings of the same speech.
public enum SpeechEvent: Sendable, Equatable {
  case ready
  case partial(String)
  /// Other readings of the whole speech, best first, not repeating what `final` will say: what the
  /// recogniser thought nearly as likely ("Jerome" heard as "to rome" may have been "jerome").
  /// At most once, before `final`; the words are searched only when the main reading finds no
  /// story.
  case alternatives([String])
  case final(String)
  case failed(SpeechFailure)
}

/// Turns what a child says into words, on this device: no audio or text leaves it and nothing
/// is kept. The model asks for access, starts, and stops it; the recogniser only listens.
/// The real one is in the app (`SystemSpeechRecognizer`), fakes are in the tests.
@MainActor public protocol SpeechRecognizing: AnyObject {
  /// What the system says now, without asking.
  var access: SpeechAccess { get }
  /// Asks for whatever is `notDetermined`; the answer is the new `access`.
  func requestAccess() async -> SpeechAccess
  /// Starts listening. `vocabulary` is words and short phrases the recogniser should expect
  /// (see `SpeechVocabulary`). The audio session must already be set up for recording.
  func start(vocabulary: [String]) -> AsyncStream<SpeechEvent>
  /// Stops listening and finishes the words heard so far: the stream then delivers its
  /// `final` and ends.
  func stop() async
  /// Stops listening at once and delivers nothing more.
  func cancel()
}
