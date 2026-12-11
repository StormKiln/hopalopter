import MWPCore
import Testing

@testable import MWPKit

@Suite struct StoryPlaceTests {
  private static func season(_ id: String, _ collection: String, _ n: Int, title: String = "")
    -> Season
  {
    Season(id: id, collectionId: collection, number: n, title: title, order: n, sizeBytes: 1)
  }

  private static func episode(
    _ id: String, _ season: String, _ n: Int, title: String? = nil
  ) -> Episode {
    Episode(
      id: id, seasonId: season, number: n, title: title ?? "Story \(id)", durationSec: 60,
      audioPath: "\(id).m4a", format: .m4a, sizeBytes: 1, sha256: "x", order: n)
  }

  /// legends: two seasons (one titled, one not); tales: one season; orphan: a story whose
  /// season isn't in the catalog.
  private let index = CatalogIndex(
    Catalog(
      version: 1,
      collections: [
        StoryCollection(
          id: "legends", title: "Legends of Magic Woods", subtitle: "Legends", order: 1),
        StoryCollection(id: "tales", title: "Tales", order: 2),
      ],
      seasons: [
        StoryPlaceTests.season("l1", "legends", 1),
        StoryPlaceTests.season("l3", "legends", 3, title: "The Lantern Years"),
        StoryPlaceTests.season("t1", "tales", 1),
      ],
      episodes: [
        StoryPlaceTests.episode("l1-1", "l1", 1),
        StoryPlaceTests.episode("l3-7", "l3", 7),
        StoryPlaceTests.episode("t1-1", "t1", 1),
        StoryPlaceTests.episode("qa", "l1", 12, title: "Q&A #12"),
        StoryPlaceTests.episode("orphan", "gone", 1),
      ]))

  @Test func aStoryInSeveralSeasonsNamesItsCollectionAndSeason() throws {
    let place = try #require(StoryPlace(episodeId: "l1-1", in: index))
    #expect(place.collectionId == "legends")
    #expect(place.seasonId == "l1")
    #expect(place.episodeId == "l1-1")
    #expect(place.hasSeveralSeasons)
    // The collection's full title, as its own screen shows it (not the short subtitle).
    #expect(place.linkText == "Legends of Magic Woods \u{00B7} Season 1 \u{00B7} Story 1")
    #expect(
      place.linkAccessibilityLabel == "Go to Season 1 of Legends of Magic Woods, story 1 playing")
    #expect(place.menuTitle == "Go to Season")
  }

  @Test func aSeasonWithATitleIsNamedByIt() throws {
    let place = try #require(StoryPlace(episodeId: "l3-7", in: index))
    #expect(place.seasonId == "l3")
    #expect(place.seasonName == "The Lantern Years")
    #expect(place.linkText == "Legends of Magic Woods \u{00B7} The Lantern Years \u{00B7} Story 7")
  }

  @Test func aSingleSeasonCollectionLeavesTheSeasonOut() throws {
    let place = try #require(StoryPlace(episodeId: "t1-1", in: index))
    #expect(!place.hasSeveralSeasons)
    #expect(place.seasonId == "t1")  // still known: the route selects it
    #expect(place.linkText == "Tales \u{00B7} Story 1")
    #expect(place.linkAccessibilityLabel == "Go to Tales, story 1 playing")
    #expect(place.menuTitle == "Go to Collection")
  }

  @Test func aTitleThatAlreadyHasANumberIsNotNumberedAgain() throws {
    let place = try #require(StoryPlace(episodeId: "qa", in: index))
    #expect(!place.showsStoryNumber)
    #expect(place.linkText == "Legends of Magic Woods \u{00B7} Season 1")
    #expect(place.linkAccessibilityLabel == "Go to Season 1 of Legends of Magic Woods, playing")
    // Only a number after a hash counts.
    let plain = try #require(StoryPlace(episodeId: "l1-1", in: index))
    #expect(plain.showsStoryNumber)
  }

  @Test func storiesOutsideTheCatalogHaveNoPlace() {
    #expect(StoryPlace(episodeId: "nope", in: index) == nil)
    #expect(StoryPlace(episodeId: "orphan", in: index) == nil)
  }

  @Test func seasonNameFallsBackToItsNumber() {
    #expect(StoryText.seasonName(Self.season("s", "c", 4)) == "Season 4")
    #expect(StoryText.seasonName(Self.season("s", "c", 4, title: "Winter")) == "Winter")
  }
}
