import Foundation
import MWPCore
import Testing

@testable import MWPKit

// MARK: - Fakes

/// A recogniser the test drives: `emit` sends what it "hears".
@MainActor final class FakeSpeech: SpeechRecognizing {
  var access = SpeechAccess.authorized
  /// What asking for access leads to.
  var accessAfterAsking = SpeechAccess.authorized
  private(set) var requests = 0
  private(set) var starts: [[String]] = []
  private(set) var stops = 0
  private(set) var cancels = 0
  /// `stop()` delivers the last partial as the final result, as a real recogniser does.
  var finalizesOnStop = true
  /// `start` reports `ready` at once, as a recogniser with its language data installed does.
  var readyOnStart = true
  /// `requestAccess` waits for `releaseAccessRequest` (the system's permission alert is up).
  var holdsAccessRequest = false
  private var heldRequest: CheckedContinuation<Void, Never>?
  private var lastPartial = ""
  private var continuation: AsyncStream<SpeechEvent>.Continuation?

  func requestAccess() async -> SpeechAccess {
    requests += 1
    if holdsAccessRequest { await withCheckedContinuation { heldRequest = $0 } }
    access = accessAfterAsking
    return access
  }

  var isAskingForAccess: Bool { heldRequest != nil }

  func releaseAccessRequest() {
    heldRequest?.resume()
    heldRequest = nil
  }

  func start(vocabulary: [String]) -> AsyncStream<SpeechEvent> {
    starts.append(vocabulary)
    lastPartial = ""
    let (stream, continuation) = AsyncStream<SpeechEvent>.makeStream()
    self.continuation = continuation
    if readyOnStart { continuation.yield(.ready) }
    return stream
  }

  func stop() async {
    stops += 1
    if finalizesOnStop { emit(.final(lastPartial)) }
  }

  func cancel() {
    cancels += 1
    continuation?.finish()
    continuation = nil
  }

  func emit(_ event: SpeechEvent) {
    if case .partial(let text) = event { lastPartial = text }
    continuation?.yield(event)
    switch event {
    case .final, .failed:
      continuation?.finish()
      continuation = nil
    case .partial, .ready: break
    }
  }

  /// The stream ends with no final result.
  func endStream() {
    continuation?.finish()
    continuation = nil
  }
}

@MainActor final class FakeListeningAudio: ListeningAudio {
  private(set) var calls: [String] = []
  var canListen = true
  /// What `begin` saw: whether a story was still playing.
  var onBegin: (() -> Void)?

  func beginListening() async -> Bool {
    onBegin?()
    calls.append("begin")
    return canListen
  }

  func endListening() async { calls.append("end") }
}

/// `sleep` that waits until the test fires it (or the task is cancelled).
@MainActor final class ManualSleeper {
  private struct Waiter {
    let id: Int
    let duration: Duration
    let continuation: CheckedContinuation<Void, any Error>
  }
  private var waiters: [Waiter] = []
  private var nextId = 0

  /// The durations being waited on now, oldest first.
  var pending: [Duration] { waiters.map(\.duration) }

  func sleep(_ duration: Duration) async throws {
    let id = nextId
    nextId += 1
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        waiters.append(Waiter(id: id, duration: duration, continuation: continuation))
      }
    } onCancel: {
      Task { @MainActor in self.cancel(id) }
    }
  }

  private func cancel(_ id: Int) {
    guard let i = waiters.firstIndex(where: { $0.id == id }) else { return }
    waiters.remove(at: i).continuation.resume(throwing: CancellationError())
  }

  /// Lets every wait of exactly this length finish.
  func fire(_ duration: Duration) {
    let due = waiters.filter { $0.duration == duration }
    waiters.removeAll { $0.duration == duration }
    for waiter in due { waiter.continuation.resume() }
  }
}

/// Yields until `condition` holds (or gives up after many turns, and the expectation fails).
@MainActor func eventually(_ condition: @MainActor () -> Bool) async {
  var turns = 0
  while !condition(), turns < 20_000 {
    await Task.yield()
    turns += 1
  }
}

// MARK: - Vocabulary

@Suite struct SpeechVocabularyTests {
  private func index(_ titles: [String], descriptions: [String?] = []) -> CatalogIndex {
    let episodes = titles.enumerated().map { i, title in
      Episode(
        id: "e\(i)", seasonId: "s", number: i + 1, title: title,
        description: i < descriptions.count ? descriptions[i] : nil, durationSec: 60,
        audioPath: "a.m4a", format: .m4a, sizeBytes: 1, sha256: "x", order: i + 1)
    }
    return CatalogIndex(
      Catalog(
        version: 1, collections: [StoryCollection(id: "c", title: "C", order: 1)],
        seasons: [
          Season(id: "s", collectionId: "c", number: 1, title: "S", order: 1, sizeBytes: 1)
        ],
        episodes: episodes))
  }

