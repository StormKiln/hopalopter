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
    case .partial, .ready, .alternatives: break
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

  /// The durations of the waits that were cancelled, oldest first.
  private(set) var cancelled: [Duration] = []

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
    let waiter = waiters.remove(at: i)
    cancelled.append(waiter.duration)
    waiter.continuation.resume(throwing: CancellationError())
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

  /// Ten stories, so that a name's share of the descriptions can be judged: Jerome is in 2 of
  /// them, Shmedley in 2, Boilerplate in 6 (more than a fifth), Zargle in 1 (a name used once
  /// still counts: Jerome is in one story and two Q&As).
  private func describedLibrary() -> CatalogIndex {
    let titles: [String] = (0..<10).map { "Story \($0)" }
    var descriptions: [String?] = Array(repeating: "Nothing here.", count: 10)
    descriptions[0] = "Then Jerome the bat sings. See Shmedley and Zargle."
    descriptions[1] = "Go see Shmedley and Jerome at the Pond."
    descriptions[2] = "Quiet nights."
    for i in 2..<8 { descriptions[i] = "A night with Boilerplate here." }
    descriptions[8] = "The house is quiet. Then Houses and more houses."
    descriptions[9] = "A Quiet House."
    return index(titles, descriptions: descriptions)
  }

  @Test func namesFromDescriptionsAreIncludedWhenSeveralStoriesUseThem() {
    let phrases = SpeechVocabulary.phrases(for: describedLibrary())
    #expect(phrases.contains("Jerome"))
    #expect(phrases.contains("Shmedley"))
    #expect(phrases.firstIndex(of: "Jerome")! < phrases.firstIndex(of: "Shmedley")!)
    // Used once is enough, but after the names used more; too many uses (boilerplate) and a
    // sentence start are not names.
    #expect(phrases.firstIndex(of: "Shmedley")! < phrases.firstIndex(of: "Zargle")!)
    #expect(!phrases.contains("Boilerplate"))
    #expect(!phrases.contains("Then"))
  }

  @Test func aCapitalisedEverydayWordIsNotAName() {
    // "House" is also written "house" in the descriptions: an everyday word, not a name.
    let phrases = SpeechVocabulary.phrases(for: describedLibrary())
    #expect(!phrases.contains { $0.lowercased() == "house" })
    #expect(!phrases.contains { $0.lowercased() == "houses" })
  }

  @Test func aNameThatIsAlsoATitleWordIsNotRepeated() {
    let phrases = SpeechVocabulary.phrases(
      for: index(
        ["Moon Song", "Pond Day"],
        descriptions: ["Go see Pond and Moon.", "Go see Pond and Moon."]))
    #expect(phrases.filter { $0.lowercased() == "pond" }.count == 1)
  }

  /// `count` stories, each with two invented names of its own ("Zorkaa" ...), each name in two
  /// descriptions.
  private func libraryWithNames(
    _ count: Int, extraTitles: [String] = []
  ) -> (CatalogIndex, [String]) {
    var names: [String] = []
    for i in 0..<count {
      let letters = "abcdefghijklmnopqrstuvwxyz"
      let a = letters[letters.index(letters.startIndex, offsetBy: i % 26)]
      let b = letters[letters.index(letters.startIndex, offsetBy: (i / 26) % 26)]
      let c = letters[letters.index(letters.startIndex, offsetBy: i / 676)]
      names.append("Zork\(a)\(b)\(c)")
    }
    var titles: [String] = []
    var descriptions: [String?] = []
    for i in 0..<count {
      titles.append("Story \(i)")
      descriptions.append("See " + names[i] + " and " + names[(i + 1) % count] + ".")
    }
    titles.append(contentsOf: extraTitles)
    return (index(titles, descriptions: descriptions), names)
  }

  @Test func everyNameFromTheDescriptionsIsIncludedAfterTheTitlesAndBeforeTheirWords() {
    // 220 names, about as many as the real library's descriptions have.
    let (library, names) = libraryWithNames(220)
    let phrases = SpeechVocabulary.phrases(for: library)
    #expect(Set(phrases.filter { $0.hasPrefix("Zork") }) == Set(names))
    // Titles, then the names, then the words of the titles.
    let firstName = phrases.firstIndex { $0.hasPrefix("Zork") }!
    let lastName = phrases.lastIndex { $0.hasPrefix("Zork") }!
    #expect(phrases[..<firstName].allSatisfy { !$0.hasPrefix("Zork") })
    #expect(phrases[firstName...lastName].allSatisfy { $0.hasPrefix("Zork") })
    #expect(phrases.firstIndex(of: "Story")! > lastName)
    #expect(phrases.first == "Story 0" || phrases.first == "Story")
    #expect(phrases.count <= SpeechVocabulary.maximumPhrases)
    #expect(Set(phrases.map { $0.lowercased() }).count == phrases.count)
  }

  @Test func titlesAndTheirWordsKeepToTheDocumentedHundredWhateverTheNamesTake() {
    let titles = (0..<470).map { "Tale \($0) of the Marvelous Word\($0 % 90) Gnome" }
    let (library, _) = libraryWithNames(300, extraTitles: titles)
    let phrases = SpeechVocabulary.phrases(for: library)
    let names = phrases.filter { $0.hasPrefix("Zork") }
    #expect(names.count == 300)
    #expect(phrases.count - names.count == SpeechVocabulary.titleAndWordBudget)
    #expect(phrases.count <= SpeechVocabulary.maximumPhrases)
    // Titles first, whole: names never push them out.
    #expect(phrases.prefix(SpeechVocabulary.titleSlots).allSatisfy { !$0.hasPrefix("Zork") })
  }

  @Test func theNameLimitAndTheCallerLimitAreHonoured() {
    let (library, _) = libraryWithNames(500)
    let phrases = SpeechVocabulary.phrases(for: library)
    #expect(phrases.filter { $0.hasPrefix("Zork") }.count == SpeechVocabulary.nameSlots)
    #expect(SpeechVocabulary.phrases(for: library, limit: 50).count == 50)
    // Titles come first even under a small limit.
    #expect(SpeechVocabulary.phrases(for: library, limit: 5).allSatisfy { $0.hasPrefix("Story") })
  }

  @Test func neverMoreThanTheLimitAndNoDuplicates() {
    let titles = (0..<470).map { "Story \($0) of the Marvelous Word\($0 % 90) Gnome" }
    let phrases = SpeechVocabulary.phrases(for: index(titles))
    #expect(phrases.count == SpeechVocabulary.titleAndWordBudget)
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
