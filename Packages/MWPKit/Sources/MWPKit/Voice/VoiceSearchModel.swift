import Foundation
import Observation
import os

/// Where voice search is, for the microphone button and the messages under the field.
public enum VoiceSearchState: Sendable, Equatable {
  case idle
  /// Asking a grown-up for access, or getting the microphone ready.
  case preparing
  /// The microphone is on.
  case listening
  /// It finished without hearing anything.
  case heardNothing
  case deniedMicrophone
  case deniedSpeech
  case restricted
  case unavailable
  /// The recogniser's language data has to be downloaded once, and couldn't be.
  case offline
  /// The microphone or the recogniser stopped working.
  case failed

  /// The microphone is on, or about to be: tapping again stops.
  public var isActive: Bool { self == .preparing || self == .listening }

  /// Words for the child (and the grown-up beside them), or nil when nothing needs saying.
  public var message: String? {
    switch self {
    case .idle: nil
    case .preparing: "Getting ready\u{2026}"
    case .listening: "I\u{2019}m listening\u{2026} say the name of a story."
    case .heardNothing: "I didn\u{2019}t hear anything. Tap the microphone and try again."
    case .deniedMicrophone: "Ask a grown-up to turn on the microphone in Settings."
    case .deniedSpeech: "Ask a grown-up to turn on speech recognition in Settings."
    case .restricted: "Voice search is turned off on this device. Ask a grown-up."
    case .unavailable: "Voice search isn\u{2019}t available right now. You can type instead."
    case .offline:
      "Voice search couldn\u{2019}t get ready. Check the internet and free space, then try again."
    case .failed: "Something went wrong. Tap the microphone to try again."
    }
  }

  /// A grown-up can fix it in Settings.
  public var offersSettings: Bool { self == .deniedMicrophone || self == .deniedSpeech }

  init(access: SpeechAccess) {
    switch access {
    case .authorized, .notDetermined: self = .idle
    case .deniedMicrophone: self = .deniedMicrophone
    case .deniedSpeech: self = .deniedSpeech
    case .restricted: self = .restricted
    case .unavailable: self = .unavailable
    }
  }

  init(failure: SpeechFailure) {
    switch failure {
    case .access(let access): self.init(access: access)
    case .unavailable: self = .unavailable
    case .offline: self = .offline
    case .failed: self = .failed
    }
  }
}

/// The session and microphone side of listening: `AudioSessionController` in the app.
@MainActor public protocol ListeningAudio: AnyObject {
  /// Switches the audio session to recording. False when it can't.
  func beginListening() async -> Bool
  /// Puts the playback session back.
  func endListening() async
}

extension AudioSessionController: ListeningAudio {}

/// Voice search for children who can't type: tap the microphone, say a story's name, and the
/// words land in the search field as they are heard.
///
/// Tapping asks a grown-up for the microphone and speech recognition the first time, pauses the
/// story through the engine (so its place is saved), switches the audio session to recording,
/// and listens. It stops by itself after a short silence (or a longer wait if nobody speaks
/// yet) or at a maximum length, or when tapped again. Whatever happens it puts the playback
/// session back, and it never starts the story again: the child taps a story to play it.
///
/// Recognition is the recogniser's job and happens on the device (`SpeechRecognizing`); this
/// keeps no audio and no text.
@MainActor @Observable public final class VoiceSearchModel {
  public struct Timing: Sendable, Equatable {
    /// Silence after the last new words that ends a search.
    public var silence = Duration.milliseconds(1_500)
    /// How long to wait for the first words: a small child takes a moment to start.
    public var firstWords = Duration.seconds(5)
    /// The longest a search listens.
    public var maximum = Duration.seconds(8)
    /// How long to wait for the recogniser's last words once it was told to stop.
    public var grace = Duration.seconds(2)
    /// The longest to wait for the recogniser to get ready (its language data may download).
    public var preparing = Duration.seconds(30)
    public init() {}
  }

  public typealias Sleep = @Sendable (Duration) async throws -> Void

