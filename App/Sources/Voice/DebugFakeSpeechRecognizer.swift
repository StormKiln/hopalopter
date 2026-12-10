#if DEBUG
  import MWPKit

  /// A recogniser for UI tests and screenshots (DEBUG launch argument `-FakeSpeech <words>`):
  /// "hears" `words` a little at a time, then finishes. It needs no permission, microphone or
  /// speech model, so it works on a simulator. Compiled out of Release (`make app-build-release`
  /// checks the binary).
  @MainActor final class DebugFakeSpeechRecognizer: SpeechRecognizing {
    private let words: String
    private var task: Task<Void, Never>?
    private var continuation: AsyncStream<SpeechEvent>.Continuation?

    init(words: String) { self.words = words }

    var access: SpeechAccess { .authorized }

    func requestAccess() async -> SpeechAccess { .authorized }

    func start(vocabulary: [String]) -> AsyncStream<SpeechEvent> {
      cancel()
      let (stream, continuation) = AsyncStream<SpeechEvent>.makeStream()
      self.continuation = continuation
      let words = words
      continuation.yield(.ready)
      task = Task {
        // Letter by letter, like a recogniser working out a word.
        var heard = ""
        for character in words {
          try? await Task.sleep(for: .milliseconds(120))
          guard !Task.isCancelled else { return }
          heard.append(character)
          continuation.yield(.partial(heard))
        }
      }
      return stream
    }

    func stop() async {
      task?.cancel()
      continuation?.yield(.final(words))
      continuation?.finish()
      continuation = nil
    }

    func cancel() {
      task?.cancel()
      continuation?.finish()
      continuation = nil
    }
  }
#endif
