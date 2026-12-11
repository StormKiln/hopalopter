import Foundation

public struct Avatar: Codable, Sendable, Equatable {
  public var symbol: String
  public var colorHex: String

  public init(symbol: String, colorHex: String) {
    self.symbol = symbol
    self.colorHex = colorHex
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

  public init(
    id: String, name: String, avatar: Avatar, sortOrder: Int, updatedAt: Date, deviceId: String,
    deleted: Bool
  ) {
    self.id = id
    self.name = name
    self.avatar = avatar
    self.sortOrder = sortOrder
    self.updatedAt = updatedAt
    self.deviceId = deviceId
    self.deleted = deleted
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
