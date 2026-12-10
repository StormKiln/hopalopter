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
  /// The whole query is a few letters away from the title (or from the start of it): "whisker
  /// on the lamb" for "Whisker on the Lam". Only found when no title matches the query exactly.
  /// Nearest first. Ranks here, except for a typed query of one word, which lists it with the
  /// near misses, after a description mention (see `StorySearch`).
  case closeTitle
  /// Every query word appears in the title or the description, and not all in the title.
  case description
  /// Every query word matches exactly or is a near miss of a title word: a letter missing,
  /// wrong or swapped, or another ending ("doggy" for "Doggie"). Only found when no title
  /// matches the query exactly. Ranks last, except for a spoken query (`results(for:spoken:)`).
  case spelling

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
/// Then a spelling-tolerant tier for children (and speech recognition) who get a word nearly
/// right, used only when no title matches the query exactly (a story that only mentions the
/// word in its description doesn't count): a query word of 4 or more letters
/// may be one edit away from a title word (two edits from 7 letters), where an edit is a letter
/// added, dropped, changed or swapped with its neighbour. Endings are folded too, so "doggy",
/// "doggie", "doggey" and "doggie’s" are the same word. Query words of 3 letters or fewer, and
/// title words of 3 letters or fewer, only ever match exactly. Every word of the query must
/// still match, exactly or by spelling. A query that matches a title exactly never also
/// returns near misses: "moon" does not bring "Noon at the Pond". A title word’s trailing s may
/// be left out of a near miss when it is a possessive ("Badger’s") or leaves 5 letters or more
/// ("Badgers"): "bager" finds both, but "glad" does not find "Glass".
///
/// A typed query lists its near misses after the stories that mention the word in a
/// description. A spoken one lists them first: recognition often gets a title wrong by a
/// letter, and a story whose description happens to say the word is the less likely meaning.
///
/// And a phrase-level tier, for titles that are puns or names a recogniser spells its own way
/// ("lamb" for "Lam"): when no title matches exactly, a query of 8 letters or more that is only a
/// few edits from a whole title, or from the start of one, finds it (`closeTitle`, ranked just
/// below the exact title tiers and above descriptions). An edit is a letter added, dropped,
/// changed or swapped with its neighbour, counted over the normalised characters, and the edits
/// allowed grow with the query's length (`closeTitleBudget`). A word break is one edit too:
/// "tomorrow land" finds "To Morrow Land". It does not run words together beyond that budget:
/// "sleepylittledog" still finds nothing. A leading "The", "A" or "An" of the title may be left
/// out. A spoken query is tried as heard, with the words around a name left off its start and end
/// ("play whisker on the lamb"), and without any filler word. It does not depend on what the
/// descriptions say: a description that mentions "lamb" doesn't hide "Whisker on the Lam".
/// Close titles are listed nearest first (a whole title before one only started, then library
/// order). A title is not matched by its start when the query ends in a word of 1 or 2 letters
/// ("bunny ma"): that is half a word. A typed query of one word lists close titles with the near
/// misses, after the stories whose descriptions say the word.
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
    /// The title's words of 4 or more letters, ready for the spelling tier.
    let spellable: [Spelled]
    /// The title as the close-title tier compares it.
    let close: CloseForms
  }

  /// The ways a title is compared with a whole query: the normalised title, and without a
  /// leading article.
  private struct CloseForms: Sendable {
    let spaced: [[Unicode.Scalar]]

    init(words: [String]) {
      var variants = [words]
      if words.count > 1, StorySearch.articles.contains(words[0]) {
        variants.append(Array(words.dropFirst()))
      }
      spaced = variants.map { Array($0.joined(separator: " ").unicodeScalars) }
    }
  }

  /// How near a title is to a query for the close-title tier, nearest first.
  private struct CloseDistance: Sendable, Comparable {
    /// The edits from the query to the title, or to the start of it.
    var edits: Int
    /// Whether the query is near the whole title, not only the start of it.
    var isWhole: Bool

    static func < (a: Self, b: Self) -> Bool {
      (a.edits, a.isWhole ? 0 : 1) < (b.edits, b.isWhole ? 0 : 1)
    }
  }

  /// A query as the close-title tier compares it.
  private struct CloseQuery: Sendable {
    let letters: [Unicode.Scalar]
    let budget: Int
    /// Whether a title may go on past the query. Not when the query ends in a word of 1 or 2
    /// letters: half a word typed ("bunny ma") is too little to go on.
    let allowsPrefix: Bool

    /// Nil when the phrase is too short to be fuzzed.
    init?(_ words: [String]) {
      letters = Array(words.joined(separator: " ").unicodeScalars)
      budget = StorySearch.closeTitleBudget(forLength: letters.count)
      guard budget > 0 else { return nil }
      allowsPrefix = (words.last?.unicodeScalars.count ?? 0) > 2
    }

    /// The nearest of the title's forms, nil when none is within the budget.
    func distance(to title: CloseForms) -> CloseDistance? {
      var best: CloseDistance?
      for form in title.spaced {
        let whole = StorySearch.distance(within: budget, letters, form)
        let start =
          allowsPrefix ? StorySearch.distance(within: budget, letters, form, prefix: true) : whole
        guard let start else { continue }
        let found = CloseDistance(edits: start, isWhole: whole != nil)
        if best == nil || found < best! { best = found }
      }
      return best
    }
  }

  private static let articles: Set<String> = ["the", "a", "an"]

  /// How many edits a query of `length` characters (spaces included) may be from a title for the
  /// close-title tier: none under 8, 1 from 8, 2 from 16, then about 12% of the length (3 from
  /// 25). Short queries are left to the other tiers: a word or two is too easily another word.
  static func closeTitleBudget(forLength length: Int) -> Int {
    switch length {
    case ..<8: return 0
    case 8..<16: return 1
    case 16..<25: return 2
    default: return length * 12 / 100
    }
  }

  /// A word as the spelling tier compares it: its letters, and its letters with the ending
  /// folded.
  private struct Spelled: Sendable {
    let letters: [Unicode.Scalar]
    let folded: [Unicode.Scalar]
    /// The letters without a possessive s ("badger’s" is "badger") or a plural one that leaves
    /// 5 letters or more ("badgers"; "glass" is not "glas").
    let stem: [Unicode.Scalar]

    init(_ word: String, isPossessive: Bool = false) {
      letters = Array(word.unicodeScalars)
      folded = Array(StorySearch.foldEnding(word).unicodeScalars)
      let dropsS = word.hasSuffix("s") && word.count > 3 && (isPossessive || word.count > 5)
      stem = dropsS ? Array(letters.dropLast()) : letters
    }

    /// 1 edit from 4 letters, 2 from 7.
    var allowedEdits: Int { letters.count >= 7 ? 2 : 1 }

    func isNearMiss(of title: Spelled) -> Bool {
      if folded.count >= 3, folded == title.folded { return true }
      return StorySearch.isWithin(allowedEdits, letters, title.letters)
        || (title.stem.count != title.letters.count
          && StorySearch.isWithin(allowedEdits, letters, title.stem))
    }
  }

  private let entries: [Entry]
  private let recovery: SpokenRecovery

  public init(_ index: CatalogIndex) {
    var entries: [Entry] = []
    for collection in index.collections {
      for season in index.seasons(inCollection: collection.id) {
        for episode in index.episodes(inSeason: season.id) {
          let chunks = Self.chunks(episode.title)
          let words = chunks.flatMap { $0 }
          let joined = chunks.filter { $0.count > 1 }.map { $0.joined() }
          let possessives = Self.possessives(episode.title)
          let title = words.joined(separator: " ")
          entries.append(
            Entry(
              episode: episode, season: season, collection: collection, title: title,
              titleWords: words + joined,
              leadingJoined: chunks.first.flatMap { $0.count > 1 ? $0.joined() : nil },
              haystack: ([title] + joined).joined(separator: " "),
              description: Self.normalize(episode.description ?? ""),
              spellable: (words + joined).filter { $0.unicodeScalars.count >= 4 }.map {
                Spelled($0, isPossessive: possessives.contains($0))
              },
              close: CloseForms(words: words)
            ))
        }
      }
    }
    self.entries = entries
    recovery = SpokenRecovery(
      stories: entries.map { $0.titleWords + $0.description.split(separator: " ").map(String.init) }
    )
  }

  /// Other readings of a spoken query, nearest first (at most 3), to search when what was heard
  /// finds no story by title: two words run together that sound like a word of the library's
  /// titles or descriptions ("to rome" is "jerome"). Each is a whole query, the heard words with
  /// the misheard ones replaced. Empty when nothing sounds like them.
  public func spokenReadings(of query: String) -> [String] {
    let words = Self.normalize(query).split(separator: " ").map(String.init)
    return recovery.readings(of: words).map { $0.joined(separator: " ") }
  }

  /// What a spoken search found, and the words it was found with (the heard words, or what was
  /// left of them, or another reading): the words to mark in a description.
  public struct SpokenResults: Sendable, Equatable {
    public var results: [StorySearchResult]
    public var usedQuery: String
  }

  /// Words people say around a story's name, and that no title is built from on purpose.
  static let fillerWords: Set<String> = [
    "play", "find", "me", "the", "a", "an", "story", "stories", "one", "please", "want", "i",
    "can", "you", "about", "put", "on", "listen", "to", "im",
  ]

  /// `spoken` without the words around a name ("find me the doggy story please" is "doggy");
  /// all of it when nothing else is left.
  public static func withoutFiller(_ spoken: String) -> String {
    let words = normalize(spoken).split(separator: " ").map(String.init)
    let kept = words.filter { !fillerWords.contains($0) }
    return kept.isEmpty ? spoken : kept.joined(separator: " ")
  }

  /// Searches what a child said, in this order, and stops at the first that names a story:
  /// 1. the words as heard (it may be a whole title: "listen to the rain"), and when that finds
  ///    no title exactly, also without the words around a name: those results are taken when they
  ///    name a story exactly, or when the heard words found nothing;
  /// 2. when that finds no story by title (only mentions in descriptions, or near misses, or
  ///    nothing): the recogniser's other readings of the same speech, `alternatives`, best
  ///    first; the first that names a story wins;
  /// 3. still none: the heard words, and each alternative, with two words that run together
  ///    into a word of the library's descriptions put right (`spokenReadings`: "to rome" is
  ///    "jerome"). A reading that finds stories replaces what was found.
  ///
  /// A story named only by a close title (`closeTitle`) ranks after those: it is taken after
  /// step 2 (the first of the heard words and the alternatives to have one) and before step 3.
  /// Otherwise what the heard words found stays, and when they found nothing, what the first
  /// alternative that found anything did.
  public func spokenResults(for heard: String, alternatives: [String] = []) -> SpokenResults {
    func namesAStory(_ found: SpokenResults) -> Bool {
      found.results.contains { $0.match <= .titleSubstring }
    }
    func lookup(_ query: String) -> SpokenResults {
      let heard = SpokenResults(results: results(for: query, spoken: true), usedQuery: query)
      if namesAStory(heard) { return heard }
      let stripped = Self.withoutFiller(query)
      guard stripped != query else { return heard }
      let bare = SpokenResults(results: results(for: stripped, spoken: true), usedQuery: stripped)
      return heard.results.isEmpty || namesAStory(bare) ? bare : heard
    }
    func namesACloseTitle(_ found: SpokenResults) -> Bool {
      found.results.contains { $0.match == .closeTitle }
    }
    let first = lookup(heard)
    if namesAStory(first) { return first }
    var weakest: SpokenResults?
    var closest = namesACloseTitle(first) ? first : nil
    for alternative in alternatives {
      let other = lookup(alternative)
      if namesAStory(other) { return other }
      if closest == nil, namesACloseTitle(other) { closest = other }
      if weakest == nil, !other.results.isEmpty { weakest = other }
    }
    if let closest { return closest }
    for reading in ([heard] + alternatives).flatMap({ spokenReadings(of: $0) }) {
      let recovered = lookup(reading)
      if !recovered.results.isEmpty { return recovered }
    }
    return first.results.isEmpty ? (weakest ?? first) : first
  }

  /// Stories matching `query`, best first. Empty for a query with no letters or digits.
  /// `spoken` ranks near misses above a mention in a description (see the type's notes).
  public func results(for query: String, spoken: Bool = false) -> [StorySearchResult] {
    let phrase = Self.normalize(query)
    let words = phrase.split(separator: " ").map(String.init)
    guard !words.isEmpty else { return [] }
    // Each distinct word once, for the spelling tier: the long query of a thousand "doggy".
    let distinct = Array(Set(words)).map { (word: $0, spelled: Spelled($0)) }
    let closeQueries = Self.closeQueries(words, spoken: spoken)
    var hits: [(offset: Int, result: StorySearchResult)] = []
    var closeDistances: [Int: CloseDistance] = [:]
    func collect(skipping skipped: Set<Int> = [], _ match: (Entry) -> StorySearchMatch?) {
      for (offset, entry) in entries.enumerated() where !skipped.contains(offset) {
        guard let match = match(entry) else { continue }
        hits.append(
          (
            offset,
            StorySearchResult(
              episode: entry.episode, season: entry.season, collection: entry.collection,
              match: match)
          ))
      }
    }
    collect { Self.exactMatch($0, phrase: phrase, words: words) }
    // Near misses would be noise beside a title that matches exactly, but not beside stories
    // that only mention the word in a description: those stay, below them (a close title goes
    // above them, replacing the mention).
    if !hits.contains(where: { $0.result.match <= .titleSubstring }) {
      if !closeQueries.isEmpty {
        for offset in entries.indices {
          let nearest = closeQueries.compactMap { $0.distance(to: entries[offset].close) }.min()
          if let nearest { closeDistances[offset] = nearest }
        }
        hits.removeAll { closeDistances[$0.offset] != nil }
        collect(skipping: Set(entries.indices).subtracting(closeDistances.keys)) { _ in
          .closeTitle
        }
      }
      let found = Set(hits.map(\.offset))
      collect(skipping: found) { Self.spellingMatch($0, distinct: distinct) }
    }
    // `sorted` isn't guaranteed stable: the offset (library order) is the tie-break.
    // A spoken query puts near misses above a description mention. A typed one of a single word
    // puts close titles with the near misses, below it: "stronger" is a word the description
    // says before it is "Stranger". Close titles go nearest first.
    let closeLast = !spoken && words.count == 1
    func rank(_ match: StorySearchMatch) -> (tier: Int, sub: Int) {
      switch match {
      case .closeTitle where closeLast: return (StorySearchMatch.spelling.rawValue, 0)
      case .spelling where closeLast: return (StorySearchMatch.spelling.rawValue, 1)
      case .description where spoken: return (StorySearchMatch.spelling.rawValue, 0)
      case .spelling where spoken: return (StorySearchMatch.description.rawValue, 0)
      default: return (match.rawValue, 0)
      }
    }
    func key(_ hit: (offset: Int, result: StorySearchResult)) -> (Int, Int, Int, Int, Int) {
      let rank = rank(hit.result.match)
      let close = closeDistances[hit.offset]
      return (
        rank.tier, rank.sub, close?.edits ?? 0, (close?.isWhole ?? true) ? 0 : 1, hit.offset
      )
    }
    return hits.map { (key($0), $0.result) }.sorted { $0.0 < $1.0 }.map(\.1)
  }

  /// The phrases the close-title tier compares with titles: the query's words, and for a spoken
  /// one also without the filler words at its start and end, and without any filler word.
  /// The ones too short to be fuzzed are left out.
  private static func closeQueries(_ words: [String], spoken: Bool) -> [CloseQuery] {
    var variants = [words]
    if spoken {
      let start = words.firstIndex { !fillerWords.contains($0) }
      if let start, let end = words.lastIndex(where: { !fillerWords.contains($0) }) {
        variants.append(Array(words[start...end]))
      }
      let kept = words.filter { !fillerWords.contains($0) }
      if !kept.isEmpty { variants.append(kept) }
    }
    var seen: Set<[String]> = []
    return variants.filter { seen.insert($0).inserted }.compactMap { CloseQuery($0) }
  }

  private static func exactMatch(_ entry: Entry, phrase: String, words: [String])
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

  /// Every word is there exactly (anywhere in the title or description) or nearly (a title word).
  private static func spellingMatch(_ entry: Entry, distinct: [(word: String, spelled: Spelled)])
    -> StorySearchMatch?
  {
    let everyWordMatches = distinct.allSatisfy { query in
      entry.haystack.contains(query.word) || entry.description.contains(query.word)
        || (query.spelled.letters.count >= 4
          && entry.spellable.contains { query.spelled.isNearMiss(of: $0) })
    }
    return everyWordMatches ? .spelling : nil
  }

  /// The normalised possessive words of `title` ("Badger’s" is "badgers"): the apostrophe is
  /// gone once normalised, and with it the way to tell them from plurals.
  private static func possessives(_ title: String) -> Set<String> {
    Set(
      title.matches(of: /([\p{L}\p{N}]+)['\u{2019}\u{02BC}\u{2018}`\u{00B4}]s(?![\p{L}\p{N}])/)
        .map { normalize(String($0.output.1) + "s") })
  }

  /// `word` without a plural or possessive s and then without an ending that sounds the same
  /// in "doggy", "doggie" and "doggey": "doggies" and "doggy" both become "dogg". A word that
  /// would be left under 3 letters is kept as it is.
  static func foldEnding(_ word: String) -> String {
    var folded = Substring(word)
    if folded.hasSuffix("s"), folded.count > 3 { folded = folded.dropLast() }
    for ending in ["ie", "ey", "y"] where folded.hasSuffix(ending) {
      let stem = folded.dropLast(ending.count)
      if stem.count >= 3 { folded = stem }
      break
    }
    return String(folded)
  }

  /// Whether `a` and `b` are at most `limit` edits apart: letters added, dropped, changed, or
  /// two neighbours swapped (optimal string alignment). Gives up as soon as a whole row of the
  /// table is past the limit. With `prefix`, `a` may instead be at most `limit` edits from the
  /// start of `b`: whatever follows it in `b` is free.
  static func isWithin(
    _ limit: Int, _ a: [Unicode.Scalar], _ b: [Unicode.Scalar], prefix: Bool = false
  ) -> Bool {
    distance(within: limit, a, b, prefix: prefix) != nil
  }

  /// The edits between `a` and `b` (or `b`'s start, with `prefix`), when that is at most `limit`;
  /// nil otherwise. See `isWithin`.
  static func distance(
    within limit: Int, _ a: [Unicode.Scalar], _ b: [Unicode.Scalar], prefix: Bool = false
  ) -> Int? {
    if prefix ? a.count - b.count > limit : abs(a.count - b.count) > limit { return nil }
    if a.isEmpty || b.isEmpty {
      let edits = prefix ? a.count : max(a.count, b.count)
      return edits <= limit ? edits : nil
    }
    var beforePrevious = [Int](repeating: 0, count: b.count + 1)
    var previous = Array(0...b.count)
    var current = [Int](repeating: 0, count: b.count + 1)
    var rowMinimum = 0
    for i in 1...a.count {
      current[0] = i
      rowMinimum = i
      for j in 1...b.count {
        var cost = min(
          previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
        if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] {
          cost = min(cost, beforePrevious[j - 2] + 1)
        }
        current[j] = cost
        rowMinimum = min(rowMinimum, cost)
      }
      if rowMinimum > limit { return nil }
      (beforePrevious, previous, current) = (previous, current, beforePrevious)
    }
    // In a prefix match the last row's smallest cell is the best prefix, and it passed the check.
    let edits = prefix ? rowMinimum : previous[b.count]
    return edits <= limit ? edits : nil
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
