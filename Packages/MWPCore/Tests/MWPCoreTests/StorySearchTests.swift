import Foundation
import Testing

@testable import MWPCore

@Suite struct StorySearchTests {
  /// Library order: Legends s1 (e1 "Doggy Days", e2 "The Big Doggy Dig", e3 "Don’t Wake the Fox",
  /// e4 "T-Rex Tea Party"), Legends s2 (e1 "Café Doggy", e2 "A Quiet Pond" with a description),
  /// then Tales s1 (e1 "Doggone It", e2 "Sleepy Little Dog", e3 "Roo-Roo", e4 "A Rabid,
  /// Meat-Eating Brontosaurus Rex!", e5 "Æsop and Søren’s Cœur", e6 "The Robot Dance", e7 "The Owl’s Hat").
  private func makeSearch() -> StorySearch {
    func ep(
      _ id: String, _ season: String, _ n: Int, _ title: String, description: String? = nil
    ) -> Episode {
      Episode(
        id: id, seasonId: season, number: n, title: title, description: description,
        durationSec: 60, audioPath: "\(id).m4a", format: .m4a, sizeBytes: 1, sha256: "x",
        order: n)
    }
    let catalog = Catalog(
      version: 1,
      collections: [
        StoryCollection(id: "tales", title: "Tales", order: 2),
        StoryCollection(id: "legends", title: "Legends", order: 1),
      ],
      seasons: [
        Season(id: "l1", collectionId: "legends", number: 1, title: "S1", order: 1, sizeBytes: 1),
        Season(id: "l2", collectionId: "legends", number: 2, title: "S2", order: 2, sizeBytes: 1),
        Season(id: "t1", collectionId: "tales", number: 1, title: "S1", order: 1, sizeBytes: 1),
      ],
      episodes: [
        ep("t1-e2", "t1", 2, "Sleepy Little Dog"),
        ep("l2-e2", "l2", 2, "A Quiet Pond", description: "Where the doggy drinks at dusk."),
        ep("l1-e4", "l1", 4, "T-Rex Tea Party"),
        ep("l1-e1", "l1", 1, "Doggy Days"),
        ep("l1-e3", "l1", 3, "Don’t Wake the Fox"),
        ep("l1-e2", "l1", 2, "The Big Doggy Dig"),
        ep("l2-e1", "l2", 1, "Café Doggy"),
        ep("t1-e1", "t1", 1, "Doggone It"),
        ep("t1-e3", "t1", 3, "Roo-Roo"),
        ep("t1-e4", "t1", 4, "A Rabid, Meat-Eating Brontosaurus Rex!"),
        ep("t1-e5", "t1", 5, "Æsop and Søren’s Cœur"),
        ep("t1-e6", "t1", 6, "The Robot Dance"),
        ep("t1-e7", "t1", 7, "The Owl’s Hat"),
      ])
    return StorySearch(CatalogIndex(catalog))
  }

  private func ids(_ query: String) -> [String] {
    makeSearch().results(for: query).map(\.episode.id)
  }

  // MARK: Normalisation

  @Test func normalisesCaseDiacriticsAndWhitespace() {
    #expect(StorySearch.normalize("  CAFÉ   Crème ") == "cafe creme")
    #expect(StorySearch.normalize("Zoë") == "zoe")
  }

  @Test func apostrophesAndQuotesAreDropped() {
    // Every variant in the set: straight, curly, low and reversed, modifier letters
    // (U+02B9 to U+02BD), primes (U+2032 to U+2037), the Hebrew geresh, grave and acute.
    let variants =
      "'\u{2019}\u{2018}\u{201A}\u{201B}`\u{00B4}\"\u{201C}\u{201D}\u{201E}\u{201F}"
      + "\u{02B9}\u{02BA}\u{02BB}\u{02BC}\u{02BD}\u{05F3}"
      + "\u{2032}\u{2033}\u{2034}\u{2035}\u{2036}\u{2037}"
    #expect(variants.unicodeScalars.count == 24)
    for quote in variants.unicodeScalars {
      #expect(StorySearch.normalize("Don\(quote)t") == "dont", "U+\(quote.value)")
      #expect(StorySearch.normalize("\(quote)Hello\(quote) world") == "hello world")
    }
    #expect(StorySearch.normalize("“Hello” world") == "hello world")
  }

