import Foundation
import MWPCore
import Testing

@testable import MWPKit

/// The speech vocabulary of the real catalog, when it is there: `content/catalog.json` in the
/// repository, or the file named by `MWP_REAL_CATALOG`. Skipped otherwise (CI has no content).
@Suite struct RealCatalogVocabularyTests {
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

  @Test(.enabled(if: RealCatalogVocabularyTests.hasCatalog))
  func jeromeIsInTheVocabularyAfterTheTitles() throws {
    let data = try Data(contentsOf: #require(Self.catalogURL))
    let index = CatalogIndex(try Catalog.decode(from: data))
    let phrases = SpeechVocabulary.phrases(for: index)
    #expect(phrases.contains("Jerome"))
    #expect(phrases.contains("Shmedley"))
    #expect(phrases.count <= SpeechVocabulary.maximumPhrases)
    #expect(Set(phrases.map { $0.lowercased() }).count == phrases.count)
    // After the whole titles (at most `titleSlots`) and before the title words.
    let jerome = try #require(phrases.firstIndex(of: "Jerome"))
    #expect(jerome >= SpeechVocabulary.titleSlots)
    let magic = try #require(phrases.firstIndex(of: "Magic"))
    #expect(jerome < magic)
  }
}
