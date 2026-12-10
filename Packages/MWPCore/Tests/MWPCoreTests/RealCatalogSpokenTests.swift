import Foundation
import Testing

@testable import MWPCore

/// Spoken queries against the real catalog, when it is there: `content/catalog.json` in the
/// repository (built with `make content-build`, never committed), or the file named by the
/// `MWP_REAL_CATALOG` environment variable. Skipped otherwise (CI has no content).
@Suite struct RealCatalogSpokenTests {
  static let catalogURL: URL? = {
    if let path = ProcessInfo.processInfo.environment["MWP_REAL_CATALOG"], !path.isEmpty {
      return URL(fileURLWithPath: path)
    }
    // …/Packages/MWPCore/Tests/MWPCoreTests/<this file> up to the repository root.
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent()
    return root.appendingPathComponent("content/catalog.json")
  }()

  static var hasCatalog: Bool {
    catalogURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
  }

  private func search() throws -> StorySearch {
    let data = try Data(contentsOf: #require(Self.catalogURL))
    return StorySearch(CatalogIndex(try Catalog.decode(from: data)))
  }

  @Test(.enabled(if: RealCatalogSpokenTests.hasCatalog))
  func toRomeFindsTheJeromeStoryFirst() throws {
    let search = try search()
    for heard in ["to rome", "To Rome.", "to Rome", "find me to rome please", "toe rome"] {
      let found = search.spokenResults(for: heard)
      #expect(found.results.first?.episode.id == "magic-woods-s3-e31", "\(heard)")
      #expect(found.usedQuery.hasSuffix("jerome"), "\(heard): \(found.usedQuery)")
    }
    // The recogniser's second reading rescues a top reading with nothing to say.
    #expect(
      search.spokenResults(for: "hello world", alternatives: ["jerome"]).results.first?.episode.id
        == "magic-woods-s3-e31")
    // Typed, "to rome" is searched as typed: nothing is rewritten.
    #expect(search.results(for: "to rome").contains { $0.episode.id == "magic-woods-s3-e31" })
  }

  /// What a child might say that is nothing like a name in the library, or is one the library
  /// has: none of it is rewritten.
  @Test(.enabled(if: RealCatalogSpokenTests.hasCatalog))
  func commonSpokenQueriesAreNotRewritten() throws {
    let search = try search()
    let queries = [
      "zebra", "giraffe", "unicorn", "spiderman", "paw patrol", "frozen", "peppa pig", "bluey",
      "batman", "princess", "mermaid", "trucks", "tractor", "santa", "christmas", "halloween",
      "pirates", "robots", "astronaut", "cinderella", "goldilocks", "three bears",
      "thomas the tank engine", "dino", "puppy", "kittens", "spaceship", "wizard", "fairy tale",
      "tooth fairy", "cookie monster", "lego", "harry potter", "frog and toad", "winnie the pooh",
      "peter rabbit", "bedtime", "sleepy time", "lullaby", "music", "songs", "counting",
      "alphabet", "colours", "jingle bells", "twinkle", "rainbow", "castle", "knight", "queen",
      "king", "witch", "ghost", "vampire", "monster", "spooky", "scary", "funny", "silly",
      "happy birthday", "good night", "the end", "hello", "hey google", "play something",
      "kitty karate", "doggy", "bunny", "the pumpkin", "magic wand", "play the doggie story",
      "i want to hear about the moon", "something about dinosaurs", "tell me a story",
      "to the woods", "to the pond", "two kittens", "tomorrow or today", "stuff to do",
    ]
    for query in queries {
      #expect(search.spokenReadings(of: query).isEmpty, "\(query)")
    }
  }

  /// Every story's own title, said as it is written, is found and never rewritten.
  @Test(.enabled(if: RealCatalogSpokenTests.hasCatalog))
  func everyTitleSaidAsItIsFindsItself() throws {
    let data = try Data(contentsOf: #require(Self.catalogURL))
    let catalog = try Catalog.decode(from: data)
    let search = StorySearch(CatalogIndex(catalog))
    for episode in catalog.episodes {
      #expect(search.spokenReadings(of: episode.title).isEmpty, "\(episode.title)")
      let found = search.spokenResults(for: episode.title).results
      #expect(found.contains { $0.episode.id == episode.id }, "\(episode.title)")
    }
  }
}
