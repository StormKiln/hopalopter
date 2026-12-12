import Foundation
import Testing

@testable import MWPCore

@Suite struct CatalogIndexTests {
  private func makeIndex() throws -> CatalogIndex {
    CatalogIndex(try Catalog.decode(from: fixture("catalog")))
  }

  @Test func lookups() throws {
    let idx = try makeIndex()
    #expect(idx.episode("legends-s1-e02")?.id == "legends-s1-e02")
    #expect(idx.season("tales-s1")?.collectionId == "tales")
    #expect(idx.collection("legends")?.id == "legends")
    #expect(idx.collection(forEpisode: "legends-s2-e01")?.id == "legends")
    #expect(idx.collection(forEpisode: "tales-s1-e01")?.id == "tales")
    #expect(idx.episodes(inSeason: "legends-s1").map(\.id) == ["legends-s1-e01", "legends-s1-e02"])
    #expect(idx.seasons(inCollection: "legends").map(\.id) == ["legends-s1", "legends-s2"])
    #expect(idx.episodes(inSeason: "nope").isEmpty)
    #expect(idx.seasons(inCollection: "nope").isEmpty)
  }

  @Test func nextWithinSeason() throws {
    let idx = try makeIndex()
    #expect(idx.nextEpisode(after: "legends-s1-e01")?.id == "legends-s1-e02")
  }

  @Test func nextCrossesSeason() throws {
    let idx = try makeIndex()
    #expect(idx.nextEpisode(after: "legends-s1-e02")?.id == "legends-s2-e01")
  }

  @Test func carriesOnIntoTheNextCollection() throws {
    let idx = try makeIndex()
    #expect(idx.nextEpisode(after: "legends-s2-e01")?.id == "tales-s1-e01")
  }

  @Test func stopsAfterTheLibrarysLastStory() throws {
    let idx = try makeIndex()
    #expect(idx.nextEpisode(after: "tales-s1-e01") == nil)
  }

