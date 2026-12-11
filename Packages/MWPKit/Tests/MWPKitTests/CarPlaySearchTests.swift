import Foundation
import MWPCore
import Testing

@testable import MWPKit

@Suite struct CarPlaySearchTests {
  private static func episode(_ id: String, _ n: Int, _ title: String) -> Episode {
    Episode(
      id: id, seasonId: "s", number: n, title: title, description: nil, durationSec: 60,
      audioPath: "\(id).m4a", format: .m4a, sizeBytes: 1, sha256: "x", order: n)
  }

  private let search = CarPlaySearch(
    CatalogIndex(
      Catalog(
        version: 1,
        collections: [StoryCollection(id: "c", title: "Legends of Magic Woods", order: 1)],
        seasons: [
          Season(id: "s", collectionId: "c", number: 2, title: "S", order: 1, sizeBytes: 1)
        ],
        episodes: [
          CarPlaySearchTests.episode("e1", 1, "The Quiet Pond"),
          CarPlaySearchTests.episode("e2", 2, "Pond Frogs"),
          CarPlaySearchTests.episode("e3", 3, "Roo-Roo"),
        ])))

  @Test func rowsAreStoriesWithWhereTheyLive() {
    let rows = search.rows(for: "pond", limit: 10)
    #expect(rows.map(\.id) == ["e2", "e1"])  // a title that starts with it ranks first
    #expect(rows[0].title == "Pond Frogs")
    #expect(rows[0].detail == "Legends of Magic Woods, season 2, story 2")
    #expect(rows[0].isPlaying == false)
  }

  @Test func theListIsCutToTheCarsLimit() {
    #expect(search.rows(for: "pond", limit: 1).map(\.id) == ["e2"])
    #expect(search.rows(for: "pond", limit: 0).isEmpty)
  }

  @Test func nothingTypedOrFoundIsEmpty() {
    #expect(search.rows(for: "", limit: 10).isEmpty)
    #expect(search.rows(for: "  ", limit: 10).isEmpty)
    #expect(search.rows(for: "xylophone", limit: 10).isEmpty)
  }

  @Test func theArtworkComesFromTheCaller() {
    let rows = search.rows(for: "roo", limit: 10) { episode, _, _ in
      URL(string: "https://example.invalid/\(episode.id).jpg")
    }
    #expect(rows.first?.artworkURL?.lastPathComponent == "e3.jpg")
  }

  @Test @MainActor func theSearchRowTakesOneItemAndOneSectionFromTheLists() {
    func section(_ n: Int) -> CarPlaySection {
      CarPlaySection(
        header: nil, items: [CarPlayItem(id: "c\(n)", title: "C\(n)", detail: nil, artworkURL: nil)]
      )
    }
    let three = [section(1), section(2), section(3)]
    let full = CarPlayLimits(maxItems: 3, maxSections: 3)
    #expect(
      CarPlaySearch.leavingRoomForSearchRow(three, limits: full).flatMap(\.items).map(\.id) == [
        "c1", "c2",
      ])
    let roomy = CarPlayLimits(maxItems: 12, maxSections: 12)
    #expect(CarPlaySearch.leavingRoomForSearchRow(three, limits: roomy) == three)
    #expect(CarPlaySearch.leavingRoomForSearchRow(three, limits: .unlimited) == three)
    #expect(
      CarPlaySearch.leavingRoomForSearchRow(
        three, limits: CarPlayLimits(maxItems: 1, maxSections: 1)
      )
      .isEmpty)
  }
}
