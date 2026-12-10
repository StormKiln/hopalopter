import Foundation
import Testing

@testable import MWPCore

@Suite struct DescriptionExcerptTests {
  private func plain(_ segments: [DescriptionSegment]) -> String {
    segments.map(\.text).joined()
  }

  private func marked(_ segments: [DescriptionSegment]) -> [String] {
    segments.filter(\.isMatch).map(\.text)
  }

  @Test func tidyCollapsesWhiteSpaceAndDropsEmpty() {
    #expect(DescriptionExcerpt.tidy("  A \n\n  tale\t of  two ") == "A tale of two")
    #expect(DescriptionExcerpt.tidy("   \n ") == nil)
    #expect(DescriptionExcerpt.tidy(nil) == nil)
  }

  @Test func marksEveryMatchingWordInTheWholeDescription() {
    let text = "Jerome the vampire bat brings news. Later, Jerome’s cape tears."
    let segments = DescriptionExcerpt.segments(of: text, matching: "jerome")
    #expect(plain(segments) == text)
    #expect(marked(segments) == ["Jerome", "Jerome’s"])
  }

  @Test func matchesLikeTheSearchDoes() {
    let text = "Café owner Zoë says it’s time."
    #expect(marked(DescriptionExcerpt.segments(of: text, matching: "cafe")) == ["Café"])
    #expect(marked(DescriptionExcerpt.segments(of: text, matching: "ZOE")) == ["Zoë"])
    #expect(marked(DescriptionExcerpt.segments(of: text, matching: "its")) == ["it’s"])
  }

