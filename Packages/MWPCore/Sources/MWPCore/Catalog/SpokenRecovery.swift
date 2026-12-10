import Foundation

/// Putting right a spoken query that a speech recogniser got wrong in a way no spelling tolerance
/// can follow: it splits a name in two ("Jerome" heard as "to rome").
///
/// A name that only a description uses has no title for the spelling tier to forgive, so this
/// compares what was heard with every word the library's titles and descriptions use. Two
/// neighbouring heard words run together ("to" "rome" is "torome") are replaced by a library word
/// when
/// - the run is not itself a word of the library, and one of the two is not a library word
///   either (two known words are just two words),
/// - the two are at most 1 edit apart, or 2 when both have 6 letters or more (an edit being a
///   letter added, dropped, changed or two neighbours swapped), and
/// - they sound alike: their consonant skeletons (`skeleton`) are at most 1 edit apart. "torome"
///   is 2 edits from "jerome", and its skeleton `trm` is 1 from `jrm`. A word that is as near
///   in letters but sounds different ("rotate" and "jerome") is left alone.
///
/// Pure and deterministic, so it is tested without a recogniser.
struct SpokenRecovery: Sendable {
  /// A library word as it is compared.
  private struct Candidate: Sendable {
    let word: String
    let letters: [Unicode.Scalar]
    let skeleton: [Character]
    /// How many stories use it: the likelier meaning when two words are equally near.
    let uses: Int
  }

  /// Every word of the library, normalised.
  private let known: Set<String>
  /// The words worth proposing: 5 letters or more.
  private let candidates: [Candidate]

  /// `stories` is each story's normalised title words and description words.
  init(stories: [[String]]) {
    var uses: [String: Int] = [:]
    for words in stories {
      for word in Set(words) { uses[word, default: 0] += 1 }
    }
    known = Set(uses.keys)
    candidates = uses.compactMap { word, count in
      let letters = Array(word.unicodeScalars)
      guard letters.count >= Self.shortestProposal, Self.isAlphabetic(word) else { return nil }
      return Candidate(word: word, letters: letters, skeleton: Self.skeleton(word), uses: count)
    }
    .sorted { $0.word < $1.word }
  }

  /// A word proposed, and a run of two words heard, must be this long: shorter ones are everyday
  /// words a child said right, and at 1 edit they would match too much.
  static let shortestProposal = 5
  /// The most readings proposed for one query.
  static let proposalLimit = 3

  /// Readings of `words` (normalised, in order) with a heard word, or two run together, replaced
  /// by a library word that sounds like it, nearest first. Empty when every word is one the
  /// library has, or nothing sounds like the unknown ones.
  func readings(of words: [String]) -> [[String]] {
    struct Proposal {
      var range: Range<Int>
      var word: String
      var edits: Int
      var skeletonEdits: Int
      var uses: Int
    }
    var proposals: [Proposal] = []
    for start in words.indices {
      // Single words are left alone on purpose: a one-word near miss is the spelling tier's
      // job (titles), and in descriptions it proposed "hairy" for "fairy" and "jungle" for
      // "jingle". Two words that run into a word nobody says are the recogniser's mistake.
      for length in 2...2 where start + length <= words.count {
        let slice = words[start..<start + length]
        let heard = slice.joined()
        guard heard.count >= Self.shortestProposal, Self.isAlphabetic(heard),
          !known.contains(heard)
        else { continue }
        // A run of two known words is just two words (a child said "the rain"): at least one
        // of them is something the library has never seen.
        if slice.allSatisfy({ known.contains($0) }) { continue }
        if let best = nearest(to: heard) {
          proposals.append(
            Proposal(
              range: start..<start + length, word: best.word, edits: best.edits,
              skeletonEdits: best.skeletonEdits, uses: best.uses))
        }
      }
    }
    proposals.sort {
      ($0.edits, $0.skeletonEdits, -$0.uses, $0.word) < (
        $1.edits, $1.skeletonEdits, -$1.uses, $1.word
      )
    }
    var readings: [[String]] = []
    for proposal in proposals {
      var reading = words
      reading.replaceSubrange(proposal.range, with: [proposal.word])
      if !readings.contains(reading) { readings.append(reading) }
      if readings.count == Self.proposalLimit { break }
    }
    return readings
  }