  public private(set) var state = VoiceSearchState.idle
  /// Voice search can't start now (CarPlay is showing the app: the phone mustn't record).
  public var isCarPlayActive: @MainActor () -> Bool = { false }
  public var isEnabled: Bool { !isCarPlayActive() }

  @ObservationIgnored private let search: SearchModel
  @ObservationIgnored private let engine: PlaybackEngine
  @ObservationIgnored private let catalog: CatalogStore
  @ObservationIgnored private let recognizer: any SpeechRecognizing
  @ObservationIgnored private let audio: any ListeningAudio
  @ObservationIgnored private let timing: Timing
  @ObservationIgnored private let sleep: Sleep
  @ObservationIgnored private let log = Logger(subsystem: "MWPKit", category: "voice-search")
  @ObservationIgnored private var session: Session?

  /// One listening run. Whoever sets `session` back to nil claims the run's end.
  private final class Session {
    var heard = ""
    /// The recogniser's other readings of the speech, when it sent them.
    var alternatives: [String] = []
    var stopRequested = false
    var consumer: Task<Void, Never>?
    var maximum: Task<Void, Never>?
    var silence: Task<Void, Never>?
    var grace: Task<Void, Never>?
    var preparing: Task<Void, Never>?

    func cancelTimers() {
      preparing?.cancel()
      maximum?.cancel()
      silence?.cancel()
      grace?.cancel()
    }
  }
  @ObservationIgnored private var starting: UUID?

  public init(
    search: SearchModel, engine: PlaybackEngine, catalog: CatalogStore,
    recognizer: any SpeechRecognizing, audio: any ListeningAudio, timing: Timing = Timing(),
    sleep: @escaping Sleep = { try await Task.sleep(for: $0) }
  ) {
    self.search = search
    self.engine = engine
    self.catalog = catalog
    self.recognizer = recognizer
    self.audio = audio
    self.timing = timing
    self.sleep = sleep
  }

  /// The microphone button: starts, or (while on) stops and keeps what was heard.
  public func toggle() async {
    if state.isActive {
      await stopListening()
    } else {
      await startListening()
    }
  }

  /// The child or grown-up dismissed a message ("Ask a grown-up to turn on the microphone...").
  public func dismissNotice() {
    if !state.isActive { state = .idle }
  }

  /// Stops at once and drops the run (the app went to the background, CarPlay connected).
  public func cancel() async {
    starting = nil
    if let session { await finish(session, outcome: .cancelled) }
    if state == .preparing { state = .idle }
  }

  // MARK: Starting

  /// True when `attempt` should go no further, after any wait: it was cancelled or replaced, or
  /// voice search got switched off meanwhile (CarPlay connected), which ends it too.
  private func abandoned(_ attempt: UUID) -> Bool {
    if starting == attempt, !isEnabled {
      starting = nil
      state = .idle
    }
    return starting != attempt
  }

