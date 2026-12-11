import Foundation
import MWPCore
import Testing

@testable import MWPKit

/// Siri requests against the real catalog, when it is there: `content/catalog.json` in the
/// repository, or the file named by `MWP_REAL_CATALOG`. Skipped otherwise (CI has no content).
@Suite struct RealCatalogPlayMediaTests {
  static let catalogURL: URL? = {
    if let path = ProcessInfo.processInfo.environment["MWP_REAL_CATALOG"], !path.isEmpty {
      return URL(fileURLWithPath: path)
    }
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent()
    return root.appendingPathComponent("content/catalog.json")
  }()

  static var hasCatalog: Bool {
    catalogURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
  }

  private func resolver() throws -> SpokenStoryResolver {
    let data = try Data(contentsOf: #require(Self.catalogURL))
    return SpokenStoryResolver(CatalogIndex(try Catalog.decode(from: data)))
  }

  @Test(.enabled(if: RealCatalogPlayMediaTests.hasCatalog))
  func whiskerOnTheLamIsFoundHoweverTheRecogniserSpellsIt() throws {
    let resolver = try resolver()
    for said in [
      "Whisker on the Lam", "whisker on the lamb", "Whisker on the Lamb.",
      "play whisker on the lamb", "whisker on the lam please",
    ] {
      let plan = resolver.plan(for: PlayRequest(mediaName: said))
      guard case .story(let id, let title, _) = plan else {
        Issue.record("\(said): \(plan)")
        continue
      }
      #expect(id == "magic-woods-s1-e20", "\(said) found \(title)")
    }
  }

  @Test(.enabled(if: RealCatalogPlayMediaTests.hasCatalog))
  func toRomeIsTheJeromeStory() throws {
    let resolver = try resolver()
    for said in ["to rome", "To Rome.", "find me to rome please", "toe rome"] {
      let plan = resolver.plan(for: PlayRequest(mediaName: said))
      guard case .story(let id, _, let reason) = plan else {
        Issue.record("\(said): \(plan)")
        continue
      }
      #expect(id == "magic-woods-s3-e31", "\(said)")
      #expect(reason == .description, "\(said)")
    }
  }

  @Test(.enabled(if: RealCatalogPlayMediaTests.hasCatalog))
  func jeromeFindsAStoryThatMentionsHim() throws {
    let resolver = try resolver()
    let answer = resolver.resolve("jerome")
    #expect(answer.episode != nil)
    #expect(answer.reason == .description)
  }

  @Test(.enabled(if: RealCatalogPlayMediaTests.hasCatalog))
  func theAppNameAloneAndCommandsNameNoStory() throws {
    let resolver = try resolver()
    #expect(resolver.plan(for: PlayRequest(mediaName: "Magic Woods")) == .continueListening)
    #expect(resolver.plan(for: PlayRequest(mediaName: "the next one")) == .next)
    #expect(resolver.plan(for: PlayRequest()) == .continueListening)
  }

  /// Every story said by its title plays that story, never another.
  @Test(.enabled(if: RealCatalogPlayMediaTests.hasCatalog))
  func everyTitleSaidAsItIsPlaysItself() throws {
    let data = try Data(contentsOf: #require(Self.catalogURL))
    let catalog = try Catalog.decode(from: data)
    let resolver = SpokenStoryResolver(CatalogIndex(catalog))
    for episode in catalog.episodes {
      let plan = resolver.plan(for: PlayRequest(mediaName: episode.title))
      guard case .story(let id, _, _) = plan else {
        Issue.record("\(episode.title): \(plan)")
        continue
      }
      // Titles repeat across parts; the title found must be the same words.
      let found = catalog.episodes.first { $0.id == id }?.title ?? ""
      #expect(
        StorySearch.normalize(found).hasPrefix(StorySearch.normalize(episode.title))
          || StorySearch.normalize(episode.title).hasPrefix(StorySearch.normalize(found)),
        "\(episode.title) found \(found)")
    }
  }
}
