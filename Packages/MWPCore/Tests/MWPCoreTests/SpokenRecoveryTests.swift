import Foundation
import Testing

@testable import MWPCore

@Suite struct SpokenRecoveryTests {
  private func library() -> CatalogIndex {
    func ep(_ id: String, _ n: Int, _ title: String, _ description: String?) -> Episode {
      Episode(
        id: id, seasonId: "s", number: n, title: title, description: description,
        durationSec: 60, audioPath: "\(id).m4a", format: .m4a, sizeBytes: 1, sha256: "x", order: n)
    }
    return CatalogIndex(
      Catalog(
        version: 1, collections: [StoryCollection(id: "c", title: "C", order: 1)],
        seasons: [
          Season(id: "s", collectionId: "c", number: 1, title: "S", order: 1, sizeBytes: 1)
        ],
        episodes: [
          ep("e1", 1, "Some Things Are Better Left Untold", nil),
          ep("e2", 2, "Delirium, Come Forth Today", nil),
          ep("e3", 3, "Tomorrow, Or Today", "Jerome the vampire bat brings enemies back to life."),
          ep("e4", 4, "Roo-Roo", "Shmedley and the rotate machine go to the pond."),
          ep("e5", 5, "The Quiet Pond", "A day at the pond with Doggie."),
        ]))
  }

  private func readings(_ query: String) -> [String] {
    StorySearch(library()).spokenReadings(of: query)
  }

  @Test func twoWordsRunTogetherReachANameOnlyADescriptionHas() {
    #expect(readings("to rome") == ["jerome"])
    #expect(readings("To Rome!") == ["jerome"])
    #expect(readings("find me to rome please").first == "find me jerome please")
  }

  @Test func aSingleWordIsNeverRewritten() {
    // The spelling tier's business, and in descriptions it proposed "hairy" for "fairy".
    #expect(readings("shmedly").isEmpty)
    #expect(readings("jerrome").isEmpty)
    #expect(readings("fairy").isEmpty)
  }

  @Test func wordsTheLibraryHasAreLeftAlone() {
    #expect(readings("quiet pond").isEmpty)
    #expect(readings("tomorrow or today").isEmpty)
    #expect(readings("jerome").isEmpty)
    #expect(readings("the pond with doggie").isEmpty)
  }

  @Test func aWordThatIsNearInLettersButNotInSoundIsLeftAlone() {
    // Nothing in the library sounds like these, however near some word is in letters.
    #expect(readings("to rame").isEmpty)
    #expect(readings("zebra").isEmpty)
    #expect(readings("xylophone").isEmpty)
  }

  @Test func shortUnknownWordsAreNeverChanged() {
    // Under 4 letters, and a 4-letter word that is 2 edits from a 6-letter name.
    #expect(readings("to ro").isEmpty)
    #expect(readings("rome").isEmpty)
  }

  @Test func skeletonsMergeSoundAlikes() {
    #expect(SpokenRecovery.skeleton("jerome") == Array("jrm"))
    #expect(SpokenRecovery.skeleton("torome") == Array("trm"))
    #expect(SpokenRecovery.skeleton("phone") == SpokenRecovery.skeleton("fone"))
    #expect(SpokenRecovery.skeleton("knight") == SpokenRecovery.skeleton("nite"))
    #expect(SpokenRecovery.skeleton("cat") == SpokenRecovery.skeleton("kat"))
    #expect(SpokenRecovery.skeleton("city") == SpokenRecovery.skeleton("sity"))
    #expect(SpokenRecovery.skeleton("doggy") == SpokenRecovery.skeleton("doggie"))
  }

  // MARK: Spoken results

  private func spoken(_ query: String, _ alternatives: [String] = []) -> [String] {
    StorySearch(library()).spokenResults(for: query, alternatives: alternatives).results.map(
      \.episode.id)
  }

  @Test func toRomeFindsTheJeromeStoryFirstWhenSpokenAndTypedIsAsBefore() {
    let search = StorySearch(library())
    // Heard: two near misses of "rome" are listed first for a spoken query, then the story.
    #expect(search.results(for: "to rome", spoken: true).map(\.episode.id) == ["e1", "e2", "e3"])
    let found = search.spokenResults(for: "to rome")
    #expect(found.results.map(\.episode.id) == ["e3"])
    #expect(found.usedQuery == "jerome")
    // Typed, nothing is reinterpreted.
    #expect(search.results(for: "to rome").map(\.episode.id) == ["e3", "e1", "e2"])
  }

  @Test func aSpokenQueryThatNamesAStoryIsNotReinterpreted() {
    #expect(spoken("tomorrow or today") == ["e3"])
    #expect(spoken("quiet pond") == ["e5"])
    #expect(spoken("play the roo roo story please") == ["e4"])
  }

  @Test func fillerWordsAroundTheNameAreStillDropped() {
    #expect(spoken("find me to rome please") == ["e3"])
    #expect(spoken("find me the pond story please") == ["e5", "e4"])
  }

  @Test func anAlternativeReplacesNothingOrOnlyAWeakerResult() {
    // Nothing found as heard: the first alternative that finds something is used.
    #expect(spoken("xyzzy", ["plugh", "quiet pond", "roo roo"]) == ["e5"])
    // Found only in a description as heard: an alternative that names a story by title wins...
    #expect(spoken("shmedley", ["quiet pond"]) == ["e5"])
    // ...one that only mentions words in descriptions does not replace it.
    #expect(spoken("shmedley", ["jerome"]) == ["e4"])
    // A good first reading is never replaced.
    #expect(spoken("roo roo", ["quiet pond"]) == ["e4"])
  }

  @Test func aReadingIsTriedForEachAlternativeToo() {
    #expect(spoken("zzzzz", ["to rome"]) == ["e3"])
  }
}