  @Test func onlyWordsThatStartWithAQueryWordAreMarked() {
    // A query word inside a longer word does not mark it; the start of a word marks all of it.
    #expect(marked(DescriptionExcerpt.segments(of: "Jerome waves", matching: "rome")).isEmpty)
    #expect(
      marked(DescriptionExcerpt.segments(of: "Doggie and the dogs", matching: "dog"))
        == ["Doggie", "dogs"])
    #expect(
      marked(DescriptionExcerpt.segments(of: "Doggie and the dogs", matching: "dogg"))
        == ["Doggie"])
  }

  @Test func shortQueryWordsAreNeverMarked() {
    let text = "A tale of an owl and a hat."
    #expect(marked(DescriptionExcerpt.segments(of: text, matching: "a of an")).isEmpty)
    #expect(marked(DescriptionExcerpt.segments(of: text, matching: "owl a")) == ["owl"])
    // Nothing marked: the excerpt is just the description.
    #expect(DescriptionExcerpt.excerpt(of: text, matching: "of") == [DescriptionSegment(text)])
  }

  @Test func severalQueryWordsMarkEachOfThem() {
    let segments = DescriptionExcerpt.segments(
      of: "A bat named Jerome hunts the moon.", matching: "moon jerome")
    #expect(marked(segments) == ["Jerome", "moon"])
  }

  @Test func noMatchLeavesTheTextUnmarked() {
    #expect(
      DescriptionExcerpt.segments(of: "A quiet pond.", matching: "jerome")
        == [DescriptionSegment("A quiet pond.")])
    #expect(
      DescriptionExcerpt.segments(of: "A quiet pond.", matching: "  ") == [
        DescriptionSegment("A quiet pond.")
      ])
    #expect(DescriptionExcerpt.segments(of: "   ", matching: "pond").isEmpty)
  }

  @Test func excerptStartsAtTheOpeningWhenTheMatchIsNear() {
    let text = "Jerome the vampire bat brings news."
    let segments = DescriptionExcerpt.excerpt(of: text, matching: "jerome")
    #expect(plain(segments) == text)
    #expect(segments.first == DescriptionSegment("Jerome", isMatch: true))
  }

  @Test func excerptSkipsToJustBeforeAFarMatch() {
    let opening = String(repeating: "Once upon a long time ago the woods slept. ", count: 12)
    let text = opening + "Then Jerome the bat woke everyone up with a very loud song."
    let segments = DescriptionExcerpt.excerpt(of: text, matching: "jerome")
    let shown = plain(segments)
    #expect(shown.hasPrefix("\u{2026} "))
    #expect(shown.hasSuffix("loud song."))
    #expect(marked(segments) == ["Jerome"])
    // The match is near the front of what is shown, and no word is cut in half.
    let body = shown.dropFirst(2)
    #expect(body.distance(from: body.startIndex, to: body.range(of: "Jerome")!.lowerBound) <= 60)
    #expect(text.contains(body))
  }

  @Test func excerptWithoutAMatchIsTheWholeDescription() {
    #expect(
      DescriptionExcerpt.excerpt(of: "A quiet pond.", matching: "jerome")
        == [DescriptionSegment("A quiet pond.")])
  }

  @Test func excerptOfAnEmptyDescriptionIsEmpty() {
    #expect(DescriptionExcerpt.excerpt(of: "", matching: "jerome").isEmpty)
  }

  @Test func excerptNeverStartsAfterTheMatchWhateverPrecedesIt() {
    let opening = String(repeating: "Once upon a long time ago the woods slept. ", count: 6)
    let url = "https://example.com/stories/the-very-long-and-winding-road-to-the-cave-of-wonders/"
    let texts = [
      opening + "Read at " + url + "jerome-the-bat today.",
      opening + "Read at " + url + "jerome today and more.",
      opening + String(repeating: "x-", count: 60) + "Jerome waves.",
      opening + String(repeating: "word-", count: 30) + "jerome",
    ]
    for text in texts {
      let segments = DescriptionExcerpt.excerpt(of: text, matching: "jerome")
      let shown = plain(segments)
      #expect(shown.hasPrefix("\u{2026} "), "\(text)")
      #expect(marked(segments).count == 1, "\(text)")
      #expect(text.hasSuffix(String(shown.dropFirst(2))), "\(text)")
      // The marked word is in what is shown, and what comes before it is not too long.
      let body = shown.dropFirst(2)
      let position = body.range(of: marked(segments)[0])!.lowerBound
      #expect(body.distance(from: body.startIndex, to: position) <= 60, "\(text)")
    }
  }

  @Test func excerptKeepsAVeryLongWordWhole() {
    let text = String(repeating: "word ", count: 30) + "Jerome"
    let shown = plain(DescriptionExcerpt.excerpt(of: text, matching: "jerome", lead: 10))
    #expect(shown.hasSuffix("Jerome"))
    #expect(shown.hasPrefix("\u{2026} word"))
  }
}

/// The real catalog (gitignored, so not in CI): "jerome" is only in descriptions. Set
/// `MWP_REAL_CATALOG` to its path, or have `content/catalog.json` in the checkout.
@Suite struct RealCatalogSearchTests {
  private static func load() throws -> Catalog? {
    let url: URL
    if let path = ProcessInfo.processInfo.environment["MWP_REAL_CATALOG"] {
      url = URL(fileURLWithPath: path)
    } else {
      var repo = URL(fileURLWithPath: #filePath)
      for _ in 0..<4 { repo = repo.deletingLastPathComponent() }
      url = repo.appending(path: "content/catalog.json")
    }
    guard let data = try? Data(contentsOf: url) else { return nil }
    return try Catalog.decode(from: data)
  }

  @Test func jeromeFindsTheStoryFirstAndShowsTheWord() throws {
    guard let catalog = try Self.load() else { return }  // no real catalog here: nothing to check
    let search = StorySearch(CatalogIndex(catalog))
    for spoken in [false, true] {
      let hits = search.results(for: "jerome", spoken: spoken)
      #expect(hits.first?.episode.id == "magic-woods-s3-e31")
      #expect(hits.map(\.episode.id).contains("questions-s1-e33"))
      #expect(hits.allSatisfy { $0.match == .description })
      for hit in hits {
        let shown = DescriptionExcerpt.excerpt(
          of: hit.episode.description ?? "", matching: "jerome")
        #expect(shown.contains { $0.isMatch })
      }
    }
  }
}
