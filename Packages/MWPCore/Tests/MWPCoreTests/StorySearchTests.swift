import Foundation
import Testing

@testable import MWPCore

@Suite struct StorySearchTests {
  /// Library order: Legends s1 (e1 "Doggy Days", e2 "The Big Doggy Dig", e3 "Don’t Wake the Fox",
  /// e4 "T-Rex Tea Party"), Legends s2 (e1 "Café Doggy", e2 "A Quiet Pond" with a description),
  /// then Tales s1 (e1 "Doggone It", e2 "Sleepy Little Dog").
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
    for quote in ["’", "'", "‘", "“", "”", "\""] {
      #expect(StorySearch.normalize("Don\(quote)t") == "dont", "quote \(quote)")
    }
    #expect(StorySearch.normalize("“Hello” world") == "hello world")
  }

  @Test func otherPunctuationSeparatesWords() {
    #expect(StorySearch.normalize("T-Rex") == "t rex")
    #expect(StorySearch.normalize("Fox & Hound: Part 2!") == "fox hound part 2")
    #expect(StorySearch.normalize("!!!") == "")
  }

  @Test func queriesMatchAcrossPunctuationAndDiacritics() {
    #expect(ids("dont") == ["l1-e3"])
    #expect(ids("DON’T") == ["l1-e3"])
    #expect(ids("t rex") == ["l1-e4"])
    #expect(ids("t-rex") == ["l1-e4"])
    #expect(ids("cafe") == ["l2-e1"])
    #expect(ids("café") == ["l2-e1"])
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

  @Test func emptyAndBlankQueriesReturnNothing() {
    #expect(ids("").isEmpty)
    #expect(ids("   ").isEmpty)
    #expect(ids("---").isEmpty)
    #expect(ids("’").isEmpty)
  }
}
