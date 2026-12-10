import Foundation
import Testing

@testable import MWPCore

/// The phrase-level near-match tier (`StorySearchMatch.closeTitle`): a whole query a few letters
/// from a whole title, or from the start of one.
@Suite struct CloseTitleSearchTests {
  /// A search over `(title, description)` pairs: e1, e2, ...
  private func makeSearch(_ stories: [(title: String, description: String?)]) -> StorySearch {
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

  /// e1 Whisker on the Lam, e2 The Cat and the Fiddle, e3 The Magnificent Elephant Parade,
  /// e4 To Morrow Land, e5 A Quiet Pond, e6 Cat Naps, e7 Lam Chops.
  private func library(lambIn description: String? = nil) -> StorySearch {
    makeSearch([
      ("Whisker on the Lam", nil), ("The Cat and the Fiddle", nil),
      ("The Magnificent Elephant Parade", description), ("To Morrow Land", nil),
      ("A Quiet Pond", nil), ("Cat Naps", nil), ("Lam Chops", nil),
    ])
  }

  private func ids(_ search: StorySearch, _ query: String, spoken: Bool = false) -> [String] {
    search.results(for: query, spoken: spoken).map(\.episode.id)
  }

  @Test func budgetScalesWithLength() {
    let budgets = [0, 7, 8, 15, 16, 24, 25, 33, 34, 50].map(StorySearch.closeTitleBudget)
    #expect(budgets == [0, 0, 1, 1, 2, 2, 3, 3, 4, 6])
  }

  @Test func aPunWithAnExtraLetterFindsItsTitleFirst() {
    let search = library()
    for spoken in [false, true] {
      let found = search.results(for: "whisker on the lamb", spoken: spoken)
      #expect(found.first?.episode.id == "e1", "spoken \(spoken)")
      #expect(found.first?.match == .closeTitle)
    }
    #expect(ids(search, "Whisker on the Lamb!") == ["e1"])
    #expect(search.spokenResults(for: "whisker on the lamb").results.first?.episode.id == "e1")
  }

  @Test func aDescriptionThatMentionsTheWordDoesNotHideIt() {
    let search = makeSearch([
      ("Whisker on the Lam", nil),
      ("Mary’s Day", "Mary had a little lamb and a whisker on the hat."),
      ("The Farm", "A lamb sits on the fence, the whisker of a cat."),
    ])
    // "lamb" and every other word is in the description of the third story, "whisker on the" in
    // the second: the close title stays first, then the description hit.
    let typed = search.results(for: "whisker on the lamb")
    #expect(typed.map(\.episode.id).first == "e1")
    #expect(typed.first?.match == .closeTitle)
    let spoken = search.results(for: "whisker on the lamb", spoken: true)
    #expect(spoken.first?.episode.id == "e1")
    #expect(spoken.first?.match == .closeTitle)
    // A story that is both a description hit and a close title is listed once, as the close title.
    let both = makeSearch([("Whisker on the Lam", "Not a lamb: a whisker on the lamb.")])
    #expect(both.results(for: "whisker on the lamb").map(\.match) == [.closeTitle])
  }

  @Test func aPartOfTheTitleStillMatchesWhenSlightlyOff() {
    let search = library()
    // Exactly the start is a prefix match, not a close one.
    #expect(search.results(for: "whisker on the la").map(\.match) == [.titlePrefix])
    // A typo in the part typed, and a part that stops short of the end.
    for query in ["whiskr on the la", "wisker on the lamb", "whisker on teh la"] {
      #expect(ids(search, query) == ["e1"], "\(query)")
      #expect(search.results(for: query).first?.match == .closeTitle, "\(query)")
    }
  }

  @Test func oneLetterTypoInALongTitle() {
    let search = library()
    for query in [
      "the magnificent elephent parade", "the magnifcent elephant parade",
      "the magnificent elephant paraed", "magnificent elephent parade",
    ] {
      #expect(ids(search, query) == ["e3"], "\(query)")
    }
    // Two edits are within the budget of a 24-character query.
    #expect(ids(search, "magnifcent elephent parade") == ["e3"])
    #expect(ids(search, "magnifcant elephent parade") == ["e3"])
    #expect(ids(search, "xxgnificxxt elxphxnt parade").isEmpty)
  }

  @Test func wordBreaksCountAsOneEditOrNone() {
    let search = library()
    #expect(search.results(for: "tomorrow land").map(\.match) == [.closeTitle])
    #expect(ids(search, "tomorrow land") == ["e4"])
    #expect(ids(search, "to morrowland") == ["e4"])
    // Two edits are over the budget of a 12-character query; run together far from a title.
    #expect(ids(search, "tomorow land").isEmpty)
    #expect(ids(search, "whiskeronthelamb").isEmpty)
  }

  @Test func aLeadingArticleMayBeLeftOut() {
    let search = library()
    #expect(ids(search, "quiet pone") == ["e5"])
    #expect(ids(search, "magnificent elephant paradee") == ["e3"])
  }

  @Test func shortQueriesAreNotFuzzed() {
    let search = library()
    // 3 and 7 letters: left to the other tiers, which find nothing here.
    #expect(ids(search, "cot").isEmpty)
    #expect(ids(search, "lamb").isEmpty)
    #expect(ids(search, "catnop").isEmpty)
    #expect(ids(search, "cat nap").map { $0 } == ["e6"])  // exact prefix, as before
    #expect(search.results(for: "cat nop").isEmpty)
    // "lam" is a whole word of two titles and an exact match: no close titles join it.
    #expect(ids(search, "lam") == ["e7", "e1"])
    #expect(search.results(for: "lam").allSatisfy { $0.match != .closeTitle })
  }

  @Test func unrelatedQueriesAreNotDraggedIn() {
    let search = library()
    for query in [
      "purple dinosaur dance", "the cat and the dog", "elephants in space", "bedtime story",
      "whiskey on the rocks", "magic kingdom",
    ] {
      #expect(search.results(for: query).allSatisfy { $0.match != .closeTitle }, "\(query)")
    }
  }

  @Test func anExactTitleBringsNoCloseTitles() {
    let search = makeSearch([("Whisker on the Lam", nil), ("Whisker on the Lamp", nil)])
    // "lamp" and "lam" both start with... only "Lamp" is exact for "whisker on the lamp".
    let found = search.results(for: "whisker on the lamp")
    #expect(found.map(\.episode.id) == ["e2"])
    #expect(found.map(\.match) == [.titlePrefix])
  }

  @Test func aSpokenQueryIsAlsoTriedWithoutTheWordsAroundTheTitle() {
    let search = library()
    for heard in [
      "play whisker on the lamb", "play whisker on the lamb please",
      "i want to listen to whisker on the lamb", "whisker on the lamb story",
    ] {
      let found = search.results(for: heard, spoken: true)
      #expect(found.first?.episode.id == "e1", "\(heard)")
      #expect(found.first?.match == .closeTitle, "\(heard)")
    }
    // Typed, the words around it are part of the query and nothing near matches.
    #expect(search.results(for: "play whisker on the lamb please").isEmpty)
    // Without any filler word: "find me magnificent elephent parade".
    #expect(ids(search, "find me the magnificent elephent parade story", spoken: true) == ["e3"])
    #expect(search.spokenResults(for: "play whisker on the lamb").results.first?.episode.id == "e1")
    #expect(
      search.spokenResults(for: "play whisker on the lamb").usedQuery == "play whisker on the lamb")
  }

