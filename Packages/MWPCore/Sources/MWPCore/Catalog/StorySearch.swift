import Foundation

/// How well a story matched a search, best first. A story's rank is its best tier for the
/// whole query; `Comparable` follows declaration order.
public enum StorySearchMatch: Int, Sendable, Comparable, CaseIterable {
  /// The title starts with the query.
  case titlePrefix
  /// Every query word starts a word of the title.
  case titleWord
  /// Every query word appears somewhere in the title.
  case titleSubstring
  /// Every query word appears in the title or the description, and not all in the title.
  case description

  public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// One story found by a search, with where it lives in the library.
public struct StorySearchResult: Sendable, Equatable, Identifiable {
  public let episode: Episode
  public let season: Season
  public let collection: StoryCollection
  public let match: StorySearchMatch
  public var id: String { episode.id }
}

/// Searches every story's title (then description) in memory. Pure: no I/O, no UI.
///
/// Titles, descriptions and queries are normalised the same way (`normalize`), so case,
/// diacritics, apostrophes and quotes and other punctuation never matter: "dont" finds
/// "Don’t", "t rex" and "t-rex" find "T-Rex".
///
/// A word a title joins with punctuation also counts as one word, so "trex" finds "T-Rex" and
/// "rooroo" finds "Roo-Roo". Only inside one word: "theo" does not find "The Owl".
///
/// A query with several words matches when every word matches, in any order. Results are
/// ranked by `StorySearchMatch`, ties in library order (collection, season, episode).
///
/// Build one per catalog (it normalises the library once); `results(for:)` is then cheap
/// enough to run on every keystroke for a few hundred stories.
public struct StorySearch: Sendable {
  private struct Entry: Sendable {
    let episode: Episode
    let season: Season
    let collection: StoryCollection
    /// The normalised title.
    let title: String
    /// The title's words, then its joined words ("t", "rex", "trex").
    let titleWords: [String]
    /// The first word of the title as the title joins it ("trex" for "T-Rex Tea Party").
    let leadingJoined: String?
    /// The title and its joined words, for substring matches ("meateating" in "Meat-Eating").
    let haystack: String
    let description: String
  }

  private let entries: [Entry]

  public init(_ index: CatalogIndex) {
    var entries: [Entry] = []
    for collection in index.collections {
      for season in index.seasons(inCollection: collection.id) {
        for episode in index.episodes(inSeason: season.id) {
          let chunks = Self.chunks(episode.title)
          let words = chunks.flatMap { $0 }
          let joined = chunks.filter { $0.count > 1 }.map { $0.joined() }
          let title = words.joined(separator: " ")
          entries.append(
            Entry(
              episode: episode, season: season, collection: collection, title: title,
              titleWords: words + joined,
              leadingJoined: chunks.first.flatMap { $0.count > 1 ? $0.joined() : nil },
              haystack: ([title] + joined).joined(separator: " "),
              description: Self.normalize(episode.description ?? "")))
        }
      }
    }
    self.entries = entries
  }

  /// Stories matching `query`, best first. Empty for a query with no letters or digits.
  public func results(for query: String) -> [StorySearchResult] {
    let phrase = Self.normalize(query)
    let words = phrase.split(separator: " ").map(String.init)
    guard !words.isEmpty else { return [] }
    var hits: [(offset: Int, result: StorySearchResult)] = []
    for (offset, entry) in entries.enumerated() {
      guard let match = Self.match(entry, phrase: phrase, words: words) else { continue }
      hits.append(
        (
          offset,
          StorySearchResult(
            episode: entry.episode, season: entry.season, collection: entry.collection,
            match: match)
        ))
    }
    // `sorted` isn't guaranteed stable: the offset (library order) is the tie-break.
    hits.sort { ($0.result.match, $0.offset) < ($1.result.match, $1.offset) }
    return hits.map(\.result)
  }

  private static func match(_ entry: Entry, phrase: String, words: [String])
    -> StorySearchMatch?
  {
    if entry.title.hasPrefix(phrase) || entry.leadingJoined?.hasPrefix(phrase) == true {
      return .titlePrefix
    }
    if words.allSatisfy({ word in entry.titleWords.contains { $0.hasPrefix(word) } }) {
      return .titleWord
    }
    if words.allSatisfy({ entry.haystack.contains($0) }) { return .titleSubstring }
    if words.allSatisfy({ entry.haystack.contains($0) || entry.description.contains($0) }) {
      return .description
    }
    return nil
  }

  /// Lowercased, diacritics folded (also æ as "ae", ø as "o", œ as "oe"), apostrophes and
  /// quotes removed (so "Don’t" is "dont"), any other run of non-letters and non-digits a
  /// single space ("T-Rex" is "t rex"), trimmed.
  public static func normalize(_ text: String) -> String {
    chunks(text).flatMap { $0 }.joined(separator: " ")
  }

  /// The words of `text` as `normalize` sees them, grouped by the stretch of text between
  /// white space they came from: "Roo-Roo, Meat-Eating!" is `[["roo", "roo"], ["meat",
  /// "eating"]]`.
  private static func chunks(_ text: String) -> [[String]] {
    let folded =
      text.folding(
        options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil
      )
      .replacingOccurrences(of: "\u{00E6}", with: "ae")
      .replacingOccurrences(of: "\u{00F8}", with: "o")
      .replacingOccurrences(of: "\u{0153}", with: "oe")
    var chunks: [[String]] = []
    var chunk: [String] = []
    var word = ""
    func endWord() {
      if !word.isEmpty { chunk.append(word) }
      word = ""
    }
    func endChunk() {
      endWord()
      if !chunk.isEmpty { chunks.append(chunk) }
      chunk = []
    }
    for scalar in folded.unicodeScalars {
      if quotes.contains(scalar) { continue }
      if CharacterSet.alphanumerics.contains(scalar) {
        word.unicodeScalars.append(scalar)
      } else if CharacterSet.whitespacesAndNewlines.contains(scalar) {
        endChunk()
      } else {
        endWord()
      }
    }
    endChunk()
    return chunks
  }

  /// Apostrophes, quotes and their look-alikes: ' ’ ‘ ‚ ‛ ʹ ʺ ʻ ʼ ʽ ` ´ ′ ″ ‴ ‵ ‶ ‷ ׳ " “ ” „ ‟
  private static let quotes: Set<Unicode.Scalar> = [
    "'", "\u{2019}", "\u{2018}", "\u{201A}", "\u{201B}", "`", "\u{00B4}", "\"", "\u{201C}",
    "\u{201D}", "\u{201E}", "\u{201F}", "\u{02B9}", "\u{02BA}", "\u{02BB}", "\u{02BC}",
    "\u{02BD}", "\u{05F3}", "\u{2032}", "\u{2033}", "\u{2034}", "\u{2035}", "\u{2036}",
    "\u{2037}",
  ]
}
