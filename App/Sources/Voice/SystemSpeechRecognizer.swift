import AVFoundation
import MWPKit
import Speech
import os

/// On-device speech recognition with `SpeechAnalyzer` and `SpeechTranscriber` (iOS 26+).
///
/// The iOS 27 SDK's `AnalysisContext.contextualStrings` is how the library's story names reach
/// the recogniser (see `SpeechVocabulary`), which the older `SFSpeechRecognizer` route also
/// offered; `SpeechTranscriber` always recognises on the device, so no audio or text is sent
/// anywhere. Its language data is a system download, installed once (`AssetInventory`); the
/// download carries nothing from this app.
///
/// Nothing is stored: audio buffers go from the microphone to the analyzer and are dropped,
/// and the words only reach the search field.
@MainActor final class SystemSpeechRecognizer: SpeechRecognizing {
  private var run: Run?

  var access: SpeechAccess {
    switch AVAudioApplication.shared.recordPermission {
    case .undetermined: return .notDetermined
    case .denied: return .deniedMicrophone
    case .granted: break
    @unknown default: return .unavailable
    }
    switch SFSpeechRecognizer.authorizationStatus() {
    case .notDetermined: return .notDetermined
    case .denied: return .deniedSpeech
    case .restricted: return .restricted
    case .authorized: return SpeechTranscriber.isAvailable ? .authorized : .unavailable
    @unknown default: return .unavailable
    }
  }

  func requestAccess() async -> SpeechAccess {
    if AVAudioApplication.shared.recordPermission == .undetermined {
      _ = await AVAudioApplication.requestRecordPermission()
    }
    if AVAudioApplication.shared.recordPermission == .granted,
      SFSpeechRecognizer.authorizationStatus() == .notDetermined
    {
      _ = await withCheckedContinuation { continuation in
        SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
      }
    }
    return access
  }

  func start(vocabulary: [String]) -> AsyncStream<SpeechEvent> {
    cancel()
    let (events, continuation) = AsyncStream<SpeechEvent>.makeStream()
    let run = Run(continuation: continuation)
    self.run = run
    run.begin(vocabulary: vocabulary)
    return events
  }

  func stop() async { await run?.stop() }

  func cancel() {
    run?.cancel()
    run = nil
  }

  // MARK: One listening run

  /// Carries buffers from the audio thread to the analyzer.
  private final class Tap: @unchecked Sendable {
    let converter: AnalyzerInputConverter
    let input: AsyncStream<AnalyzerInput>.Continuation
    init(converter: AnalyzerInputConverter, input: AsyncStream<AnalyzerInput>.Continuation) {
      self.converter = converter
      self.input = input
    }

    /// Runs on the audio thread, one buffer at a time.
    func handle(_ buffer: AVAudioPCMBuffer, _ time: AVAudioTime) {
      guard let inputs = try? converter.convert(buffer, at: time) else { return }
      for item in inputs { input.yield(item) }
    }

    func finish() {
      if let rest = try? converter.flush() { for item in rest { input.yield(item) } }
      input.finish()
    }
  }

  @MainActor private final class Run {
    private let events: AsyncStream<SpeechEvent>.Continuation
    private let log = Logger(subsystem: "MagicWoods", category: "speech")
    private var engine: AVAudioEngine?
    private var analyzer: SpeechAnalyzer?
    private var tap: Tap?
    private var setUp: Task<Void, Never>?
    private var results: Task<Void, Never>?
    private var finished = false
    /// Finished phrases, and the one still being worked out.
    private var committed = ""
    private var volatile = ""

    init(continuation: AsyncStream<SpeechEvent>.Continuation) { events = continuation }

    func begin(vocabulary: [String]) {
      setUp = Task { [self] in
        do {
          try await prepare(vocabulary: vocabulary)
        } catch let failure as SpeechFailure {
          fail(failure)
        } catch {
          log.error("speech setup failed: \(error)")
          fail(.failed)
        }
      }
    }

    private func prepare(vocabulary: [String]) async throws {
      guard SpeechTranscriber.isAvailable,
        let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current)
      else { throw SpeechFailure.unavailable }
      let transcriber = SpeechTranscriber(
        locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults],
        attributeOptions: [])
      switch await AssetInventory.status(forModules: [transcriber]) {
      case .unsupported: throw SpeechFailure.unavailable
      case .installed: break
      case .supported, .downloading:
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [
          transcriber
        ]) {
          try await request.downloadAndInstall()
        }
      @unknown default: throw SpeechFailure.unavailable
      }
      try Task.checkCancellation()

      let analyzer = SpeechAnalyzer(modules: [transcriber])
      let context = AnalysisContext()
      context.contextualStrings[.general] = vocabulary
      try await analyzer.setContext(context)
      let converter = try await AnalyzerInputConverter.converter(compatibleWith: [transcriber])
      let (input, inputContinuation) = AsyncStream<AnalyzerInput>.makeStream()
      let tap = Tap(converter: converter, input: inputContinuation)
      try Task.checkCancellation()

      results = Task { [weak self] in
        do {
          for try await result in transcriber.results {
            self?.received(String(result.text.characters), isFinal: result.isFinal)
          }
          self?.finishWithWords()
        } catch is CancellationError {
        } catch {
          self?.log.error("speech results failed: \(error)")
          self?.fail(.failed)
        }
      }
      try await analyzer.start(inputSequence: input)

      let engine = AVAudioEngine()
      let format = engine.inputNode.outputFormat(forBus: 0)
      // iOS 27 deprecates this for a variant that reports failure, but the SDK has no usable Swift
      // overlay for it yet (the refined `__installTap` takes an `error: ()`). Failures show up as
      // the engine failing to start below.
      engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, time in
        tap.handle(buffer, time)
      }
      engine.prepare()
      try engine.start()
      self.analyzer = analyzer
      self.tap = tap
      self.engine = engine
      if finished { cancel() }  // cancelled while setting up
    }

    private func received(_ text: String, isFinal: Bool) {
      let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
      if isFinal {
        if !words.isEmpty { committed += (committed.isEmpty ? "" : " ") + words }
        volatile = ""
      } else {
        volatile = words
      }
      guard !finished else { return }
      events.yield(.partial(transcript))
    }

    private var transcript: String {
      [committed, volatile].filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Stops the microphone and lets the analyzer finish: the last words then arrive, the results
    /// end, and `finishWithWords` delivers them.
    func stop() async {
      stopMicrophone()
      do {
        try await analyzer?.finalizeAndFinishThroughEndOfInput()
      } catch {
        log.error("speech finalising failed: \(error)")
        if transcript.isEmpty { fail(.failed) } else { finishWithWords() }
      }
      if analyzer == nil { finishWithWords() }  // stopped before it began listening
    }

    private func stopMicrophone() {
      engine?.inputNode.removeTap(onBus: 0)
      engine?.stop()
      engine = nil
      tap?.finish()
      tap = nil
    }

    private func finishWithWords() {
      guard !finished else { return }
      finished = true
      events.yield(.final(transcript))
      events.finish()
    }

    private func fail(_ failure: SpeechFailure) {
      guard !finished else { return }
      finished = true
      stopMicrophone()
      events.yield(.failed(failure))
      events.finish()
    }

    /// Stops everything at once and delivers nothing more.
    func cancel() {
      finished = true
      setUp?.cancel()
      results?.cancel()
      stopMicrophone()
      if let analyzer {
        Task { await analyzer.cancelAndFinishNow() }
      }
      analyzer = nil
      events.finish()
    }
  }
}