  private func startListening() async {
    guard isEnabled, !state.isActive else { return }
    let attempt = UUID()
    starting = attempt
    state = .preparing
    var access = recognizer.access
    if access == .notDetermined { access = await recognizer.requestAccess() }
    guard !abandoned(attempt) else { return }
    guard access == .authorized else {
      starting = nil
      state = VoiceSearchState(access: access)
      return
    }
    // Pause through the engine's own command: the place is saved like any pause. A speaker on
    // Cast pauses too (the room's microphone would hear it).
    if engine.isPlaying { await engine.pause() }
    guard !abandoned(attempt) else { return }
    guard await audio.beginListening() else {
      if !abandoned(attempt) {
        starting = nil
        state = .failed
      }
      return
    }
    guard !abandoned(attempt) else {
      await audio.endListening()
      return
    }
    starting = nil
    let session = Session()
    self.session = session
    let phrases = catalog.index.map { SpeechVocabulary.phrases(for: $0) } ?? []
    let events = recognizer.start(vocabulary: phrases)
    // Still `.preparing`: the recogniser may need its language data first. The waits start when
    // it says it is `ready` (the microphone really is on); if it never does, give up.
    session.preparing = Task { [weak self, sleep, timing] in
      guard (try? await sleep(timing.preparing)) != nil else { return }
      await self?.finish(session, outcome: .failure(.failed))
    }
    session.consumer = Task { [weak self] in
      for await event in events {
        guard let self, self.session === session else { return }
        switch event {
        case .ready: self.becomeReady(session)
        case .partial(let text): self.hear(text, in: session)
        case .alternatives(let readings):
          session.alternatives = readings.map(Self.clean).filter { !$0.isEmpty }
        case .final(let text):
          self.hear(text, in: session)
          // After the words: putting the words in the field clears the readings of older ones.
          if !session.alternatives.isEmpty {
            self.search.setVoiceAlternatives(session.alternatives)
          }
          await self.finish(session, outcome: .heard)
          return
        case .failed(let failure):
          await self.finish(session, outcome: .failure(failure))
          return
        }
      }
      // The stream ended without a last word: go with what was heard.
      await self?.finish(session, outcome: .heard)
    }
  }

  /// The microphone is running: show it, and start the waits.
  private func becomeReady(_ session: Session) {
    guard self.session === session, !session.stopRequested, state == .preparing else { return }
    session.preparing?.cancel()
    state = .listening
    armSilenceTimer(session)
    session.maximum = Task { [weak self, sleep, timing] in
      guard (try? await sleep(timing.maximum)) != nil else { return }
      await self?.requestStop(session)
    }
  }

  // MARK: While listening

  private func hear(_ text: String, in session: Session) {
    let words = Self.clean(text)
    // Case is no news: recognisers re-capitalise a phrase as they firm it up.
    guard !words.isEmpty, words.caseInsensitiveCompare(session.heard) != .orderedSame
    else { return }
    session.heard = words
    search.setVoiceQuery(words)
    if !session.stopRequested, state == .listening { armSilenceTimer(session) }
  }

  /// Sentence punctuation the recogniser adds ("Doggy.") doesn't belong in the field.
  static func clean(_ text: String) -> String {
    var words = text.trimmingCharacters(in: .whitespacesAndNewlines)
    while let last = words.last, ".,!?;:".contains(last) { words.removeLast() }
    return words.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Waits for `silence` after the last new words (`firstWords` before any).
  private func armSilenceTimer(_ session: Session) {
    session.silence?.cancel()
    let wait = session.heard.isEmpty ? timing.firstWords : timing.silence
    session.silence = Task { [weak self, sleep] in
      guard (try? await sleep(wait)) != nil else { return }
      await self?.requestStop(session)
    }
  }

  private func stopListening() async {
    if let session, state == .listening {
      await requestStop(session)
    } else {
      // Still getting ready (nothing can have been heard): forget the start.
      await cancel()
    }
  }

  /// Tells the recogniser to finish; its last words arrive as the final event. If they never
  /// do, the run ends with what was heard after the grace time.
  private func requestStop(_ session: Session) async {
    guard self.session === session, !session.stopRequested else { return }
    session.stopRequested = true
    session.silence?.cancel()
    session.maximum?.cancel()
    session.grace = Task { [weak self, sleep, timing] in
      guard (try? await sleep(timing.grace)) != nil else { return }
      await self?.finish(session, outcome: .heard)
    }
    await recognizer.stop()
  }

  // MARK: Finishing

  private enum Outcome {
    case heard
    case failure(SpeechFailure)
    case cancelled
  }

  private func finish(_ session: Session, outcome: Outcome) async {
    guard self.session === session else { return }
    self.session = nil
    session.cancelTimers()
    recognizer.cancel()
    await audio.endListening()
    switch outcome {
    case .heard: state = session.heard.isEmpty ? .heardNothing : .idle
    case .failure(let failure):
      log.error("voice search failed: \(String(describing: failure))")
      state = VoiceSearchState(failure: failure)
    case .cancelled: state = .idle
    }
  }
}
