import AVFoundation
import MWPKit
import Speech
import os

/// On-device speech recognition with `SpeechAnalyzer` and `SpeechTranscriber` (iOS 26 and later;
/// this uses `AnalyzerInputConverter`, so iOS 27, which is the app's deployment target).
///
/// The SDK's `AnalysisContext.contextualStrings` is how the library's story names reach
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
      _ = await SpeechAudioTap.requestSpeechAuthorization()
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

  /// The transcriber for the current language, with its language data installed (a one-time
  /// system download). Throws `.unavailable` on a device or language without one, and `.offline`
  /// when the download fails. Called only while listening starts, behind its cancellation checks.
  nonisolated static func languageData() async throws -> SpeechTranscriber {
    guard SpeechTranscriber.isAvailable,
      let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current)
    else { throw SpeechFailure.unavailable }
    let transcriber = SpeechTranscriber(
      locale: locale, transcriptionOptions: [.etiquetteReplacements], reportingOptions: [.volatileResults],
      attributeOptions: [])
    switch await AssetInventory.status(forModules: [transcriber]) {
    case .unsupported: throw SpeechFailure.unavailable
    case .installed: break
    case .supported, .downloading:
      do {
        if let request = try await AssetInventory.assetInstallationRequest(
          supporting: [transcriber])
        {
          try await request.downloadAndInstall()
        }
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        // The download is the only network this needs: a failure here means no internet (or no
        // room), which a grown-up can fix.
        Logger(subsystem: "MagicWoods", category: "speech").error(
          "language data download failed: \(error)")
        throw SpeechFailure.offline
      }
    @unknown default: throw SpeechFailure.unavailable
    }
    return transcriber
  }

  func stop() async { await run?.stop() }

  func cancel() {
    run?.cancel()
    run = nil
  }

  // MARK: One listening run

  @MainActor private final class Run {
    private let events: AsyncStream<SpeechEvent>.Continuation
    private let log = Logger(subsystem: "MagicWoods", category: "speech")
    private var engine: AVAudioEngine?
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var tap: SpeechAudioTap?
    private var setUp: Task<Void, Never>?
    private var results: Task<Void, Never>?
    /// The microphone is running and the analyzer has its input.
    private var isRunning = false
    private var finished = false
    /// Finished phrases, and the one still being worked out.
    private var committed = ""
    private var volatile = ""

    init(continuation: AsyncStream<SpeechEvent>.Continuation) { events = continuation }

    func begin(vocabulary: [String]) {
      setUp = Task { [self] in
        do {
          try await prepare(vocabulary: vocabulary)
        } catch is CancellationError {
          teardown()  // stopped or cancelled while getting ready: nothing may be left running
        } catch let failure as SpeechFailure {
          fail(failure)
        } catch {
          log.error("speech setup failed: \(error)")
          fail(.failed)
        }
      }
    }

    /// Throws once stopped or cancelled: checked after every wait while getting ready, since the
    /// audio session may have been given back by then.
    private func checkNotCancelled() throws {
      try Task.checkCancellation()
      if finished { throw CancellationError() }
    }

    private func prepare(vocabulary: [String]) async throws {
      let transcriber = try await SystemSpeechRecognizer.languageData()
      try checkNotCancelled()

      // Everything made from here on is kept at once, so teardown reaches it on any error.
      let analyzer = SpeechAnalyzer(modules: [transcriber])
      self.analyzer = analyzer
      let context = AnalysisContext()
      context.contextualStrings[.general] = vocabulary
      try await analyzer.setContext(context)
      try checkNotCancelled()
      let converter = try await AnalyzerInputConverter.converter(compatibleWith: [transcriber])
      let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
      input = continuation
      try checkNotCancelled()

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
      try await analyzer.start(inputSequence: stream)
      // Loading the model can take long: the search may have been stopped meanwhile and the
      // audio session already restored to playback, so the microphone must not start now.
      try checkNotCancelled()

      let engine = AVAudioEngine()
      let format = engine.inputNode.outputFormat(forBus: 0)
      // Playback category, or no microphone: a zero format would raise an exception in installTap.
      guard format.sampleRate > 0, format.channelCount > 0 else { throw SpeechFailure.failed }
      let tap = SpeechAudioTap(converter: converter, input: continuation)
      self.tap = tap
      self.engine = engine
      // iOS 27 deprecates this for a variant that reports failure, but the SDK has no usable Swift
      // overlay for it yet (the refined `__installTap` takes an `error: ()`). Failures show up as
      // the engine failing to start below.
      engine.inputNode.installTap(
        onBus: 0, bufferSize: 4096, format: format, block: SpeechAudioTap.block(for: tap))
      engine.prepare()
      try engine.start()
      try checkNotCancelled()
      isRunning = true
      events.yield(.ready)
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
      volatile.isEmpty ? committed : committed.isEmpty ? volatile : committed + " " + volatile
    }

    /// Stops the microphone and lets the analyzer finish: the last words then arrive, the results
    /// end, and `finishWithWords` delivers them. Stopped before listening began: nothing was
    /// heard, and getting ready is abandoned.
    func stop() async {
      guard isRunning, let analyzer else {
        setUp?.cancel()
        finishWithWords()
        teardown()
        return
      }
      stopMicrophone()
      do {
        try await analyzer.finalizeAndFinishThroughEndOfInput()
      } catch {
        log.error("speech finalising failed: \(error)")
        if transcript.isEmpty { fail(.failed) } else { finishWithWords() }
      }
    }

    private func stopMicrophone() {
      isRunning = false
      engine?.inputNode.removeTap(onBus: 0)
      engine?.stop()
      engine = nil
      tap?.finish()
      tap = nil
    }

    /// Stops the microphone, ends the analyzer's input and cancels the analyzer (an error, a
    /// cancel, or a stop before it began).
    private func teardown() {
      stopMicrophone()
      input?.finish()
      input = nil
      results?.cancel()
      if let analyzer {
        Task { await analyzer.cancelAndFinishNow() }
      }
      analyzer = nil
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
      teardown()
      events.yield(.failed(failure))
      events.finish()
    }

    /// Stops everything at once and delivers nothing more.
    func cancel() {
      finished = true
      setUp?.cancel()
      teardown()
      events.finish()
    }
  }
}
