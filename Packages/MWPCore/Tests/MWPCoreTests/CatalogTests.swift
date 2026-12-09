import Foundation
import Testing

@testable import MWPCore

@Suite struct CatalogTests {
  @Test func decodesFixture() throws {
    let c = try Catalog.decode(from: fixture("catalog"))
    #expect(c.version == 1)
    #expect(c.collections.count == 2)
    #expect(c.seasons.count == 3)
    #expect(c.episodes.count == 4)
    #expect(c.episodes.first { $0.id == "legends-s2-e01" }?.format == .mp3)
    #expect(c.episodes.first { $0.id == "legends-s1-e01" }?.artwork == nil)
    #expect(c.episodes.first { $0.id == "legends-s1-e02" }?.durationSec == 840.5)
    #expect(c.collections.first { $0.id == "tales" }?.subtitle == nil)
  }

  private func episodeJSON(format: String) -> Data {
    json(
      #"""
      {"version":1,"collections":[],"seasons":[],"episodes":[
      {"id":"e","seasonId":"s","number":1,"title":"T","durationSec":1,"audioPath":"a.\#(format)","format":"\#(format)","sizeBytes":1,"sha256":"x","order":1}]}
      """#)
  }

  @Test func rejectsUnknownFormat() {
    #expect(throws: DecodingError.self) { try Catalog.decode(from: episodeJSON(format: "wav")) }
  }

  @Test func acceptsKnownFormat() throws {
    let c = try Catalog.decode(from: episodeJSON(format: "m4a"))
    #expect(c.episodes.first?.format == .m4a)
  }
}
