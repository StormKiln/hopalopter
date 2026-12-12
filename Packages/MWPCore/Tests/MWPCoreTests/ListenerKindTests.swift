import Foundation
import Testing

@testable import MWPCore

/// A listener is a kid or a grown-up (`Profile.kind`). A profile with no kind, from an older
/// build or an older store, is a kid.
@Suite struct ListenerKindTests {
  private func profile(kind: ListenerKind? = nil) -> Profile {
    let base = Profile(
      id: "p1", name: "Ada", avatar: Avatar(symbol: "star", colorHex: "#FFAA00"), sortOrder: 2,
      updatedAt: SyncOpTests.date, deviceId: "d1", deleted: false)
    guard let kind else { return base }
    var p = base
    p.kind = kind
    return p
  }

  private func decode(_ profileJSON: String) throws -> Profile {
    let data = json(#"{"type":"profile","data":\#(profileJSON)}"#)
    guard case .profile(let p) = try SyncOp.decoder.decode(SyncOp.self, from: data) else {
      Issue.record("not a profile op")
      return profile()
    }
    return p
  }

  private let legacy =
    ##"{"id":"p1","name":"Ada","avatar":{"symbol":"star","colorHex":"#FFAA00"},"sortOrder":2,"updatedAt":"2026-12-07T19:00:00.000Z","deviceId":"d1","deleted":false"##

  @Test func aNewProfileIsAKid() {
    #expect(profile().kind == .kid)
  }

  @Test func theKindIsOnTheWire() throws {
    let kid = try SyncOp.encoder.encode(SyncOp.profile(profile(kind: .kid)))
    #expect(
      String(decoding: kid, as: UTF8.self)
        == ##"{"data":{"avatar":{"colorHex":"#FFAA00","symbol":"star"},"deleted":false,"deviceId":"d1","id":"p1","kind":"kid","name":"Ada","sortOrder":2,"updatedAt":"2026-12-07T19:00:00.000Z"},"type":"profile"}"##
    )
    let grownUp = try SyncOp.encoder.encode(SyncOp.profile(profile(kind: .grownUp)))
    #expect(String(decoding: grownUp, as: UTF8.self).contains(#""kind":"grownUp""#))
  }

  @Test(arguments: [ListenerKind.kid, .grownUp, ListenerKind(rawValue: "teen")])
  func theKindRoundTrips(kind: ListenerKind) throws {
    let op = SyncOp.profile(profile(kind: kind))
    let data = try SyncOp.encoder.encode(op)
    #expect(try SyncOp.decoder.decode(SyncOp.self, from: data) == op)
  }

  @Test func aProfileWithoutAKindIsAKid() throws {
    #expect(try decode(legacy + "}").kind == .kid)
  }

  @Test func decodesTheKind() throws {
    #expect(try decode(legacy + #","kind":"grownUp"}"#).kind == .grownUp)
    #expect(try decode(legacy + #","kind":"kid"}"#).kind == .kid)
  }

  /// A kind from a newer build is kept as it was written and still counts as a kid, so an edit
  /// that does not change it sends the same value back.
  @Test func anUnknownKindIsKeptAndIsNotAGrownUp() throws {
    let p = try decode(legacy + #","kind":"teen"}"#)
    #expect(p.kind.rawValue == "teen")
    #expect(!p.kind.isGrownUp)
    let again = try SyncOp.encoder.encode(SyncOp.profile(p))
    #expect(String(decoding: again, as: UTF8.self).contains(##""kind":"teen""##))
  }

  /// A value that is not a usable string never fails the decode (that would drop the whole
  /// profile): it is a kid, like no value.
  @Test(arguments: [
    #""""#, "null", "7", "true", "[]", #"{"a":1}"#, #""\#(String(repeating: "k", count: 33))""#,
  ])
  func anOddKindIsAKid(value: String) throws {
    #expect(try decode(legacy + #","kind":\#(value)}"#).kind == .kid)
  }

  @Test func onlyGrownUpIsAGrownUp() {
    #expect(ListenerKind.grownUp.isGrownUp)
    #expect(!ListenerKind.kid.isGrownUp)
    #expect(!ListenerKind(rawValue: "GrownUp").isGrownUp)
  }

  /// The backend decodes and re-encodes `docs/sync-wire-fixtures/profile.json` too
  /// (`backend/tests/test_wire.py`).
  @Test func sharedProfileFixtureRoundTripsIdentically() throws {
    let here = URL(fileURLWithPath: #filePath)
    let root = (0..<5).reduce(here) { url, _ in url.deletingLastPathComponent() }
    let file = root.appendingPathComponent("docs/sync-wire-fixtures/profile.json")
    let fixture = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]]
    let ops = try #require(fixture)
    #expect(ops.count == 2)
    var kinds: [ListenerKind] = []
    for obj in ops {
      let raw = try JSONSerialization.data(withJSONObject: obj, options: .sortedKeys)
      let op = try SyncOp.decoder.decode(SyncOp.self, from: raw)
      guard case .profile(let p) = op else {
        Issue.record("expected .profile, got \(op)")
        return
      }
      kinds.append(p.kind)
      let again = try SyncOp.encoder.encode(op)
      #expect(String(decoding: again, as: UTF8.self) == String(decoding: raw, as: UTF8.self))
    }
    #expect(kinds == [.kid, .grownUp])
  }
}
