import Foundation
import MWPCore
import Testing

@testable import MWPKit

@Suite struct RemoteQueueTests {
  /// "big" has `perSeason` stories in each of `seasons` seasons; "other" (the next collection,
  /// and the library's last) has one story and its own artwork.
  static func index(seasons: Int, perSeason: Int) -> CatalogIndex {
    var seasonModels: [Season] = []
    var episodes: [Episode] = []
    for s in 1...seasons {
      seasonModels.append(
        Season(
          id: "big-s\(s)", collectionId: "big", number: s, title: "Season \(s)", order: s,
          sizeBytes: 1))
      for e in 1...perSeason {
        episodes.append(
          Episode(
            id: "big-s\(s)-e\(e)", seasonId: "big-s\(s)", number: e, title: "Story \(s).\(e)",
            durationSec: 600, audioPath: "big/s\(s)/e\(e).m4a", format: .m4a, sizeBytes: 1,
            sha256: "x", artwork: e == 1 ? "art/s\(s)e\(e).jpg" : nil, order: e))
      }
    }
    seasonModels.append(
      Season(id: "other-s1", collectionId: "other", number: 1, title: "S1", order: 1, sizeBytes: 1))
    episodes.append(
      Episode(
        id: "other-s1-e1", seasonId: "other-s1", number: 1, title: "Elsewhere", durationSec: 60,
        audioPath: "other/e1.mp3", format: .mp3, sizeBytes: 1, sha256: "y", order: 1))
    return CatalogIndex(
      Catalog(
        version: 1,
        collections: [
          StoryCollection(id: "big", title: "Big", order: 1),
          StoryCollection(id: "other", title: "Other", artwork: "art/other.jpg", order: 2),
        ], seasons: seasonModels, episodes: episodes))
  }

  func ids(_ episodes: [Episode]) -> [String] { episodes.map(\.id) }

