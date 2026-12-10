import Foundation

/// A stretch of a story's description, and whether it is a word the search matched.
public struct DescriptionSegment: Sendable, Equatable {
  public var text: String
  public var isMatch: Bool

  public init(_ text: String, isMatch: Bool = false) {
    self.text = text
    self.isMatch = isMatch
  }
}

/// How a story's description is shown beside a search: the whole text with the matched words
/// marked, or an excerpt around the first one, for a story found only by its description (the
/// word may be far past the opening lines). Pure: no UI.
///
/// A word of the description matches when its normalised form (`StorySearch.normalize`: case,
/// diacritics and apostrophes folded) contains a query word, the same test the search uses, so
/// "jerome" marks "Jerome", "Jerome’s" and "Jérôme". The whole word is marked, not just the part
/// the query spelt.
public enum DescriptionExcerpt {
  /// How many characters of lead-in an excerpt keeps before the first match.
  public static let defaultLead = 40

  /// `description` with runs of white space made single spaces and the ends trimmed: what the
  /// screens show, so a stray line break never eats the two visible lines. Nil when nothing is
  /// left.
  public static func tidy(_ description: String?) -> String? {
    guard let description else { return nil }
    let tidied = description.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return tidied.isEmpty ? nil : tidied
  }

  /// The whole of `description`, split so that the words matching `query` are marked.
  public static func segments(of description: String, matching query: String)
    -> [DescriptionSegment]
  {
    guard let text = tidy(description) else { return [] }
    return split(text, from: text.startIndex, matches: matchRanges(in: text, query: query))
  }

  /// `description` from a little before its first word matching `query` (with a leading
  /// ellipsis when something was cut), or from the start when that word is already near it.
  /// With no match it is the whole description, unmarked.
  public static func excerpt(
    of description: String, matching query: String, lead: Int = defaultLead
  ) -> [DescriptionSegment] {
    guard let text = tidy(description) else { return [] }
    let matches = matchRanges(in: text, query: query)
    guard let first = matches.first else { return [DescriptionSegment(text)] }
    var start = text.startIndex
    var cut = false
    if text.distance(from: text.startIndex, to: first.lowerBound) > lead {
      start = text.index(first.lowerBound, offsetBy: -lead)
      // Back to the start of the word the lead-in lands in, and never past the match.
      while start > text.startIndex, text[text.index(before: start)] != " " {
        start = text.index(before: start)
      }
      // The whole word has to fit in the lead: step forward to the next word when it is long.
      if text.distance(from: start, to: first.lowerBound) > lead + 12 {
        start = text[start...].firstIndex(of: " ").map { text.index(after: $0) } ?? first.lowerBound
      }
      cut = true
    }
    var segments = split(text, from: start, matches: matches)
    if cut { segments.insert(DescriptionSegment("\u{2026} "), at: 0) }
    return segments
  }

  /// The words of `text` that match, in order.
  static func matchRanges(in text: String, query: String) -> [Range<String.Index>] {
    let queryWords = StorySearch.normalize(query).split(separator: " ").map(String.init)
    guard !queryWords.isEmpty else { return [] }
    return words(in: text).filter { range in
      let normal = StorySearch.normalize(String(text[range]))
      return queryWords.contains { normal.contains($0) }
    }
  }

  /// The ranges of the words of `text`: runs of letters and digits, with an apostrophe between
  /// two of them kept inside ("Don’t").
  private static func words(in text: String) -> [Range<String.Index>] {
    var ranges: [Range<String.Index>] = []
    var start: String.Index?
    var i = text.startIndex
    while i < text.endIndex {
      let c = text[i]
      let next = text.index(after: i)
      let isWord = c.isLetter || c.isNumber
      let joins =
        start != nil && "'\u{2019}\u{2018}\u{02BC}".contains(c) && next < text.endIndex
        && (text[next].isLetter || text[next].isNumber)
      if isWord || joins {
        if start == nil { start = i }
      } else if let begun = start {
        ranges.append(begun..<i)
        start = nil
      }
      i = next
    }
    if let begun = start { ranges.append(begun..<text.endIndex) }
    return ranges
  }

  /// `text` from `start` to its end, cut into segments at the match ranges.
  private static func split(
    _ text: String, from start: String.Index, matches: [Range<String.Index>]
  ) -> [DescriptionSegment] {
    var segments: [DescriptionSegment] = []
    var position = start
    for match in matches where match.lowerBound >= start {
      if position < match.lowerBound {
        segments.append(DescriptionSegment(String(text[position..<match.lowerBound])))
      }
      segments.append(DescriptionSegment(String(text[match]), isMatch: true))
      position = match.upperBound
    }
    if position < text.endIndex { segments.append(DescriptionSegment(String(text[position...]))) }
    return segments
  }
}
