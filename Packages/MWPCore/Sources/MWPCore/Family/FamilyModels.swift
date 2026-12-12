import Foundation

public struct Avatar: Codable, Sendable, Equatable {
  public var symbol: String
  public var colorHex: String

  public init(symbol: String, colorHex: String) {
    self.symbol = symbol
    self.colorHex = colorHex
  }
}

/// Whether a listener is a child or a grown-up. Kid mode only offers kids.
///
/// A listener with no kind (a profile saved or synced by a build from before kinds, or any value
/// this build does not know) is a kid, so kid mode never suddenly lists nobody.
public enum ListenerKind: String, Codable, Sendable, Equatable, CaseIterable {
  case kid
  case grownUp

  /// Decoding never fails: a value that is not one of the cases is a kid, so one odd profile
  /// from a newer build cannot make a sync change undecodable.
  public init(from decoder: any Decoder) throws {
    let raw = try? decoder.singleValueContainer().decode(String.self)
    self = raw.flatMap(ListenerKind.init(rawValue:)) ?? .kid
  }
}

public struct Profile: Codable, Sendable, Equatable, Identifiable {
  public var id: String
  public var name: String
  public var avatar: Avatar
  public var sortOrder: Int
  public var updatedAt: Date
  /// Device that last edited this profile; tie-breaker for last-writer-wins.
  public var deviceId: String
  public var deleted: Bool
  /// Syncs with the rest of the profile (last-writer-wins). Older builds ignore it on the wire.
  public var kind: ListenerKind

  public init(
    id: String, name: String, avatar: Avatar, sortOrder: Int, updatedAt: Date, deviceId: String,
    deleted: Bool, kind: ListenerKind = .kid
  ) {
    self.id = id
    self.name = name
    self.avatar = avatar
    self.sortOrder = sortOrder
    self.updatedAt = updatedAt
    self.deviceId = deviceId
    self.deleted = deleted
    self.kind = kind
  }

  private enum CodingKeys: String, CodingKey {
    case id, name, avatar, sortOrder, updatedAt, deviceId, deleted, kind
  }

  /// `kind` is optional on the wire: a profile from an older build has none.
  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(String.self, forKey: .id)
    name = try c.decode(String.self, forKey: .name)
    avatar = try c.decode(Avatar.self, forKey: .avatar)
    sortOrder = try c.decode(Int.self, forKey: .sortOrder)
    updatedAt = try c.decode(Date.self, forKey: .updatedAt)
    deviceId = try c.decode(String.self, forKey: .deviceId)
    deleted = try c.decode(Bool.self, forKey: .deleted)
    kind = try c.decodeIfPresent(ListenerKind.self, forKey: .kind) ?? .kid
  }
}

public struct EpisodeProgress: Codable, Sendable, Equatable {
  public var profileId: String
  public var episodeId: String
  public var positionSec: Double
  public var updatedAt: Date
  public var deviceId: String

  public init(
    profileId: String, episodeId: String, positionSec: Double, updatedAt: Date, deviceId: String
  ) {
    self.profileId = profileId
    self.episodeId = episodeId
    self.positionSec = positionSec
    self.updatedAt = updatedAt
    self.deviceId = deviceId
  }
}

public struct ListenEvent: Codable, Sendable, Equatable, Identifiable {
  public var id: UUID
  public var profileId: String
  public var episodeId: String
  public var completedAt: Date
  public var deviceId: String

  public init(id: UUID, profileId: String, episodeId: String, completedAt: Date, deviceId: String) {
    self.id = id
    self.profileId = profileId
    self.episodeId = episodeId
    self.completedAt = completedAt
    self.deviceId = deviceId
  }
}

/// A listener's heart on a story. Un-hearting is a write (`isFavourite: false`), not a delete,
/// so it wins or loses last-writer-wins like any other change.
public struct Favourite: Codable, Sendable, Equatable {
  public var profileId: String
  public var episodeId: String
  public var isFavourite: Bool
  public var updatedAt: Date
  public var deviceId: String

  public init(
    profileId: String, episodeId: String, isFavourite: Bool, updatedAt: Date, deviceId: String
  ) {
    self.profileId = profileId
    self.episodeId = episodeId
    self.isFavourite = isFavourite
    self.updatedAt = updatedAt
    self.deviceId = deviceId
  }
}

public struct ProfileState: Codable, Sendable, Equatable {
  public var profileId: String
  public var lastEpisodeId: String
  public var updatedAt: Date
  public var deviceId: String

  public init(profileId: String, lastEpisodeId: String, updatedAt: Date, deviceId: String) {
    self.profileId = profileId
    self.lastEpisodeId = lastEpisodeId
    self.updatedAt = updatedAt
    self.deviceId = deviceId
  }
}
