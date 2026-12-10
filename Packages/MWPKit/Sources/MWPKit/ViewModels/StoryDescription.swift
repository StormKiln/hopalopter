import Foundation
import MWPCore

/// A story's description as a list row shows it: tidied, with the words a search matched marked.
public struct StoryDescription: Sendable, Equatable {
  /// The whole description, tidied: what VoiceOver reads.
  public var text: String
  /// What shows while the row is collapsed (about two lines): the opening, or, for a story found
  /// only by its description, a stretch around the first matching word.
  public var collapsed: [DescriptionSegment]
  /// What shows once expanded: all of `text`, matches marked.
  public var expanded: [DescriptionSegment]

  /// The description of a story in a season list: no words to mark. Nil when it has none.
  public init?(_ description: String?) {
    guard let text = DescriptionExcerpt.tidy(description) else { return nil }
    self.text = text
    collapsed = [DescriptionSegment(text)]
    expanded = collapsed
  }

  /// The description of a search result. A story found only through its description (the
  /// `.description` and `.spelling` tiers) shows the excerpt around the first word `query`
  /// matched, with that word marked; any other story shows its opening, unmarked.
  public init?(_ description: String?, match: StorySearchMatch, query: String) {
    guard let text = DescriptionExcerpt.tidy(description) else { return nil }
    self.text = text
    guard match >= .description else {
      collapsed = [DescriptionSegment(text)]
      expanded = collapsed
      return
    }
    collapsed = DescriptionExcerpt.excerpt(of: text, matching: query)
    expanded = DescriptionExcerpt.segments(of: text, matching: query)
  }
}
