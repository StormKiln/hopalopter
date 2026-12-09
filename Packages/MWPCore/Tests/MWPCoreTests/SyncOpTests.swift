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
  static let listen = ListenEvent(
    id: uuid, profileId: "p1", episodeId: "e1", completedAt: date, deviceId: "d1")

  @Test(arguments: [
    SyncOp.profile(profile), .progress(progress), .state(state), .listen(listen),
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
