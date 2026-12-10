import Foundation
import MWPCore

/// The words and phrases to tell the speech recogniser to expect: the stories' names. Children
/// say "Doggie" and "Roo-Roo" the way they hear them, and a general model hears "doggy" and
/// "rue rue" unless it is told what the library holds.
///
/// The recogniser's documentation asks for at most 100 phrases, each ideally one or two words
/// (longer ones are less likely to be recognised). So: titles of up to `longestTitle` (3) words,
/// a little over that advice because a child says a whole short title in one breath, in library
/// order and at most `titleSlots` of them; then the distinctive words of every title, most
/// often used first, until the limit.
///
/// A few slots (`nameSlots`) go to the invented names the descriptions use but no title does
/// ("Shmedley", "Jerome"): the words a child asks for that a general model hears as something
/// else. A name is a capitalised word that does not start a sentence and is used by at least
/// `minimumNameUses` descriptions; the most used come first.
public enum SpeechVocabulary {
  /// The recogniser's documented limit for contextual phrases.
  public static let maximumPhrases = 100
  /// How many of them may be whole titles.
  public static let titleSlots = 30
  /// How many of them may be names from descriptions.
  public static let nameSlots = 15
  static let minimumNameUses = 2
  static let longestTitle = 3

  public static func phrases(for index: CatalogIndex, limit: Int = maximumPhrases) -> [String] {
    var titles: [String] = []
    var seenTitles = Set<String>()
    // A word's spelling as the first title using it writes it, and how many titles use it.
    var spelling: [String: String] = [:]
    var uses: [String: Int] = [:]
    var order: [String] = []
    var nameUses: [String: Int] = [:]
    var nameSpelling: [String: String] = [:]
    var titleWords = Set<String>()
    for collection in index.collections {
      for season in index.seasons(inCollection: collection.id) {
        for episode in index.episodes(inSeason: season.id) {
          let words = tokens(episode.title)
          let key = words.joined(separator: " ").lowercased()
          if (1...longestTitle).contains(words.count), seenTitles.insert(key).inserted {
            titles.append(words.joined(separator: " "))
          }
          titleWords.formUnion(words.map { $0.lowercased() })
          for name in Set(names(in: episode.description ?? "")) {
            nameUses[name.lowercased(), default: 0] += 1
            if nameSpelling[name.lowercased()] == nil { nameSpelling[name.lowercased()] = name }
          }
          for word in Set(words.map { $0.lowercased() }) where isDistinctive(word) {
            if spelling[word] == nil {
              spelling[word] = words.first { $0.lowercased() == word }
              order.append(word)
            }
            uses[word, default: 0] += 1
          }
        }
      }
    }
    var phrases = Array(titles.prefix(min(titleSlots, limit)))
    var have = Set(phrases.map { $0.lowercased() })
    let nameList = nameUses.keys
      .filter { !titleWords.contains($0) && (nameUses[$0] ?? 0) >= minimumNameUses }
      .sorted { a, b in
        let (x, y) = (nameUses[a] ?? 0, nameUses[b] ?? 0)
        return x != y ? x > y : a < b
      }
    for name in nameList.prefix(nameSlots) where phrases.count < limit {
      guard have.insert(name).inserted, let spelt = nameSpelling[name] else { continue }
      phrases.append(spelt)
    }
    let words = order.sorted { a, b in
      let (x, y) = (uses[a] ?? 0, uses[b] ?? 0)
      return x != y ? x > y : a < b
    }
    for word in words where phrases.count < limit {
      guard have.insert(word).inserted, let spelt = spelling[word] else { continue }
      phrases.append(spelt)
    }
    return phrases
  }

  /// The names in a description: capitalised words of 4 letters or more that don't start a
  /// sentence ("Jerome" in "Then Jerome woke."), and aren't everyday words.
  static func names(in description: String) -> [String] {
    var names: [String] = []
    var startsSentence = true
    for word in description.split(whereSeparator: \.isWhitespace) {
      let tokens = tokens(String(word))
      if var token = tokens.first, !startsSentence {
        if token.hasSuffix("'s") { token.removeLast(2) }
        if token.count >= 4,
          token.first?.isUppercase == true, token.dropFirst().allSatisfy(\.isLowercase),
          !stopWords.contains(token.lowercased())
        {
          names.append(token)
        }
      }
      startsSentence = word.last.map { ".!?:\"\u{201D}".contains($0) } ?? false
    }
    return names
  }

  /// A title's words as a person says them: letters and digits, apostrophes kept inside a word
  /// ("Doggie’s" is "Doggie's"), any other punctuation a break ("Roo-Roo" is "Roo", "Roo").
  static func tokens(_ title: String) -> [String] {
    var words: [String] = []
    var word = ""
    func end() {
      let trimmed = word.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
      if !trimmed.isEmpty { words.append(trimmed) }
      word = ""
    }
    for character in title {
      if character.isLetter || character.isNumber {
        word.append(character)
      } else if "'\u{2019}\u{2018}\u{02BC}".contains(character) {
        word.append("'")
      } else {
        end()
      }
    }
    end()
    return words
  }

  private static func isDistinctive(_ word: String) -> Bool {
    word.count >= 3 && !stopWords.contains(word)
  }

  /// Everyday words that say nothing about which story is meant.
  private static let stopWords: Set<String> = [
    "the", "and", "for", "with", "from", "into", "onto", "over", "under", "its", "his", "her",
    "she", "you", "your", "our", "who", "what", "when", "where", "how", "why", "was", "are",
    "has", "had", "not", "but", "all", "one", "out", "off", "too", "very", "then", "than",
    "that", "this", "these", "those", "there", "here", "they", "them", "their", "can", "will",
  ]
}
