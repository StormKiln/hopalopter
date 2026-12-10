import MWPCore
import Testing

@testable import MWPKit

@Suite struct StoryDescriptionMatchTests {
  /// A story found by a close title (the whole title nearly said) shows its opening, with nothing
  /// marked: the query's words are not in the description.
  @Test func aCloseTitleShowsTheOpeningUnmarked() throws {
    let description = try #require(
      StoryDescription(
        "Whisker is a lamb. Whisker on the lamb sings.", match: .closeTitle,
        query: "whisker on the lamb"))
    #expect(description.collapsed.allSatisfy { !$0.isMatch })
    #expect(description.expanded.allSatisfy { !$0.isMatch })
    // A description-only match still marks the words.
    let marked = try #require(
      StoryDescription("Whisker is a lamb.", match: .description, query: "lamb"))
    #expect(marked.collapsed.contains { $0.isMatch })
  }
}
