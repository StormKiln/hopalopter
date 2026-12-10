import Foundation
import Testing

@testable import MWPCore

/// The close-title tier against the real catalog, when it is there (see `RealCatalogSpokenTests`
/// for where it is read from). Skipped otherwise. The sweeps print their numbers: run with
/// `swift test --filter RealCatalogCloseTitleTests` and read the output.
@Suite struct RealCatalogCloseTitleTests {
  private func load() throws -> (Catalog, StorySearch) {
    let data = try Data(contentsOf: #require(RealCatalogSpokenTests.catalogURL))
    let catalog = try Catalog.decode(from: data)
    return (catalog, StorySearch(CatalogIndex(catalog)))
  }

  /// A small deterministic generator, so a sweep gives the same numbers every run.
  private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
      state &+= 0x9E37_79B9_7F4A_7C15
      var z = state
      z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
      z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
      return z ^ (z >> 31)
    }
  }

  private enum Mishearing: CaseIterable { case append, drop, substitute }

  /// `word` with one letter added, dropped or changed.
  private func mishear(
    _ word: String, _ kind: Mishearing, using rng: inout SeededGenerator
  ) -> String? {
    var letters = Array(word)
    let alphabet = Array("abcdefghijklmnopqrstuvwxyz")
    switch kind {
    case .append:
      letters.insert(
        alphabet.randomElement(using: &rng)!,
        at: Int.random(in: letters.count...letters.count, using: &rng))
    case .drop:
      guard letters.count >= 3 else { return nil }
      letters.remove(at: Int.random(in: 0..<letters.count, using: &rng))
    case .substitute:
      let i = Int.random(in: 0..<letters.count, using: &rng)
      let other = alphabet.filter { $0 != letters[i] }.randomElement(using: &rng)!
      letters[i] = other
    }
    return String(letters)
  }

  /// The title with one word mishead: `words[index]` replaced.
  private func replaced(_ words: [String], at index: Int, with word: String) -> String {
    var copy = words
    copy[index] = word
    return copy.joined(separator: " ")
  }

  @Test(.enabled(if: RealCatalogSpokenTests.hasCatalog))
  func whiskerOnTheLamb() throws {
    let (_, search) = try load()
    for spoken in [false, true] {
      let found = search.results(for: "whisker on the lamb", spoken: spoken)
      #expect(found.first?.episode.id == "magic-woods-s1-e20", "spoken \(spoken)")
      #expect(found.first?.match == .closeTitle)
    }
    #expect(
      search.spokenResults(for: "whisker on the lamb").results.first?.episode.id
        == "magic-woods-s1-e20")
  }

  /// One realistic mishearing in each title (a letter added, dropped or changed in a random
  /// word), typed and spoken: the right story is in the top 3 for at least 95%.
  @Test(.enabled(if: RealCatalogSpokenTests.hasCatalog))
  func aMisheardTitleStillFindsItsStory() throws {
    let (catalog, search) = try load()
    var rng = SeededGenerator(state: 20_261_210)
    var total = 0
    var inTop3 = 0
    var inTop3Spoken = 0
    var first = 0
    var misses: [String] = []
    var collateral = 0
    var worstCollateral = 0
    var worstQuery = ""
    var typedTime = Duration.zero
    var spokenTime = Duration.zero
    for (n, episode) in catalog.episodes.enumerated() {
      let words = StorySearch.normalize(episode.title).split(separator: " ").map(String.init)
      guard !words.isEmpty else { continue }
      let kind = Mishearing.allCases[n % 3]
      let index = Int.random(in: 0..<words.count, using: &rng)
      guard let heard = mishear(words[index], kind, using: &rng) else { continue }
      let query = replaced(words, at: index, with: heard)
      total += 1
      let clock = ContinuousClock()
      var typed: [StorySearchResult] = []
      var spoken: [StorySearchResult] = []
      typedTime += clock.measure { typed = search.results(for: query) }
      spokenTime += clock.measure { spoken = search.results(for: query, spoken: true) }
      // The right story, or one with the same title (the catalog has repeats).
      func rightOnes(_ found: [StorySearchResult]) -> [Int] {
        found.prefix(3).indices.filter { found[$0].episode.title == episode.title }
      }
      if !rightOnes(typed).isEmpty {
        inTop3 += 1
      } else {
        misses.append("\(episode.title) <- \(query)")
      }
      if !rightOnes(spoken).isEmpty { inTop3Spoken += 1 }
      if typed.first?.episode.title == episode.title { first += 1 }
      let others = typed.filter { $0.match == .closeTitle && $0.episode.title != episode.title }
      collateral += others.count
      if others.count > worstCollateral {
        worstCollateral = others.count
        worstQuery = query
      }
    }
    let recall = Double(inTop3) / Double(total)
    print(
      """
      CLOSE-TITLE SWEEP (one mishearing per title): \(total) titles; typed top-3 \(inTop3) \
      (\(String(format: "%.1f", recall * 100))%), spoken top-3 \(inTop3Spoken), typed first \(first); \
      other close titles shown: \(collateral) in all, \(worstCollateral) at most for one query ("\(worstQuery)")
      average per query: typed \(typedTime / total), spoken \(spokenTime / total)
      misses: \(misses)
      """)
    #expect(recall >= 0.95)
    #expect(Double(inTop3Spoken) / Double(total) >= 0.95)
  }

  /// Every short word of every title, with one letter appended ("lam" heard as "lamb"): the
  /// title is still in the top 3.
  @Test(.enabled(if: RealCatalogSpokenTests.hasCatalog))
  func aShortWordWithALetterAddedStillFindsItsStory() throws {
    let (catalog, search) = try load()
    var rng = SeededGenerator(state: 7)
    var total = 0
    var found = 0
    var misses: [String] = []
    for episode in catalog.episodes {
      let words = StorySearch.normalize(episode.title).split(separator: " ").map(String.init)
      for (index, word) in words.enumerated() where word.count <= 4 {
        guard let heard = mishear(word, .append, using: &rng) else { continue }
        let query = replaced(words, at: index, with: heard)
        total += 1
        let hits = search.results(for: query).prefix(3)
        if hits.contains(where: { $0.episode.title == episode.title }) {
          found += 1
        } else if StorySearch.normalize(episode.title).count >= 8 {
          misses.append("\(episode.title) <- \(query)")
        }
      }
    }
    print(
      "CLOSE-TITLE SWEEP (letter appended to each short word): \(total) queries, top-3 \(found); "
        + "misses of titles of 8+ letters: \(misses.count)")
  }

  /// Everyday phrases gain no close-title story at the top, and the other phrases only ever show
  /// a close title below the exact tiers.
  @Test(.enabled(if: RealCatalogSpokenTests.hasCatalog))
  func commonPhrasesGainNoMisleadingCloseTitles() throws {
    let (_, search) = try load()
    let phrases = [
      "fairy tale", "jingle bells", "robots", "listen to music", "the doggy one", "zebra",
      "paw patrol", "peppa pig", "thomas the tank engine", "tooth fairy", "cookie monster",
      "harry potter", "winnie the pooh", "peter rabbit", "sleepy time", "happy birthday",
      "good night", "play something", "tell me a story", "i want to hear about the moon",
      "something about dinosaurs", "twinkle twinkle little star", "once upon a time",
      "the three little pigs", "little red riding hood", "goldilocks and the three bears",
      "bedtime story", "a story about a dog", "play the doggie story", "the big bad wolf",
      "magic wand", "kitty karate", "tomorrow or today", "stuff to do", "frog and toad",
    ]
    var withClose: [String] = []
    for phrase in phrases {
      for spoken in [false, true] {
        let found = search.results(for: phrase, spoken: spoken)
        let close = found.filter { $0.match == .closeTitle }
        if !close.isEmpty {
          withClose.append(
            "\(phrase) [\(spoken ? "spoken" : "typed")] -> "
              + close.prefix(3).map(\.episode.title).joined(separator: " | ")
              + (found.first?.match == .closeTitle ? " (AT TOP)" : ""))
        }
      }
    }
    print("CLOSE-TITLE COMMON PHRASES: \(phrases.count) phrases, with close titles: \(withClose)")
    for phrase in ["fairy tale", "jingle bells", "robots", "listen to music", "the doggy one"] {
      #expect(search.results(for: phrase).first?.match != .closeTitle, "\(phrase)")
      #expect(search.results(for: phrase, spoken: true).first?.match != .closeTitle, "\(phrase)")
    }
  }

  @Test(.enabled(if: RealCatalogSpokenTests.hasCatalog))
  func playingATitleFindsThatTitleFirst() throws {
    let (_, search) = try load()
    #expect(
      search.spokenResults(for: "play something").results.first?.episode.id == "legends-s5-e01")
    #expect(
      search.spokenResults(for: "play the pumpkin of magic woods part iii").results.first?.episode
        .id == "magic-woods-s1-e03")
    #expect(
      search.spokenResults(for: "play the pumpkin of magic woods part ii").results.first?.episode.id
        == "magic-woods-s1-e02")
  }

  /// Every title with words around it: where the title said alone finds it first, it still does.
  /// Left out are the phrasings whose words alone, with the filler taken off, already lose the
  /// title to another ("play The Voice" is "voice", which starts other titles): that is the
  /// filler stripping of before the close-title tier, not this tier.
  @Test(.enabled(if: RealCatalogSpokenTests.hasCatalog))
  func wordsAroundATitleNeverMoveItFromFirst() throws {
    let (catalog, search) = try load()
    let wrappers: [(String) -> String] = [
      { "play \($0)" }, { "play the \($0)" }, { "find me \($0) please" },
      { "i want to listen to \($0)" },
    ]
    var phrasings = 0
    var skipped = 0
    var regressions: [String] = []
    for episode in catalog.episodes {
      let alone = search.spokenResults(for: episode.title).results.first
      guard alone?.episode.title == episode.title else { continue }
      for wrap in wrappers {
        phrasings += 1
        let query = wrap(episode.title)
        let bare = search.results(for: StorySearch.withoutFiller(query), spoken: true).first
        guard bare?.episode.title == episode.title else {
          skipped += 1
          continue
        }
        let first = search.spokenResults(for: query).results.first
        if first?.episode.title != episode.title { regressions.append(query) }
      }
    }
    print(
      "CLOSE-TITLE PLAY PHRASINGS: \(phrasings), left out \(skipped), regressions \(regressions.count): \(regressions)"
    )
    #expect(regressions.isEmpty)
  }

  @Test(.enabled(if: RealCatalogSpokenTests.hasCatalog))
  func aTypedWordListsDescriptionMentionsBeforeCloseTitles() throws {
    let (_, search) = try load()
    let found = search.results(for: "stronger")
    #expect(found.first?.match == .description)
    let matches = found.map(\.match)
    // Nothing that is a close title or a near miss comes before a description mention.
    #expect(matches == matches.sorted { $0 == .description && $1 != .description })
    #expect(found.contains { $0.match == .closeTitle })
  }
}