  @Test func ligaturesAndSlashedLettersFold() {
    #expect(StorySearch.normalize("Æsop") == "aesop")
    #expect(StorySearch.normalize("Søren") == "soren")
    #expect(StorySearch.normalize("CŒUR") == "coeur")
  }

  @Test func otherPunctuationSeparatesWords() {
    #expect(StorySearch.normalize("T-Rex") == "t rex")
    #expect(StorySearch.normalize("Fox & Hound: Part 2!") == "fox hound part 2")
    #expect(StorySearch.normalize("!!!") == "")
  }

  @Test func queriesMatchAcrossPunctuationAndDiacritics() {
    #expect(ids("dont") == ["l1-e3"])
    #expect(ids("DON’T") == ["l1-e3"])
    // T-Rex Tea Party first (title prefix), then the Brontosaurus Rex ("t" and "rex" are in it).
    #expect(ids("t rex") == ["l1-e4", "t1-e4"])
    #expect(ids("t-rex") == ["l1-e4", "t1-e4"])
    #expect(ids("cafe") == ["l2-e1"])
    #expect(ids("café") == ["l2-e1"])
  }

  @Test func foldedQueriesFindLigatureTitles() {
    #expect(ids("aesop") == ["t1-e5"])
    #expect(ids("soren coeur") == ["t1-e5"])
    #expect(ids("Æsop") == ["t1-e5"])
  }

  // MARK: Hyphen-joined queries

  @Test func joinedQueriesFindHyphenatedTitles() {
    #expect(ids("trex") == ["l1-e4"])
    #expect(ids("rooroo") == ["t1-e3"])
    #expect(ids("meateating") == ["t1-e4"])
    #expect(makeSearch().results(for: "trex").first?.match == .titlePrefix)
    #expect(makeSearch().results(for: "rooroo").first?.match == .titlePrefix)
    #expect(makeSearch().results(for: "meateating").first?.match == .titleWord)
  }

  @Test func joiningDoesNotReachAcrossRealWordBreaks() {
    #expect(ids("hero").isEmpty)  // "The Robot Dance"
    #expect(ids("arab").isEmpty)  // "A Rabid, ..."
    #expect(ids("theo").isEmpty)  // "The Owl’s Hat"
    #expect(ids("thero").isEmpty)
    #expect(ids("sleepylittledog").isEmpty)  // spaced words stay apart too
    // Only one missing space is forgiven, and as a close title, not a word match.
    #expect(makeSearch().results(for: "sleepylittle").map(\.match) == [.closeTitle])
    // Only a title's own joined words count.
    #expect(ids("rexteaparty").isEmpty)
    #expect(ids("trex") == ["l1-e4"])
  }

  @Test func joinedQueriesStillFindTheSpacedAndHyphenatedForms() {
    #expect(ids("roo roo") == ["t1-e3"])
    #expect(ids("roo-roo") == ["t1-e3"])
    #expect(ids("meat eating") == ["t1-e4"])
  }

  // MARK: Matching and ranking

  @Test func doggyFindsEveryDoggyTitleInLibraryOrder() {
    // Prefix first (Doggy Days), then word-prefix (Big Doggy Dig, Café Doggy), then the
    // description-only match last. "Doggone" and "Dog" do not contain "doggy".
    #expect(ids("doggy") == ["l1-e1", "l1-e2", "l2-e1", "l2-e2"])
  }