  @Test func spokenResultsPreferAnExactTitleFromAnotherReading() {
    let search = makeSearch([("Whisker on the Lam", nil), ("Whisker on the Lamp", nil)])
    let found = search.spokenResults(
      for: "whisker on the lamb", alternatives: ["whisker on the lamp"])
    #expect(found.results.map(\.episode.id) == ["e2"])
    #expect(found.usedQuery == "whisker on the lamp")
    // With nothing exact in the alternatives, the close title of the heard words wins.
    let close = search.spokenResults(
      for: "whisker on the lamb", alternatives: ["wisker on the lamb"])
    #expect(close.results.first?.episode.id == "e1")
    #expect(close.usedQuery == "whisker on the lamb")
  }

  @Test func closeTitlesRankBelowExactTitleTiersAndAboveDescriptions() {
    #expect(StorySearchMatch.titleSubstring < .closeTitle)
    #expect(StorySearchMatch.closeTitle < .description)
    #expect(StorySearchMatch.closeTitle < .spelling)
  }

  /// A search over 470 titles, as the real library: every query still answers (the speed is
  /// measured against the real catalog, not asserted here: CI machines vary).
  @Test func aLargeLibraryIsSearchedWithEveryTierOn() {
    let words = ["lantern", "meadow", "pumpkin", "doggie", "elephant", "river", "castle", "moon"]
    let titles = (0..<470).map { i in
      "The \(words[i % 8].capitalized) and the \(words[(i / 8) % 8].capitalized) \(i)"
    }
    let search = makeSearch(titles.map { ($0, nil) })
    #expect(!search.results(for: "the lantern and the meadw 3").isEmpty)
    #expect(!search.results(for: "pumkin and the castel", spoken: true).isEmpty)
    #expect(search.results(for: "whisker on the lamb").isEmpty)
    #expect(search.results(for: "zzzzzzzzzzzzzzzzzzzzzzzz", spoken: true).isEmpty)
  }