  @Test func theStoryComesFirstThenTheRestOfTheLibraryInOrder() throws {
    let index = Self.index(seasons: 1, perSeason: 5)
    let start = try #require(index.episode("big-s1-e2"))
    #expect(
      ids(RemoteQueue.episodes(startingAt: start, index: index)) == [
        "big-s1-e2", "big-s1-e3", "big-s1-e4", "big-s1-e5", "other-s1-e1",
      ])
  }

  @Test func theQueueCrossesSeasonsAndCarriesOnIntoTheNextCollection() throws {
    let index = Self.index(seasons: 3, perSeason: 2)
    let start = try #require(index.episode("big-s1-e2"))
    let queue = ids(RemoteQueue.episodes(startingAt: start, index: index))
    #expect(
      queue == [
        "big-s1-e2", "big-s2-e1", "big-s2-e2", "big-s3-e1", "big-s3-e2", "other-s1-e1",
      ])
  }

  @Test func theLastStoryOfTheLibraryIsAQueueOfOne() throws {
    let index = Self.index(seasons: 2, perSeason: 2)
    let last = try #require(index.episode("other-s1-e1"))
    #expect(ids(RemoteQueue.episodes(startingAt: last, index: index)) == ["other-s1-e1"])
  }

  @Test func theLastStoryOfACollectionIsFollowedByTheNextCollectionsFirst() throws {
    let index = Self.index(seasons: 2, perSeason: 2)
    let last = try #require(index.episode("big-s2-e2"))
    #expect(
      ids(RemoteQueue.episodes(startingAt: last, index: index)) == ["big-s2-e2", "other-s1-e1"])
  }

  @Test func theQueueHoldsAtMostFiftyItemsIncludingTheStory() throws {
    let index = Self.index(seasons: 4, perSeason: 20)  // 80 stories
    let start = try #require(index.episode("big-s1-e5"))
    let queue = ids(RemoteQueue.episodes(startingAt: start, index: index))
    #expect(RemoteQueue.maxItems == 50)
    #expect(queue.count == 50)
    #expect(queue.first == "big-s1-e5")
    #expect(queue[15] == "big-s1-e20")
    #expect(queue[16] == "big-s2-e1")  // crossed the season boundary
    #expect(queue.last == "big-s3-e14")  // the 50th story from big-s1-e5
    #expect(Set(queue).count == 50)  // no repeats
  }

  @Test func exactlyFiftyRemainingGivesFiftyAndFiftyOneStillGivesFifty() throws {
    let index = Self.index(seasons: 1, perSeason: 51)
    let fromFirst = try #require(index.episode("big-s1-e1"))
    let fromSecond = try #require(index.episode("big-s1-e2"))
    #expect(RemoteQueue.episodes(startingAt: fromFirst, index: index).count == 50)
    #expect(RemoteQueue.episodes(startingAt: fromSecond, index: index).count == 50)
  }

  @Test func itemsUseTheKeyedURLAndTheStoryMetadata() throws {
    let index = Self.index(seasons: 2, perSeason: 2)
    let start = try #require(index.episode("big-s1-e2"))
    let items = RemoteQueue.items(startingAt: start, index: index, endpoint: audioCDN)
    #expect(items.map(\.episodeId) == ["big-s1-e2", "big-s2-e1", "big-s2-e2", "other-s1-e1"])
    #expect(items[0].url == audioCDN.url(for: "big/s1/e2.m4a"))
    #expect(items[1].url == audioCDN.url(for: "big/s2/e1.m4a"))
    #expect(items.allSatisfy { $0.url.query == "k=k" })
    #expect(items[0].title == "Story 1.2")
    #expect(items[1].subtitle == "Big, season 2")
    #expect(items[2].subtitle == "Big, season 2")
    // Artwork: the story's own, else the season's, else the collection's (none here).
    #expect(items[1].artworkURL == audioCDN.url(for: "art/s2e1.jpg"))
    #expect(items[0].artworkURL == nil)
  }

  @Test func itemsInTheNextCollectionCarryThatCollectionsSubtitleAndArtwork() throws {
    let index = Self.index(seasons: 1, perSeason: 2)
    let start = try #require(index.episode("big-s1-e2"))
    let items = RemoteQueue.items(startingAt: start, index: index, endpoint: audioCDN)
    #expect(items.map(\.episodeId) == ["big-s1-e2", "other-s1-e1"])
    // The first story is "Big"; the one after it is "Other", not "Big" carried over.
    #expect(items[0].subtitle == "Big, season 1")
    #expect(items[1].subtitle == "Other, season 1")
    #expect(items[1].title == "Elsewhere")
    #expect(items[1].url == audioCDN.url(for: "other/e1.mp3"))
    // No artwork of its own or from its season: the new collection's, not the old one's.
    #expect(items[1].artworkURL == audioCDN.url(for: "art/other.jpg"))
  }

  @Test func theSleepTimerShapesWhatTheReceiverPlaysAfterTheStory() throws {
    let index = Self.index(seasons: 1, perSeason: 5)
    let start = try #require(index.episode("big-s1-e2"))
    func items(_ timer: SleepTimerMode) -> [AudioQueueItem] {
      RemoteQueue.items(startingAt: start, index: index, endpoint: audioCDN, sleepTimer: timer)
    }
    #expect(items(.off).map(\.autoplay) == [true, true, true, true, true])
    // The queue pauses on reaching the story after this one.
    #expect(items(.endOfStory).map(\.autoplay) == [true, false, true, true, true])
    // A phone timer may never run with the app suspended: nothing follows this story.
    #expect(items(.minutes(30)).map(\.episodeId) == ["big-s1-e2"])
    // At the end of the library there is nothing to pause at.
    let last = try #require(index.episode("other-s1-e1"))
    #expect(
      RemoteQueue.items(
        startingAt: last, index: index, endpoint: audioCDN, sleepTimer: .endOfStory
      ).count == 1)
  }

  /// `.stories(n)`: the story playing is number `storyNumber`; the receiver stops on reaching the
  /// first story after the Nth (the same flag end of story puts on the second item).
  @Test func theStoriesTimerFlagsTheFirstStoryAfterTheNth() throws {
    let index = Self.index(seasons: 1, perSeason: 5)
    let start = try #require(index.episode("big-s1-e2"))  // e2 e3 e4 e5 other
    func autoplay(_ n: Int, number: Int = 1, from episode: Episode? = nil) -> [Bool] {
      RemoteQueue.items(
        startingAt: episode ?? start, index: index, endpoint: audioCDN,
        sleepTimer: .stories(n), storyNumber: number
      ).map(\.autoplay)
    }
    #expect(autoplay(1) == [true, false, true, true, true])  // as end of story
    #expect(autoplay(2) == [true, true, false, true, true])
    #expect(autoplay(3) == [true, true, true, false, true])
    #expect(autoplay(9) == [true, true, true, true, true])  // the library ends first
    // Further into the run: the stop is the same story, counted from where the run is.
    #expect(autoplay(3, number: 2) == [true, true, false, true, true])
    #expect(autoplay(3, number: 3) == [true, false, true, true, true])
    // Past the count (Next after the last story): this story is the last.
    #expect(autoplay(2, number: 4) == [true, false, true, true, true])
    // Number 0 (nothing counted yet) is read as the first story.
    #expect(autoplay(2, number: 0) == [true, true, false, true, true])
    // Nothing follows the library's last story: nothing to flag, and no crash.
    let last = try #require(index.episode("other-s1-e1"))
    #expect(autoplay(2, from: last) == [true])
    // The story is still never dropped from the queue.
    #expect(
      RemoteQueue.items(
        startingAt: start, index: index, endpoint: audioCDN, sleepTimer: .stories(2),
        storyNumber: 1
      ).count == 5)
  }

  // MARK: A play list instead of library order

  @Test func aListIsTheQueueInListOrderAndNothingElse() throws {
    let index = Self.index(seasons: 2, perSeason: 2)
    let list = PlayList(ids: ["other-s1-e1", "big-s1-e1", "big-s2-e2"])
    let start = try #require(index.episode("other-s1-e1"))
    #expect(
      ids(RemoteQueue.episodes(startingAt: start, index: index, list: list)) == [
        "other-s1-e1", "big-s1-e1", "big-s2-e2",
      ])
    // From the middle: that story and the rest of the list.
    let middle = try #require(index.episode("big-s1-e1"))
    #expect(
      ids(RemoteQueue.episodes(startingAt: middle, index: index, list: list)) == [
        "big-s1-e1", "big-s2-e2",
      ])
    // The list's last story is a queue of one, though the library goes on after it.
    let last = try #require(index.episode("big-s2-e2"))
    #expect(ids(RemoteQueue.episodes(startingAt: last, index: index, list: list)) == ["big-s2-e2"])
  }

  @Test func aStoryOutsideTheListGetsTheLibraryQueue() throws {
    let index = Self.index(seasons: 1, perSeason: 3)
    let list = PlayList(ids: ["other-s1-e1", "big-s1-e1"])
    let outside = try #require(index.episode("big-s1-e2"))
    #expect(
      ids(RemoteQueue.episodes(startingAt: outside, index: index, list: list)) == [
        "big-s1-e2", "big-s1-e3", "other-s1-e1",
      ])
  }

  @Test func storiesThatLeftTheCatalogAreNotQueued() throws {
    let index = Self.index(seasons: 1, perSeason: 3)
    let list = PlayList(ids: ["big-s1-e3", "gone", "big-s1-e1"])
    let start = try #require(index.episode("big-s1-e3"))
    #expect(
      ids(RemoteQueue.episodes(startingAt: start, index: index, list: list)) == [
        "big-s1-e3", "big-s1-e1",
      ])
  }

  @Test func aLongListIsCappedAtFiftyItems() throws {
    let index = Self.index(seasons: 4, perSeason: 20)
    let all = (1...4).flatMap { s in (1...20).map { "big-s\(s)-e\($0)" } }
    let list = PlayList(ids: all.reversed())
    let start = try #require(index.episode(all.last!))
    let queue = ids(RemoteQueue.episodes(startingAt: start, index: index, list: list))
    #expect(queue.count == RemoteQueue.maxItems)
    #expect(queue == Array(all.reversed().prefix(RemoteQueue.maxItems)))
  }

  @Test func theStoriesTimerFlagsTheItemAfterTheNthOfTheList() throws {
    let index = Self.index(seasons: 1, perSeason: 5)
    let list = PlayList(ids: ["big-s1-e5", "big-s1-e2", "other-s1-e1", "big-s1-e1"])
    let start = try #require(index.episode("big-s1-e5"))
    func items(_ timer: SleepTimerMode, number: Int = 1) -> [AudioQueueItem] {
      RemoteQueue.items(
        startingAt: start, index: index, endpoint: audioCDN, sleepTimer: timer,
        storyNumber: number, list: list)
    }
    #expect(items(.off).map(\.episodeId) == ["big-s1-e5", "big-s1-e2", "other-s1-e1", "big-s1-e1"])
    #expect(items(.stories(2)).map(\.autoplay) == [true, true, false, true])
    #expect(items(.stories(1)).map(\.autoplay) == [true, false, true, true])
    #expect(items(.stories(9)).map(\.autoplay) == [true, true, true, true])  // the list ends first
    #expect(items(.endOfStory).map(\.autoplay) == [true, false, true, true])
    #expect(items(.minutes(30)).map(\.episodeId) == ["big-s1-e5"])
  }
}
