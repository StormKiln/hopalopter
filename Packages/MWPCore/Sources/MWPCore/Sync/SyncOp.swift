import Foundation

/// A queued local write, sent to the backend as `{"type": ..., "data": {...}}`.
///
/// This JSON is a cross-language contract with the Python backend: camelCase keys,
/// dates as ISO-8601 UTC with exactly three fractional digits (`...:00.000Z`),
/// lowercase UUIDs.
public enum SyncOp: Codable, Sendable, Equatable {
  case profile(Profile)
  case progress(EpisodeProgress)
  case state(ProfileState)
  case listen(ListenEvent)
  case favourite(Favourite)

  /// The `type` string on the wire.
  public var wireType: String {
    switch self {
    case .profile: "profile"
    case .progress: "progress"
    case .state: "state"
    case .listen: "listen"
    case .favourite: "favourite"
    }
  }

  private enum CodingKeys: String, CodingKey { case type, data }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let type = try c.decode(String.self, forKey: .type)
    switch type {
    case "profile": self = .profile(try c.decode(Profile.self, forKey: .data))
    case "progress": self = .progress(try c.decode(EpisodeProgress.self, forKey: .data))
    case "state": self = .state(try c.decode(ProfileState.self, forKey: .data))
    case "listen": self = .listen(try c.decode(ListenEvent.self, forKey: .data))
    case "favourite": self = .favourite(try c.decode(Favourite.self, forKey: .data))
    default:
      throw DecodingError.dataCorruptedError(
        forKey: .type, in: c, debugDescription: "Unknown SyncOp type '\(type)'")
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(wireType, forKey: .type)
    switch self {
    case .profile(let v): try c.encode(v, forKey: .data)
    case .progress(let v): try c.encode(v, forKey: .data)
    case .state(let v): try c.encode(v, forKey: .data)
    case .listen(let v): try c.encode(ListenWire(v), forKey: .data)
    case .favourite(let v): try c.encode(v, forKey: .data)
    }
  }

  /// Fresh coder each call (JSONEncoder is not Sendable).
  public static var encoder: JSONEncoder {
    let e = JSONEncoder()
    e.outputFormatting = [.sortedKeys]
    e.dateEncodingStrategy = .custom { date, enc in
      var c = enc.singleValueContainer()
      try c.encode(WireDate.string(from: date))
    }
    return e
  }

  public static var decoder: JSONDecoder {
    let d = JSONDecoder()
    d.dateDecodingStrategy = .custom { dec in
      let s = try dec.singleValueContainer().decode(String.self)
      guard let date = WireDate.date(from: s) else {
        throw DecodingError.dataCorrupted(
          .init(codingPath: dec.codingPath, debugDescription: "Invalid ISO-8601 date '\(s)'"))
      }
      return date
    }
    return d
  }
}

/// Mirrors `ListenEvent`'s fields exactly (update both together); `UUID`'s default Codable output is uppercase; the wire format is lowercase.
private struct ListenWire: Encodable {
  let id: String
  let profileId: String
  let episodeId: String
  let completedAt: Date
  let deviceId: String

  init(_ v: ListenEvent) {
    id = v.id.uuidString.lowercased()
    profileId = v.profileId
    episodeId = v.episodeId
    completedAt = v.completedAt
    deviceId = v.deviceId
  }
}

private enum WireDate {
  /// Floors to the millisecond (matching `Merge.wins`) and renders `...SS.mmmZ` in UTC.
  static func string(from date: Date) -> String {
    let totalMs = Int(epochMillis(date))
    var secs = totalMs / 1000
    var ms = totalMs % 1000
    if ms < 0 {
      ms += 1000
      secs -= 1
    }
    let base = Date(timeIntervalSince1970: Double(secs)).formatted(
      Date.ISO8601FormatStyle(timeZone: .gmt))
    // base is "YYYY-MM-DDTHH:MM:SSZ"
    let head = base.dropLast()
    let frac = String(ms)
    return head + "." + String(repeating: "0", count: 3 - frac.count) + frac + "Z"
  }

  static func date(from s: String) -> Date? {
    if let d = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .gmt)
      .parse(s)
    {
      return d
    }
    return try? Date.ISO8601FormatStyle(timeZone: .gmt).parse(s)
  }
}
