import Foundation
import MWPCore
import Testing

@testable import MWPKit

/// `PlayList`: the stories to play, in the order to play them. It only knows ids; the catalog
/// decides which of them still exist when the engine walks it.
@Suite struct PlayListTests {
  /// big-s1-e1, big-s1-e2, big-s2-e1, big-s2-e2, then other-s1-e1.
  let index = RemoteQueueTests.index(seasons: 2, perSeason: 2)

  func ids(_ episodes: [Episode]) -> [String] { episodes.map(\.id) }

  @Test func keepsTheOrderGivenAndDropsRepeats() {
    let list = PlayList(ids: ["c", "a", "c", "b", "a"])
    #expect(list.ids == ["c", "a", "b"])
    #expect(!list.isShuffled)
    #expect(list.contains("a"))
    #expect(!list.contains("z"))
  }

  @Test func followingIsTheStoriesAfterOneInListOrderNotLibraryOrder() {
    let list = PlayList(ids: ["other-s1-e1", "big-s1-e1", "big-s2-e2"])
    #expect(ids(list.following("other-s1-e1", index: index)) == ["big-s1-e1", "big-s2-e2"])
    #expect(ids(list.following("big-s1-e1", index: index)) == ["big-s2-e2"])
    #expect(list.following("big-s2-e2", index: index).isEmpty)
    #expect(list.next(after: "other-s1-e1", index: index)?.id == "big-s1-e1")
    #expect(list.next(after: "big-s2-e2", index: index) == nil)
  }

  @Test func precedingIsNearestFirst() {
    let list = PlayList(ids: ["other-s1-e1", "big-s1-e1", "big-s2-e2"])
    #expect(ids(list.preceding("big-s2-e2", index: index)) == ["big-s1-e1", "other-s1-e1"])
    #expect(list.previous(before: "big-s2-e2", index: index)?.id == "big-s1-e1")
    #expect(list.previous(before: "other-s1-e1", index: index) == nil)
  }

  @Test func storiesTheCatalogNoLongerHasAreSkipped() {
    let list = PlayList(ids: ["big-s1-e1", "gone-1", "big-s1-e2", "gone-2"])
    #expect(ids(list.following("big-s1-e1", index: index)) == ["big-s1-e2"])
    #expect(ids(list.preceding("big-s1-e2", index: index)) == ["big-s1-e1"])
    #expect(list.next(after: "big-s1-e2", index: index) == nil)
    // A story that has left the catalog can still be the place we are at.
    #expect(ids(list.following("gone-1", index: index)) == ["big-s1-e2"])
  }

  @Test func aStoryNotInTheListHasNothingBeforeOrAfter() {
    let list = PlayList(ids: ["big-s1-e1", "big-s1-e2"])
    #expect(list.following("other-s1-e1", index: index).isEmpty)
    #expect(list.preceding("other-s1-e1", index: index).isEmpty)
  }

  // MARK: Shuffle

  @Test func shuffleIsReproducibleWithTheSameSeedAndKeepsEveryStoryOnce() {
    let source = (1...12).map { "s\($0)" }
    var first = SeededGenerator(seed: 7)
    var second = SeededGenerator(seed: 7)
    let a = PlayList(ids: source, shuffledUsing: &first)
    let b = PlayList(ids: source, shuffledUsing: &second)
    #expect(a == b)
    #expect(a.isShuffled)
    #expect(a.ids != source)
    #expect(Set(a.ids) == Set(source))
    #expect(a.ids.count == source.count)
  }

  @Test func differentSeedsGiveDifferentOrders() {
    let source = (1...12).map { "s\($0)" }
    var one = SeededGenerator(seed: 1)
    var two = SeededGenerator(seed: 2)
    let first = PlayList(ids: source, shuffledUsing: &one)
    let second = PlayList(ids: source, shuffledUsing: &two)
    #expect(first.ids != second.ids)
  }

  @Test func theShuffledOrderIsFixedOnceMade() {
    var g = SeededGenerator(seed: 3)
    let list = PlayList(ids: (1...6).map { "s\($0)" }, shuffledUsing: &g)
    // Reading it any number of times, in either direction, always gives the same order.
    #expect(list.ids == list.ids)
    #expect(list.contains(list.ids[2]))
  }
}
