import Foundation
import MWPCore

/// Copy formats shared by the view models. Pure functions, no locale or SwiftUI.
public enum StoryText {
  /// "After 2 stories": a sleep-timer choice.
  public static func sleepStories(_ n: Int) -> String {
    n == 1 ? "After 1 story" : "After \(n) stories"
  }

  /// "Ivy", "Ivy and Theo", "Ivy, Theo and Mum".
  public static func joinedNames(_ names: [String]) -> String {
    switch names.count {
    case 0: return ""
    case 1: return names[0]
    default: return "\(names.dropLast().joined(separator: ", ")) and \(names[names.count - 1])"
    }
  }

  /// "5:41", or "1:02:03" from an hour up. Seconds are floored.
  public static func clock(_ seconds: Double) -> String {
    clock(wholeSeconds: Int(max(0, seconds.isFinite ? seconds : 0).rounded(.down)))
  }

  /// Time left as "−9:12" (U+2212). Seconds are rounded up, so elapsed + remaining never
  /// falls short of the story's length.
  public static func remainingClock(_ seconds: Double) -> String {
    "\u{2212}" + clock(wholeSeconds: Int(max(0, seconds.isFinite ? seconds : 0).rounded(.up)))
  }

  /// "9 minutes left" (rounded up), "1 minute left", "Less than a minute left".
  public static func minutesLeft(_ seconds: Double) -> String {
    guard seconds >= 60 else { return "Less than a minute left" }
    let minutes = Int((seconds / 60).rounded(.up))
    return minutes == 1 ? "1 minute left" : "\(minutes) minutes left"
  }

  /// A story's length: "17 min" (nearest minute, at least 1).
  public static func shortDuration(_ seconds: Double) -> String {
    "\(max(1, Int((max(0, seconds) / 60).rounded()))) min"
  }

  /// Time left in a list row: "9 min left" (rounded up, at least 1).
  public static func shortLeft(_ seconds: Double) -> String {
    "\(max(1, Int((max(0, seconds) / 60).rounded(.up)))) min left"
  }

  /// "Heard once", "Heard 7 times".
  public static func heard(_ count: Int) -> String {
    count == 1 ? "Heard once" : "Heard \(count) times"
  }

  /// "1×", "1.25×" (U+00D7).
  public static func rate(_ rate: Float) -> String {
    String(format: "%g", Double(rate)) + "\u{00D7}"
  }

  /// "Season 1, story 12" style tail shared by the Home and Now Playing subtitles.
  static func place(season: Int, story: Int) -> String { "season \(season), story \(story)" }

  /// The collection's `subtitle` (else its title): its short name in a line of text.
  static func shortName(_ collection: StoryCollection) -> String {
    collection.subtitle.flatMap { $0.isEmpty ? nil : $0 } ?? collection.title
  }

  /// A season's name: its title, else "Season 3".
  static func seasonName(_ season: Season) -> String {
    season.title.isEmpty ? "Season \(season.number)" : season.title
  }

  /// "Legends, season 1, story 12": the collection's short name and place.
  static func storyLine(collection: StoryCollection, season: Int, story: Int) -> String {
    "\(shortName(collection)), \(place(season: season, story: story))"
  }

  /// "Legends · Season 1 · Story 12": a search result's place in the library.
  static func libraryPlace(collection: StoryCollection, season: Int, story: Int) -> String {
    "\(shortName(collection)) \u{00B7} Season \(season) \u{00B7} Story \(story)"
  }

  private static func clock(wholeSeconds total: Int) -> String {
    let (h, m, s) = (total / 3600, total % 3600 / 60, total % 60)
    let ss = s < 10 ? "0\(s)" : "\(s)"
    if h > 0 { return "\(h):\(m < 10 ? "0\(m)" : "\(m)"):\(ss)" }
    return "\(m):\(ss)"
  }
}