  @Test func theNearestCloseTitleComesFirstWholeBeforeStartedThenLibraryOrder() {
    let search = makeSearch([
      ("The Pumpkin of Magic Woods (Part I)", nil), ("The Pumpkin of Magic Woods (Part II)", nil),
      ("The Pumpkin of Magic Woods (Part III)", nil),
    ])
    let query = "play the pumpkin of magic woods part iii"
    #expect(ids(search, query, spoken: true).first == "e3")
    #expect(search.spokenResults(for: query).results.first?.episode.id == "e3")
    // Near the whole title beats a title only started by the query.
    let started = makeSearch([
      ("Whisker on the Lamp Chops Today", nil), ("Whisker on the Lamp", nil),
    ])
    #expect(ids(started, "whisker on the lamb") == ["e2", "e1"])
  }

  @Test func playingAnExactTitleFindsItNotAFuzzyNeighbour() {
    let search = makeSearch([
      ("Some Things Are Better Left Unknown", nil), ("Something Far Away", nil),
    ])
    let found = search.spokenResults(for: "play something")
    #expect(found.results.first?.episode.id == "e2")
    #expect(found.usedQuery == "something")
    // What the heard words only nearly name is kept when the bare words name nothing exactly.
    #expect(search.spokenResults(for: "play whisker on the lamb").results.isEmpty)
    let pun = makeSearch([("Whisker on the Lam", nil)])
    #expect(pun.spokenResults(for: "play whisker on the lamb").results.first?.episode.id == "e1")
  }

  @Test func aTypedWordKeepsDescriptionMentionsAboveCloseTitles() {
    let search = makeSearch([
      ("Stranger Things Happen", nil), ("A Strong Day", "He grew stronger every day."),
    ])
    let typed = search.results(for: "stronger")
    #expect(typed.map(\.episode.id) == ["e2", "e1"])
    #expect(typed.map(\.match) == [.description, .closeTitle])
    // Spoken, a near miss leads, as for the spelling tier.
    #expect(ids(search, "stronger", spoken: true) == ["e1", "e2"])
  }

  @Test func halfATypedWordDoesNotPullInATitleByItsStart() {
    let search = makeSearch([("Bunny Falls in Love", nil)])
    #expect(search.results(for: "bunny ma").isEmpty)
    #expect(search.results(for: "bunny mal").map(\.match) == [.closeTitle])
    // The whole title is still compared: a short last word is fine when it ends the title.
    let whole = makeSearch([("Whisker on the Lam", nil)])
    #expect(whole.results(for: "whisker on the lan").map(\.match) == [.closeTitle])
  }
}