  @Test func ranksPrefixThenWordThenSubstringThenDescription() {
    let s = StorySearch(
      CatalogIndex(
        Catalog(
          version: 1,
          collections: [StoryCollection(id: "c", title: "C", order: 1)],
          seasons: [
            Season(id: "s", collectionId: "c", number: 1, title: "S", order: 1, sizeBytes: 1)
          ],
          episodes: [
            .init(
              id: "desc", seasonId: "s", number: 1, title: "Unrelated", description: "a lantern",
              durationSec: 1, audioPath: "a", format: .m4a, sizeBytes: 1, sha256: "x", order: 1),
            .init(
              id: "sub", seasonId: "s", number: 2, title: "Moonlantern", durationSec: 1,
              audioPath: "a", format: .m4a, sizeBytes: 1, sha256: "x", order: 2),
            .init(
              id: "word", seasonId: "s", number: 3, title: "The Lantern Path", durationSec: 1,
              audioPath: "a", format: .m4a, sizeBytes: 1, sha256: "x", order: 3),
            .init(
              id: "prefix", seasonId: "s", number: 4, title: "Lantern Night", durationSec: 1,
              audioPath: "a", format: .m4a, sizeBytes: 1, sha256: "x", order: 4),
          ])))
    #expect(s.results(for: "lantern").map(\.episode.id) == ["prefix", "word", "sub", "desc"])
    #expect(
      s.results(for: "lantern").map(\.match) == [
        .titlePrefix, .titleWord, .titleSubstring, .description,
      ])
  }

  @Test func tiesBreakByLibraryOrder() {
    // Collection order (legends before tales) beats the catalog array order and ids:
    // prefix (Doggy Days, Doggone It), word (Big Doggy Dig, Cafe Doggy, Sleepy Little Dog),
    // then the description-only match.
    #expect(ids("dog") == ["l1-e1", "t1-e1", "l1-e2", "l2-e1", "t1-e2", "l2-e2"])
  }

  @Test func resultCarriesSeasonAndCollection() throws {
    let hit = try #require(makeSearch().results(for: "tea party").first)
    #expect(hit.episode.id == "l1-e4")
    #expect(hit.season.id == "l1")
    #expect(hit.collection.id == "legends")
  }

  // MARK: Multi-word

  @Test func allWordsMustMatchInAnyOrder() {
    #expect(ids("fox wake") == ["l1-e3"])
    #expect(ids("wake fox") == ["l1-e3"])
    #expect(ids("big dig") == ["l1-e2"])
    #expect(ids("dig big") == ["l1-e2"])
    #expect(ids("doggy fox").isEmpty)
    // "Noon at the Pond" and "A Good Mood" are one edit from "moon": they stay out when
    // "The Moon Pie" matches it exactly.
    let neighbours = makeSearch(titles: ["Noon at the Pond", "The Moon Pie", "A Good Mood"])
    #expect(neighbours.results(for: "moon").map(\.episode.id) == ["e2"])
    #expect(neighbours.results(for: "noon").map(\.episode.id) == ["e1"])
  }

  @Test func multiWordPhrasePrefixOutranksScatteredWords() {
    #expect(makeSearch().results(for: "the big").first?.match == .titlePrefix)
    #expect(makeSearch().results(for: "dig big").first?.match == .titleWord)
  }

  @Test func wordsMaySplitBetweenTitleAndDescription() {
    let hits = makeSearch().results(for: "quiet doggy")
    #expect(hits.map(\.episode.id) == ["l2-e2"])
    #expect(hits.first?.match == .description)
  }

  // MARK: Edge cases

  @Test func noResults() {
    #expect(ids("zebra").isEmpty)
  }

  @Test func aVeryLongQueryIsFine() {
    // The same word thousands of times asks for what the word alone asks for.
    #expect(ids(String(repeating: "doggy ", count: 5_000)) == ids("doggy"))
    #expect(ids(String(repeating: "x", count: 100_000)).isEmpty)
    // But a long query that is a real title still finds it.
    #expect(ids("A Rabid, Meat-Eating Brontosaurus Rex!") == ["t1-e4"])
  }

  @Test func emptyAndBlankQueriesReturnNothing() {
    #expect(ids("").isEmpty)
    #expect(ids("   ").isEmpty)
    #expect(ids("---").isEmpty)
    #expect(ids("’").isEmpty)
  }

  // MARK: Spelling-tolerant tier

  private func makeSearch(titles: [String]) -> StorySearch {
    let episodes = titles.enumerated().map { i, title in
      Episode(
        id: "e\(i + 1)", seasonId: "s", number: i + 1, title: title, durationSec: 60,
        audioPath: "a.m4a", format: .m4a, sizeBytes: 1, sha256: "x", order: i + 1)
    }
    return StorySearch(
      CatalogIndex(
        Catalog(
          version: 1, collections: [StoryCollection(id: "c", title: "C", order: 1)],
          seasons: [
            Season(id: "s", collectionId: "c", number: 1, title: "S", order: 1, sizeBytes: 1)
          ],
          episodes: episodes)))
  }

  /// e1 Doggie Falls in Love, e2 Doggie’s Magic Wand, e3 The Pumpkin Patch, e4 Sleepy Dog,
  /// e5 Dogs in Space, e6 The Magnificent Elephant, e7 Doggone It, e8 The Rabbit Hole.
  private func tolerantIds(_ query: String) -> [String] {
    makeSearch(titles: [
      "Doggie Falls in Love", "Doggie’s Magic Wand", "The Pumpkin Patch", "Sleepy Dog",
      "Dogs in Space", "The Magnificent Elephant", "Doggone It", "The Rabbit Hole",
    ]).results(for: query).map(\.episode.id)
  }

  @Test func doggyFindsTheDoggieStories() {
    // y, ie and ey endings fold together, and so do the plural and possessive s
    // ("Doggie’s" normalises to "doggies").
    #expect(tolerantIds("doggy") == ["e1", "e2"])
    #expect(tolerantIds("doggey") == ["e1", "e2"])
    // "doggies" is exactly in e2 ("Doggie’s"), so the spelling tier stays out of it: no e1.
    #expect(tolerantIds("doggies") == ["e2"])
    // "doggie" is the start of both titles' words: those are exact matches, not tolerant ones.
    #expect(tolerantIds("doggie") == ["e1", "e2"])
  }

  @Test func theSpellingTierIsLastAndOnlyForWhenNothingMatchesExactly() {
    #expect(StorySearchMatch.allCases.last == .spelling)
    #expect(StorySearchMatch.spelling > StorySearchMatch.description)
    // "Pumkin Pie" matches "pumkin" exactly (a title prefix): the near miss "Pumpkin" is left out.
    let hits = makeSearch(titles: ["The Pumpkin Patch", "Pumkin Pie"]).results(for: "pumkin")
    #expect(hits.map(\.episode.id) == ["e2"])
    #expect(hits.map(\.match) == [.titlePrefix])
    // With nothing exact, every near miss is a spelling hit, in library order.
    let near = makeSearch(titles: ["The Pumpkin Patch", "Pumpkin Galore", "Unrelated"])
    #expect(near.results(for: "pumkin").map(\.episode.id) == ["e1", "e2"])
    #expect(near.results(for: "pumkin").map(\.match) == [.spelling, .spelling])
  }

  /// A search over `(title, description)` pairs: e1, e2, ...
  private func makeSearch(stories: [(title: String, description: String?)]) -> StorySearch {
    let episodes = stories.enumerated().map { i, story in
      Episode(
        id: "e\(i + 1)", seasonId: "s", number: i + 1, title: story.title,
        description: story.description, durationSec: 60, audioPath: "a.m4a", format: .m4a,
        sizeBytes: 1, sha256: "x", order: i + 1)
    }
    return StorySearch(
      CatalogIndex(
        Catalog(
          version: 1, collections: [StoryCollection(id: "c", title: "C", order: 1)],
          seasons: [
            Season(id: "s", collectionId: "c", number: 1, title: "S", order: 1, sizeBytes: 1)
          ],
          episodes: episodes)))
  }

  @Test func aDescriptionMentionDoesNotHideTheSpellingNeighbours() {
    // "doggy" is only in the third story's description: the Doggie titles are still found.
    let search = makeSearch(stories: [
      ("Doggie Falls in Love", nil), ("Doggie’s Magic Wand", nil),
      ("The Quiet Pond", "Where the doggy drinks at dusk."),
    ])
    // Spoken: the near misses come first.
    let spoken = search.results(for: "doggy", spoken: true)
    #expect(spoken.map(\.episode.id) == ["e1", "e2", "e3"])
    #expect(spoken.map(\.match) == [.spelling, .spelling, .description])
    // Typed: the description mention keeps its place above them.
    let typed = search.results(for: "doggy")
    #expect(typed.map(\.episode.id) == ["e3", "e1", "e2"])
    #expect(typed.map(\.match) == [.description, .spelling, .spelling])
    // A title that matches exactly still keeps the near misses out, either way.
    #expect(search.results(for: "doggie").map(\.episode.id) == ["e1", "e2"])
    #expect(search.results(for: "doggie", spoken: true).map(\.episode.id) == ["e1", "e2"])
  }

  @Test func typedNearMissesRankBelowADescriptionMentionAndSpokenOnesAbove() {
    let search = makeSearch(stories: [
      ("The Lake", nil), ("Bake Day", nil), ("The Bear Cave", nil),
      ("Badger’s Birthday", "Badger bakes a cake."),
    ])
    #expect(search.results(for: "cake").map(\.episode.id) == ["e4", "e1", "e2", "e3"])
    let spoken = search.results(for: "cake", spoken: true)
    #expect(spoken.map(\.episode.id) == ["e1", "e2", "e3", "e4"])
    // Title-level exact matches lead either way.
    #expect(search.results(for: "bake", spoken: true).first?.episode.id == "e2")
    #expect(search.results(for: "bake").first?.episode.id == "e2")
  }

  @Test func aTrailingSIsSetAsideOnlyForPossessivesAndLongerWords() {
    let search = makeSearch(titles: [
      "The Badger’s Hat", "Rabbit Hole", "Glass Slipper", "Two Badgers", "Bob’s Boat",
    ])
    #expect(search.results(for: "bager").map(\.episode.id) == ["e1", "e4"])
    #expect(search.results(for: "badgrs").map(\.episode.id) == ["e1", "e4"])
    // "glass" is not "glas" plus an s: "glad" is not a near miss of it.
    #expect(search.results(for: "glad").isEmpty)
    #expect(search.results(for: "glas").map(\.episode.id) == ["e3"])  // a prefix, not a near miss
    // A possessive may be short: "Bob’s" is "bob" plus s, and "bobs" was always fine.
    #expect(search.results(for: "bobs").map(\.episode.id) == ["e5"])
  }

  @Test func aWordThatMatchesExactlyBringsNoNeighbours() {
    // Each of these has one-edit neighbours in the library: "Noon", "Mood", "Lake", "Bake".
    let search = makeSearch(titles: [
      "Noon at the Pond", "The Moon Pie", "A Good Mood", "Cake for Tea", "The Lake", "Bake Day",
    ])
    #expect(search.results(for: "moon").map(\.episode.id) == ["e2"])
    #expect(search.results(for: "cake").map(\.episode.id) == ["e4"])
    // Nothing is exactly "moom": now the near misses appear (nothing exact to prefer).
    #expect(search.results(for: "moom").map(\.episode.id) == ["e2", "e3"])
    #expect(search.results(for: "mood").map(\.episode.id) == ["e3"])
    #expect(search.results(for: "bakes").map(\.episode.id) == ["e6"])
  }

  @Test func aMissingWrongOrSwappedLetterIsForgiven() {
    #expect(tolerantIds("pumkin") == ["e3"])  // one letter missing
    #expect(tolerantIds("pumpkn") == ["e3"])
    #expect(tolerantIds("pumpkim") == ["e3"])  // one letter wrong
    #expect(tolerantIds("pumpkni") == ["e3"])  // two letters swapped
    #expect(tolerantIds("rabit") == ["e8"])  // 5 letters: one edit is allowed
  }

  @Test func longWordsAllowTwoEdits() {
    // 7 letters or more: two edits.
    #expect(tolerantIds("elefant") == ["e6"])  // "elephant": f for p, and h missing
    #expect(tolerantIds("magnifasent") == ["e6"])  // two letters wrong
    #expect(tolerantIds("pmpkin") == ["e3"])  // 6 letters, one edit
    // Fewer than 7 letters: one edit only.
    #expect(tolerantIds("pumkim").isEmpty)  // 6 letters, two edits from "pumpkin"
    #expect(tolerantIds("pumkn").isEmpty)  // 5 letters, two edits
  }

  @Test func shortQueryWordsMustMatchExactly() {
    #expect(tolerantIds("dag").isEmpty)  // 3 letters: not "dog"
    #expect(tolerantIds("wnd").isEmpty)  // not "wand"
    // The exact tiers are unchanged: a short word still matches by prefix.
    #expect(tolerantIds("wan") == ["e2"])
    #expect(tolerantIds("hol") == ["e8"])
  }

  @Test func shortTitleWordsMustMatchExactly() {
    // "doggy" never matches the 3-letter "dog" ("Sleepy Dog"), and "dogs" is two edits away
    // (their folded forms "dogg" and "dog" differ too).
    #expect(!tolerantIds("doggy").contains("e4"))
    #expect(!tolerantIds("doggy").contains("e5"))
    #expect(tolerantIds("dogs") == ["e5"])
  }

  @Test func everyWordMustMatchExactlyOrTolerantly() {
    #expect(tolerantIds("doggy love") == ["e1"])  // tolerant, then exact
    #expect(tolerantIds("love doggy") == ["e1"])
    #expect(tolerantIds("doggy wand") == ["e2"])
    #expect(tolerantIds("doggy hole").isEmpty)  // no story has both
    #expect(tolerantIds("pumkin patch") == ["e3"])
    #expect(tolerantIds("pumkin xyz").isEmpty)
    // A short word beside a tolerant one is exact: "in" is in "Falls in Love".
    #expect(tolerantIds("doggy in") == ["e1"])
    #expect(tolerantIds("doggy im").isEmpty)
    // The same misspelt word twice is one word.
    #expect(tolerantIds("pumkin pumkin") == ["e3"])
  }

  @Test func tolerantMatchingIgnoresCaseAndPunctuation() {
    #expect(tolerantIds("DOGGY!") == ["e1", "e2"])
    #expect(tolerantIds("  Pumkin,  ") == ["e3"])
  }

  @Test func exactQueriesGainNoNoise() {
    // The negative cases from above, with the tolerant tier on: still nothing.
    for query in ["theo", "hero", "arab", "thero", "zebra", "sleepylittledog", "rexteaparty"] {
      #expect(ids(query).isEmpty, "\(query)")
    }
    // And exact queries return what they did, in the same order.
    #expect(ids("doggy") == ["l1-e1", "l1-e2", "l2-e1", "l2-e2"])
    #expect(ids("dog") == ["l1-e1", "t1-e1", "l1-e2", "l2-e1", "t1-e2", "l2-e2"])
    #expect(ids("dont") == ["l1-e3"])
    #expect(ids("trex") == ["l1-e4"])
    #expect(ids("doggy fox").isEmpty)
    // "Noon at the Pond" and "A Good Mood" are one edit from "moon": they stay out when
    // "The Moon Pie" matches it exactly.
    let neighbours = makeSearch(titles: ["Noon at the Pond", "The Moon Pie", "A Good Mood"])
    #expect(neighbours.results(for: "moon").map(\.episode.id) == ["e2"])
    #expect(neighbours.results(for: "noon").map(\.episode.id) == ["e1"])
  }

  @Test func aTolerantQueryAgainstTheWholeLibraryIsFast() {
    // About 470 stories, as the real library: the words are folded when the search is built.
    let words = ["lantern", "meadow", "pumpkin", "doggie", "elephant", "river", "castle", "moon"]
    let titles = (0..<470).map { i in
      "The \(words[i % 8].capitalized) and the \(words[(i / 8) % 8].capitalized) \(i)"
    }
    let search = makeSearch(titles: titles)
    // Best of five rounds: on a shared CI runner, one round can stall behind other suites
    // running in parallel. A slow algorithm is slow in every round, so the fastest still
    // catches a real regression.
    let queries = ["pumkin", "elefant moon", "lantren meadw", "zzzzzz", "pumkin lantren castel"]
    let rounds = (0..<5).map { _ in
      ContinuousClock().measure {
        for query in queries {
          _ = search.results(for: query)
        }
      }
    }
    #expect(rounds.min()! < .milliseconds(500), "rounds: \(rounds)")
    #expect(!search.results(for: "pumkin").isEmpty)
    #expect(search.results(for: "zzzzzz").isEmpty)
  }
}