  @Test func shortTitlesAndDistinctiveWordsAreIncluded() {
    let phrases = SpeechVocabulary.phrases(
      for: index(["Doggie Falls in Love", "Doggie’s Magic Wand", "Roo-Roo", "The Pumpkin"]))
    // Titles of up to 3 words (library order) first: "Doggie Falls in Love" has 4 words.
    #expect(phrases.prefix(3) == ["Doggie's Magic Wand", "Roo Roo", "The Pumpkin"])
    // Then words by how many titles use them (Doggie twice), then alphabetically, never
    // the everyday ones ("the", "in") or short ones.
    #expect(phrases.contains("Doggie"))
    #expect(phrases.contains("Falls"))
    #expect(phrases.contains("Magic"))
    #expect(phrases.contains("Pumpkin"))
    #expect(!phrases.contains { $0.lowercased() == "the" || $0.lowercased() == "in" })
    #expect(phrases.firstIndex(of: "Doggie")! < phrases.firstIndex(of: "Falls")!)
  }

  @Test func namesFromDescriptionsAreIncludedWhenSeveralStoriesUseThem() {
    let phrases = SpeechVocabulary.phrases(
      for: index(
        ["Moon Song", "Bat Night", "Pond Day", "Roo-Roo"],
        descriptions: [
          "Jerome the bat sings. Then Jerome’s friend Shmedley arrives.",
          "Go see Shmedley and Jerome at the Pond.", "Only Jerome and Pond in the woods.", nil,
        ]))
    // Jerome is in three descriptions, Shmedley in two; "Then" and "Pond" aren't names (the first
    // starts a sentence, the second is a title word), and the first word of a sentence never is.
    #expect(phrases.contains("Jerome"))
    #expect(phrases.contains("Shmedley"))
    #expect(phrases.firstIndex(of: "Jerome")! < phrases.firstIndex(of: "Shmedley")!)
    #expect(!phrases.contains("Then"))
    #expect(phrases.filter { $0.lowercased() == "pond" }.count == 1)
  }

  @Test func aNameOnlyOneDescriptionUsesIsLeftOut() {
    let phrases = SpeechVocabulary.phrases(
      for: index(["Moon Song"], descriptions: ["It was Zargle who sang."]))
    #expect(!phrases.contains("Zargle"))
  }

  @Test func descriptionNamesNeverTakeMoreThanTheirSlots() {
    let names = (0..<40).map { i in
      "Zork" + String(UnicodeScalar(97 + i % 26)!) + String(UnicodeScalar(97 + i / 26)!)
    }
    let titles = (0..<40).map { "Story \($0)" }
    let descriptions = (0..<40).map { _ in
      "See " + names.map { $0.capitalized }.joined(separator: " ")
    }
    let phrases = SpeechVocabulary.phrases(for: index(titles, descriptions: descriptions))
    let found = phrases.filter { $0.hasPrefix("Zork") }
    #expect(found.count == SpeechVocabulary.nameSlots)
    #expect(phrases.count <= SpeechVocabulary.maximumPhrases)
  }

  @Test func neverMoreThanTheLimitAndNoDuplicates() {
    let titles = (0..<470).map { "Story \($0) of the Marvelous Word\($0 % 90) Gnome" }
    let phrases = SpeechVocabulary.phrases(for: index(titles))
    #expect(phrases.count == SpeechVocabulary.maximumPhrases)
    #expect(Set(phrases.map { $0.lowercased() }).count == phrases.count)
    #expect(SpeechVocabulary.phrases(for: index(titles), limit: 10).count == 10)
    // The words every title shares come before the rare ones.
    #expect(phrases.contains("Marvelous"))
    #expect(phrases.contains("Gnome"))
    #expect(phrases.contains("Story"))
  }

  @Test func anEmptyLibraryHasNothingToSay() {
    #expect(SpeechVocabulary.phrases(for: index([])).isEmpty)
  }

  @Test func titlesWithoutWordsAreSkipped() {
    #expect(SpeechVocabulary.phrases(for: index(["!!!", "..."])).isEmpty)
  }
}

// MARK: - States

@Suite struct VoiceSearchStateTests {
  @Test func accessAndFailuresMapToFriendlyStates() {
    #expect(VoiceSearchState(access: .deniedMicrophone) == .deniedMicrophone)
    #expect(VoiceSearchState(access: .deniedSpeech) == .deniedSpeech)
    #expect(VoiceSearchState(access: .restricted) == .restricted)
    #expect(VoiceSearchState(access: .unavailable) == .unavailable)
    #expect(VoiceSearchState(failure: .unavailable) == .unavailable)
    #expect(VoiceSearchState(failure: .failed) == .failed)
    #expect(VoiceSearchState(failure: .access(.restricted)) == .restricted)
  }

  @Test func everyProblemHasKindWordsAndOnlyDenialOffersSettings() {
    let problems: [VoiceSearchState] = [
      .deniedMicrophone, .deniedSpeech, .restricted, .unavailable, .failed, .heardNothing,
    ]
    for state in problems { #expect(state.message?.isEmpty == false, "\(state)") }
    #expect(
      VoiceSearchState.deniedMicrophone.message
        == "Ask a grown-up to turn on the microphone in Settings.")
    #expect(VoiceSearchState.idle.message == nil)
    #expect(problems.filter(\.offersSettings) == [.deniedMicrophone, .deniedSpeech])
    #expect(VoiceSearchState.listening.isActive && VoiceSearchState.preparing.isActive)
    #expect(!VoiceSearchState.heardNothing.isActive && !VoiceSearchState.idle.isActive)
  }
}
