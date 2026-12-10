import AVFoundation
import Speech
import os

/// Carries microphone buffers from the audio thread to the speech analyzer.
///
/// Deliberately outside any actor, and the tap block is built here: a closure written inside
/// `@MainActor` code is itself main-actor isolated (Swift 6 infers it, as the block's type isn't
/// `Sendable`) and traps with a failed executor check the moment the audio thread calls it. The
/// same goes for any system callback this app passes from main-actor code: mark it `@Sendable`
/// or build it in a `nonisolated` helper like this one.
///
/// Every use of the (not thread-safe) converter holds `state`'s lock: the audio thread converts
/// while the main actor may be finishing.
final class SpeechAudioTap: @unchecked Sendable {
  private struct State {
    let converter: AnalyzerInputConverter
    var finished = false
  }

  private let state: OSAllocatedUnfairLock<State>
  private let input: AsyncStream<AnalyzerInput>.Continuation

  init(converter: AnalyzerInputConverter, input: AsyncStream<AnalyzerInput>.Continuation) {
    state = OSAllocatedUnfairLock(uncheckedState: State(converter: converter))
    self.input = input
  }

  /// Converts one buffer for the analyzer. Runs on the audio thread, one buffer at a time.
  func handle(_ buffer: AVAudioPCMBuffer, _ time: AVAudioTime) {
    // Yielded inside the lock: a `finish()` that comes next can't end the input first and drop
    // this buffer (yielding to an `AsyncStream` doesn't block).
    state.withLockUnchecked { state in
      guard !state.finished, let inputs = try? state.converter.convert(buffer, at: time) else {
        return
      }
      for item in inputs { input.yield(item) }
    }
  }

  /// No more buffers: hands over what the converter still holds and ends the input.
  func finish() {
    state.withLockUnchecked { state in
      guard !state.finished else { return }
      state.finished = true
      for item in (try? state.converter.flush()) ?? [] { input.yield(item) }
      input.finish()
    }
  }

  /// The block for `installTap`: `@Sendable`, so it carries no actor isolation.
  static func block(for tap: SpeechAudioTap) -> @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void {
    { buffer, time in tap.handle(buffer, time) }
  }

  /// Asks for speech recognition access. The system calls back on its own queue, so the callback
  /// is built here, `@Sendable`, not in main-actor code.
  static func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
    await withCheckedContinuation { continuation in
      SFSpeechRecognizer.requestAuthorization { @Sendable status in
        continuation.resume(returning: status)
      }
    }
  }
}
