import Foundation
import Testing

@testable import MWPCore

@Suite struct SyncOpTests {
  static let uuid = UUID(uuidString: "A1B2C3D4-E5F6-4789-ABCD-0123456789AB")!
  static let date = Date(timeIntervalSince1970: 1_796_670_000)  // 2026-12-07T19:00:00Z

  static let profile = Profile(
    id: "p1", name: "Ada", avatar: Avatar(symbol: "star", colorHex: "#FFAA00"), sortOrder: 2,
    updatedAt: date, deviceId: "d1", deleted: false)
  static let progress = EpisodeProgress(
    profileId: "p1", episodeId: "e1", positionSec: 12.5, updatedAt: date, deviceId: "d1")
  static let state = ProfileState(
    profileId: "p1", lastEpisodeId: "e1", updatedAt: date, deviceId: "d1")
  static let favourite = Favourite(
    profileId: "p1", episodeId: "e1", isFavourite: true, updatedAt: date, deviceId: "d1")
  static let listen = ListenEvent(
    id: uuid, profileId: "p1", episodeId: "e1", completedAt: date, deviceId: "d1")

  @Test(arguments: [
    SyncOp.profile(profile), .progress(progress), .state(state), .listen(listen),
    .favourite(favourite),
    .favourite(
      Favourite(
        profileId: "p1", episodeId: "e1", isFavourite: false, updatedAt: date, deviceId: "d1")),
  ])
  func roundTrip(op: SyncOp) throws {
    let data = try SyncOp.encoder.encode(op)
    #expect(try SyncOp.decoder.decode(SyncOp.self, from: data) == op)
  }