  @Test func libraryOrderedKeepsCatalogOrderAndDropsUnknownAndDuplicateIds() throws {
    let idx = try makeIndex()
    let ids = ["tales-s1-e01", "gone", "legends-s2-e01", "legends-s1-e01", "legends-s2-e01"]
    #expect(
      idx.inLibraryOrder(ids).map(\.id) == ["legends-s1-e01", "legends-s2-e01", "tales-s1-e01"])
    #expect(idx.inLibraryOrder([]).isEmpty)
  }

  @Test func unknownEpisodeIsNil() throws {
    let idx = try makeIndex()
    #expect(idx.nextEpisode(after: "gone") == nil)
    #expect(idx.collection(forEpisode: "gone") == nil)
  }

  @Test func ordersByOrderNotArrayPosition() throws {
    let data = json(
      #"""
      {"version":1,
       "collections":[{"id":"c","title":"C","order":1}],
       "seasons":[
        {"id":"s2","collectionId":"c","number":2,"title":"S2","order":2,"sizeBytes":1},
        {"id":"s1","collectionId":"c","number":1,"title":"S1","order":1,"sizeBytes":1}],
       "episodes":[
        {"id":"s1-e3","seasonId":"s1","number":3,"title":"3","durationSec":1,"audioPath":"a","format":"m4a","sizeBytes":1,"sha256":"x","order":3},
        {"id":"s2-e1","seasonId":"s2","number":1,"title":"1","durationSec":1,"audioPath":"a","format":"m4a","sizeBytes":1,"sha256":"x","order":1},
        {"id":"s1-e1","seasonId":"s1","number":1,"title":"1","durationSec":1,"audioPath":"a","format":"m4a","sizeBytes":1,"sha256":"x","order":1},
        {"id":"s1-e2","seasonId":"s1","number":2,"title":"2","durationSec":1,"audioPath":"a","format":"m4a","sizeBytes":1,"sha256":"x","order":2}]}
      """#)
    let idx = CatalogIndex(try Catalog.decode(from: data))
    #expect(idx.seasons(inCollection: "c").map(\.id) == ["s1", "s2"])
    #expect(idx.episodes(inSeason: "s1").map(\.id) == ["s1-e1", "s1-e2", "s1-e3"])
    #expect(idx.nextEpisode(after: "s1-e3")?.id == "s2-e1")
  }

  private func ep(_ id: String, _ season: String, _ order: Int, number: Int = 1) -> String {
    #"{"id":"\#(id)","seasonId":"\#(season)","number":\#(number),"title":"t","durationSec":1,"audioPath":"a","format":"m4a","sizeBytes":1,"sha256":"x","order":\#(order)}"#
  }

  private func sn(_ id: String, _ collection: String, _ order: Int) -> String {
    #"{"id":"\#(id)","collectionId":"\#(collection)","number":\#(order),"title":"t","order":\#(order),"sizeBytes":1}"#
  }

  private func index(seasons: [String], episodes: [String]) throws -> CatalogIndex {
    let data = json(
      """
      {"version":1,"collections":[{"id":"c","title":"C","order":1}],
       "seasons":[\(seasons.joined(separator: ","))],
       "episodes":[\(episodes.joined(separator: ","))]}
      """)
    return CatalogIndex(try Catalog.decode(from: data))
  }

  @Test func orphanedEntriesYieldNil() throws {
    let idx = try index(
      seasons: [sn("s1", "c", 1), sn("lost", "missing", 1)],
      episodes: [
        ep("orphan", "nowhere", 1), ep("l1", "lost", 1), ep("l2", "lost", 2),
        ep("a", "s1", 1), ep("b", "s1", 2),
      ])
    #expect(idx.nextEpisode(after: "orphan") == nil)
    #expect(idx.collection(forEpisode: "orphan") == nil)
    #expect(idx.nextEpisode(after: "l1") == nil)
    #expect(idx.nextEpisode(after: "a")?.id == "b")
    #expect(idx.nextEpisode(after: "b") == nil)  // the orphans aren't a "next collection"
  }

  private func col(_ id: String, _ order: Int) -> String {
    #"{"id":"\#(id)","title":"\#(id)","order":\#(order)}"#
  }

  private func library(collections: [String], seasons: [String], episodes: [String]) throws
    -> CatalogIndex
  {
    let data = json(
      """
      {"version":1,"collections":[\(collections.joined(separator: ","))],
       "seasons":[\(seasons.joined(separator: ","))],
       "episodes":[\(episodes.joined(separator: ","))]}
      """)
    return CatalogIndex(try Catalog.decode(from: data))
  }

  @Test func collectionsFollowOrderNotIDOrArrayPosition() throws {
    // The ids sort the opposite way to `order`, and the array lists them out of order.
    let idx = try library(
      collections: [col("a-last", 3), col("m-middle", 2), col("z-first", 1)],
      seasons: [sn("a1", "a-last", 1), sn("m1", "m-middle", 1), sn("z1", "z-first", 1)],
      episodes: [ep("a-e1", "a1", 1), ep("m-e1", "m1", 1), ep("z-e1", "z1", 1)])
    #expect(idx.nextEpisode(after: "z-e1")?.id == "m-e1")
    #expect(idx.nextEpisode(after: "m-e1")?.id == "a-e1")
    #expect(idx.nextEpisode(after: "a-e1") == nil)
    #expect(idx.previousEpisode(before: "a-e1")?.id == "m-e1")
    #expect(idx.previousEpisode(before: "z-e1") == nil)
  }

  @Test func theOrderSkipsCollectionsWithNoStories() throws {
    // "none" has no seasons, "hollow" has only an empty season: neither is stopped at.
    let idx = try library(
      collections: [col("one", 1), col("none", 2), col("hollow", 3), col("two", 4)],
      seasons: [sn("o1", "one", 1), sn("h1", "hollow", 1), sn("t1", "two", 1)],
      episodes: [ep("o-e1", "o1", 1), ep("t-e1", "t1", 1)])
    #expect(idx.nextEpisode(after: "o-e1")?.id == "t-e1")
    #expect(idx.previousEpisode(before: "t-e1")?.id == "o-e1")
    #expect(idx.nextEpisode(after: "t-e1") == nil)
  }

  @Test func theFirstEpisodeIsTheFirstStoryOfTheFirstCollectionWithStories() throws {
    let idx = try library(
      collections: [col("none", 1), col("one", 2), col("two", 3)],
      seasons: [sn("o1", "one", 1), sn("t1", "two", 1)],
      episodes: [ep("t-e1", "t1", 1), ep("o-e2", "o1", 2), ep("o-e1", "o1", 1)])
    #expect(idx.firstEpisode?.id == "o-e1")
    #expect(idx.previousEpisode(before: "o-e1") == nil)
  }

  @Test func aLibraryWithNoStoriesHasNoFirstEpisode() throws {
    let empty = CatalogIndex(Catalog(version: 1, collections: [], seasons: [], episodes: []))
    #expect(empty.firstEpisode == nil)
    let hollow = try library(
      collections: [col("none", 1)], seasons: [sn("h1", "none", 1)], episodes: [])
    #expect(hollow.firstEpisode == nil)
  }

  @Test func skipsEmptySeasons() throws {
    let idx = try index(
      seasons: [sn("s1", "c", 1), sn("s2", "c", 2), sn("s3", "c", 3)],
      episodes: [ep("s1e1", "s1", 1), ep("s3e1", "s3", 1)])
    #expect(idx.nextEpisode(after: "s1e1")?.id == "s3e1")
  }

  @Test func tiesBreakByNumberThenID() throws {
    let idx = try index(
      seasons: [sn("s1", "c", 1)],
      episodes: [
        ep("z", "s1", 1, number: 1), ep("b", "s1", 1, number: 2), ep("a", "s1", 1, number: 2),
      ])
    #expect(idx.episodes(inSeason: "s1").map(\.id) == ["z", "a", "b"])
  }

  @Test func duplicateIDsAgreeAcrossLookups() throws {
    let idx = try index(
      seasons: [sn("s1", "c", 1)],
      episodes: [ep("a", "s1", 1), ep("a", "s1", 2), ep("b", "s1", 3)])
    #expect(idx.episodes(inSeason: "s1").map(\.id) == ["a", "b"])
    #expect(idx.episodes(inSeason: "s1").first == idx.episode("a"))
  }

  @Test func previousWithinSeasonAndAcrossSeasons() throws {
    let idx = try makeIndex()
    #expect(idx.previousEpisode(before: "legends-s1-e02")?.id == "legends-s1-e01")
    #expect(idx.previousEpisode(before: "legends-s2-e01")?.id == "legends-s1-e02")
    #expect(idx.previousEpisode(before: "legends-s1-e01") == nil)
    #expect(idx.previousEpisode(before: "tales-s1-e01")?.id == "legends-s2-e01")
    #expect(idx.previousEpisode(before: "gone") == nil)
  }

  @Test func previousSkipsEmptySeasonsAndOrphans() throws {
    let idx = try index(
      seasons: [sn("s1", "c", 1), sn("s2", "c", 2), sn("s3", "c", 3), sn("lost", "missing", 1)],
      episodes: [
        ep("s1e1", "s1", 1), ep("s1e2", "s1", 2), ep("s3e1", "s3", 1), ep("l1", "lost", 1),
        ep("l2", "lost", 2), ep("orphan", "nowhere", 1),
      ])
    #expect(idx.previousEpisode(before: "s3e1")?.id == "s1e2")
    #expect(idx.previousEpisode(before: "l2") == nil)
    #expect(idx.previousEpisode(before: "orphan") == nil)
  }
}