  private func nearest(to heard: String) -> (
    word: String, edits: Int, skeletonEdits: Int, uses: Int
  )? {
    let letters = Array(heard.unicodeScalars)
    let skeleton = Self.skeleton(heard)
    guard skeleton.count >= 2 else { return nil }
    var best: (word: String, edits: Int, skeletonEdits: Int, uses: Int)?
    for candidate in candidates {
      let allowed = min(letters.count, candidate.letters.count) >= 6 ? 2 : 1
      guard abs(letters.count - candidate.letters.count) <= allowed,
        abs(skeleton.count - candidate.skeleton.count) <= 1,
        StorySearch.isWithin(allowed, letters, candidate.letters),
        let skeletonEdits = Self.skeletonEdits(skeleton, candidate.skeleton)
      else { continue }
      let edits = StorySearch.isWithin(1, letters, candidate.letters) ? 1 : 2
      let found = (
        word: candidate.word, edits: edits, skeletonEdits: skeletonEdits, uses: candidate.uses
      )
      if let current = best,
        (current.edits, current.skeletonEdits, -current.uses, current.word)
          <= (found.edits, found.skeletonEdits, -found.uses, found.word)
      {
        continue
      }
      best = found
    }
    return best
  }

  private static func isAlphabetic(_ word: String) -> Bool {
    word.unicodeScalars.allSatisfy { CharacterSet.letters.contains($0) }
  }

  /// 0 or 1 when the skeletons are that close, else nil.
  private static func skeletonEdits(_ a: [Character], _ b: [Character]) -> Int? {
    if a == b { return 0 }
    return StorySearch.isWithin(1, a.map(scalar), b.map(scalar)) ? 1 : nil
  }

  private static func scalar(_ c: Character) -> Unicode.Scalar { c.unicodeScalars.first! }

  /// A word's consonants as they sound, a light Metaphone: vowels and the weak letters h, w and y
  /// dropped, common spellings of one sound written alike ("ph" and "f", "ck" and "k", a soft "c"
  /// and "s"), voiced and unvoiced pairs merged (b/p, d/t, g/k, v/f, z/s), silent starts ("kn",
  /// "wr") and doubled letters dealt with. "Jerome" is `jrm`, "torome" is `trm`, "Katie" is `kt`.
  /// A different first consonant is still a difference: the comparison is one edit tolerant, not
  /// blind.
  static func skeleton(_ word: String) -> [Character] {
    var letters = Array(word.lowercased().filter { $0.isLetter })
    // Silent starts.
    for silent in ["kn", "gn", "pn", "wr"] where String(letters.prefix(2)) == silent {
      letters.removeFirst()
    }
    var result: [Character] = []
    var i = 0
    func next(_ offset: Int = 1) -> Character? {
      i + offset < letters.count ? letters[i + offset] : nil
    }
    func add(_ c: Character) { if result.last != c { result.append(c) } }
    while i < letters.count {
      let c = letters[i]
      let n = next()
      switch c {
      case "a", "e", "i", "o", "u", "y", "h", "w": break
      case "p" where n == "h":
        add("f")
        i += 1
      case "c" where n == "h", "s" where n == "h":
        add("x")
        i += 1
      case "t" where n == "h":
        add("0")
        i += 1
      case "c" where n == "k":
        add("k")
        i += 1
      case "g" where n == "h": i += 1
      case "c", "k", "q", "g":
        // Soft c and g (before e, i, y) are s and j; hard ones are k.
        if let n, "eiy".contains(n) { add(c == "g" ? "j" : c == "c" ? "s" : "k") } else { add("k") }
      case "b", "p": add("p")
      case "d", "t": add("t")
      case "v", "f": add("f")
      case "z", "s": add("s")
      case "x":
        add("k")
        add("s")
      default: add(c)
      }
      i += 1
    }
    return result
  }
}