  @Test func goldenListen() throws {
    let data = try SyncOp.encoder.encode(SyncOp.listen(Self.listen))
    #expect(
      String(decoding: data, as: UTF8.self)
        == #"{"data":{"completedAt":"2026-12-07T19:00:00.000Z","deviceId":"d1","episodeId":"e1","id":"a1b2c3d4-e5f6-4789-abcd-0123456789ab","profileId":"p1"},"type":"listen"}"#
    )
  }

  @Test func goldenProgress() throws {
    let data = try SyncOp.encoder.encode(SyncOp.progress(Self.progress))
    #expect(
      String(decoding: data, as: UTF8.self)
        == #"{"data":{"deviceId":"d1","episodeId":"e1","positionSec":12.5,"profileId":"p1","updatedAt":"2026-12-07T19:00:00.000Z"},"type":"progress"}"#
    )
  }

  @Test func goldenFavourite() throws {
    let data = try SyncOp.encoder.encode(SyncOp.favourite(Self.favourite))
    #expect(
      String(decoding: data, as: UTF8.self)
        == #"{"data":{"deviceId":"d1","episodeId":"e1","isFavourite":true,"profileId":"p1","updatedAt":"2026-12-07T19:00:00.000Z"},"type":"favourite"}"#
    )
  }

  @Test func favouriteWireTypeNamesMatchTheContract() {
    #expect(SyncOp.favourite(Self.favourite).wireType == "favourite")
    #expect(SyncOp.profile(Self.profile).wireType == "profile")
    #expect(SyncOp.progress(Self.progress).wireType == "progress")
    #expect(SyncOp.state(Self.state).wireType == "state")
    #expect(SyncOp.listen(Self.listen).wireType == "listen")
  }

  /// `docs/sync-wire-fixtures/favourite.json` is also decoded and re-encoded by the backend
  /// (`backend/tests/test_wire.py`): both sides must reproduce it exactly.
  @Test func sharedFavouriteFixtureRoundTripsIdentically() throws {
    let here = URL(fileURLWithPath: #filePath)  // .../Packages/MWPCore/Tests/MWPCoreTests/x.swift
    let root = (0..<5).reduce(here) { url, _ in url.deletingLastPathComponent() }
    let file = root.appendingPathComponent("docs/sync-wire-fixtures/favourite.json")
    let fixture = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]]
    let ops = try #require(fixture)
    #expect(ops.count == 2)
    var decoded: [Bool] = []
    for obj in ops {
      let raw = try JSONSerialization.data(withJSONObject: obj, options: .sortedKeys)
      let op = try SyncOp.decoder.decode(SyncOp.self, from: raw)
      guard case .favourite(let f) = op else {
        Issue.record("expected .favourite, got \(op)")
        return
      }
      decoded.append(f.isFavourite)
      let again = try SyncOp.encoder.encode(op)
      #expect(String(decoding: again, as: UTF8.self) == String(decoding: raw, as: UTF8.self))
    }
    #expect(decoded == [true, false])
  }

  @Test func favouriteWithoutABoolIsUndecodable() {
    for bad in ["\"true\"", "1", "null"] {
      let data = json(
        #"{"type":"favourite","data":{"profileId":"p1","episodeId":"e1","isFavourite":\#(bad),"updatedAt":"2026-12-07T19:00:00.000Z","deviceId":"d1"}}"#
      )
      #expect(throws: DecodingError.self) { try SyncOp.decoder.decode(SyncOp.self, from: data) }
    }
  }

  @Test func subMillisecondDateIsFlooredOnWire() throws {
    var s = Self.state
    s.updatedAt = Self.date.addingTimeInterval(0.1239)
    let data = try SyncOp.encoder.encode(SyncOp.state(s))
    #expect(String(decoding: data, as: UTF8.self).contains("2026-12-07T19:00:00.123Z"))
    let back = try SyncOp.decoder.decode(SyncOp.self, from: data)
    guard case .state(let decoded) = back else {
      Issue.record("expected .state, got \(back)")
      return
    }
    #expect(epochMillis(decoded.updatedAt) == epochMillis(Self.date) + 123)
  }

  private func stateJSON(_ iso: String) -> Data {
    json(
      #"{"type":"state","data":{"profileId":"p1","lastEpisodeId":"e1","updatedAt":"\#(iso)","deviceId":"d1"}}"#
    )
  }

  @Test func decodeEncodeIsStableAtTwoMs() throws {
    let iso = "2026-12-07T19:00:00.002Z"
    let op = try SyncOp.decoder.decode(SyncOp.self, from: stateJSON(iso))
    guard case .state(let s) = op else {
      Issue.record("expected .state, got \(op)")
      return
    }
    #expect(epochMillis(s.updatedAt) == epochMillis(Self.date) + 2)
    let out = String(decoding: try SyncOp.encoder.encode(op), as: UTF8.self)
    #expect(out.contains(iso))
  }

  @Test func decodeEncodeIsStableForEveryMillisecond() throws {
    for ms in 0..<1000 {
      let iso = "2026-12-07T19:00:00.\(String(format: "%03d", ms))Z"
      let op = try SyncOp.decoder.decode(SyncOp.self, from: stateJSON(iso))
      let out = String(decoding: try SyncOp.encoder.encode(op), as: UTF8.self)
      #expect(out.contains(iso), "ms \(ms)")
    }
  }

  @Test func listenWireKeysMatchListenEvent() throws {
    let data = try SyncOp.encoder.encode(SyncOp.listen(Self.listen))
    let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    let inner = obj?["data"] as? [String: Any]
    #expect(
      Set(inner?.keys.map { $0 } ?? []) == [
        "completedAt", "deviceId", "episodeId", "id", "profileId",
      ])
  }

  @Test func decodesDateWithoutFractionalSeconds() throws {
    let data = json(
      #"{"type":"state","data":{"profileId":"p1","lastEpisodeId":"e1","updatedAt":"2026-12-07T19:00:00Z","deviceId":"d1"}}"#
    )
    #expect(try SyncOp.decoder.decode(SyncOp.self, from: data) == .state(Self.state))
  }

  @Test func unknownTypeThrows() {
    let data = json(#"{"type":"bogus","data":{}}"#)
    #expect(throws: DecodingError.self) { try SyncOp.decoder.decode(SyncOp.self, from: data) }
  }
}
