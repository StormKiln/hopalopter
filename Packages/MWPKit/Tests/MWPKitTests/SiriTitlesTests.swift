import MWPCore
import Testing

@testable import MWPKit

@Suite struct SiriTitlesTests {
  private static func episode(_ id: String, _ n: Int, _ title: String) -> Episode {
    Episode(
      id: id, seasonId: "s", number: n, title: title, description: nil, durationSec: 60,
      audioPath: "\(id).m4a", format: .m4a, sizeBytes: 1, sha256: "x", order: n)
  }

  @Test func titlesAreListedOnceInLibraryOrder() {
    let index = CatalogIndex(
      Catalog(
        version: 1, collections: [StoryCollection(id: "c", title: "C", order: 1)],
        seasons: [
          Season(id: "s", collectionId: "c", number: 1, title: "S", order: 1, sizeBytes: 1)
        ],
        episodes: [
          Self.episode("e1", 1, "Roo-Roo"), Self.episode("e2", 2, "The Pond"),
          Self.episode("e3", 3, "Roo-Roo"),
        ]))
    #expect(SiriTitles.titles(in: index) == ["Roo-Roo", "The Pond"])
  }

  @Test func siriIsToldOnceUntilTheTitlesChange() {
    var gate = SiriTitles()
    let first = gate.needsUpdate(for: ["a", "b"])
    let same = gate.needsUpdate(for: ["a", "b"])
    let added = gate.needsUpdate(for: ["a", "b", "c"])
    let sameAgain = gate.needsUpdate(for: ["a", "b", "c"])
    let reordered = gate.needsUpdate(for: ["b", "a", "c"])
    #expect(first && !same && added && !sameAgain && reordered)
  }
}
