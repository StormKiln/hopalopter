import Foundation
import SwiftData

@Model final class ProfileRecord {
  #Unique<ProfileRecord>([\.id])
  var id: String = ""
  var name: String = ""
  var avatarSymbol: String = ""
  var avatarColorHex: String = ""
  var sortOrder: Int = 0
  var updatedAt: Date = Date(timeIntervalSince1970: 0)
  var deviceId: String = ""
  var deleted: Bool = false
  /// `ListenerKind.rawValue`, whatever was written (an unknown kind is kept). Added after the
  /// first release: stores from before it open with the default, a kid
  /// (`SwiftDataMigrationTests`).
  var kind: String = ListenerKind.kid.rawValue

  init(_ p: Profile) {
    id = p.id
    apply(p)
  }

  func apply(_ p: Profile) {
    name = p.name
    avatarSymbol = p.avatar.symbol
    avatarColorHex = p.avatar.colorHex
    sortOrder = p.sortOrder
    updatedAt = p.updatedAt
    deviceId = p.deviceId
    deleted = p.deleted
    kind = p.kind.rawValue
  }

  var value: Profile {
    Profile(
      id: id, name: name, avatar: Avatar(symbol: avatarSymbol, colorHex: avatarColorHex),
      sortOrder: sortOrder, updatedAt: updatedAt, deviceId: deviceId, deleted: deleted,
      kind: ListenerKind(rawValue: kind.isEmpty ? ListenerKind.kid.rawValue : kind))
  }
}

@Model final class ProgressRecord {
  #Unique<ProgressRecord>([\.profileId, \.episodeId])
  var profileId: String = ""
  var episodeId: String = ""
  var positionSec: Double = 0
  var updatedAt: Date = Date(timeIntervalSince1970: 0)
  var deviceId: String = ""

  init(_ p: EpisodeProgress) {
    profileId = p.profileId
    episodeId = p.episodeId
    apply(p)
  }

  func apply(_ p: EpisodeProgress) {
    positionSec = p.positionSec
    updatedAt = p.updatedAt
    deviceId = p.deviceId
  }

  var value: EpisodeProgress {
    EpisodeProgress(
      profileId: profileId, episodeId: episodeId, positionSec: positionSec, updatedAt: updatedAt,
      deviceId: deviceId)
  }
}

@Model final class StateRecord {
  #Unique<StateRecord>([\.profileId])
  var profileId: String = ""
  var lastEpisodeId: String = ""
  var updatedAt: Date = Date(timeIntervalSince1970: 0)
  var deviceId: String = ""

  init(_ s: ProfileState) {
    profileId = s.profileId
    apply(s)
  }

  func apply(_ s: ProfileState) {
    lastEpisodeId = s.lastEpisodeId
    updatedAt = s.updatedAt
    deviceId = s.deviceId
  }

  var value: ProfileState {
    ProfileState(
      profileId: profileId, lastEpisodeId: lastEpisodeId, updatedAt: updatedAt, deviceId: deviceId)
  }
}

@Model final class FavouriteRecord {
  #Unique<FavouriteRecord>([\.profileId, \.episodeId])
  var profileId: String = ""
  var episodeId: String = ""
  var isFavourite: Bool = false
  var updatedAt: Date = Date(timeIntervalSince1970: 0)
  var deviceId: String = ""

  init(_ f: Favourite) {
    profileId = f.profileId
    episodeId = f.episodeId
    apply(f)
  }

  func apply(_ f: Favourite) {
    isFavourite = f.isFavourite
    updatedAt = f.updatedAt
    deviceId = f.deviceId
  }

  var value: Favourite {
    Favourite(
      profileId: profileId, episodeId: episodeId, isFavourite: isFavourite, updatedAt: updatedAt,
      deviceId: deviceId)
  }
}

@Model final class ListenRecord {
  #Unique<ListenRecord>([\.id])
  var id: UUID = UUID()
  var profileId: String = ""
  var episodeId: String = ""
  var completedAt: Date = Date(timeIntervalSince1970: 0)
  var deviceId: String = ""

  init(_ e: ListenEvent) {
    id = e.id
    profileId = e.profileId
    episodeId = e.episodeId
    completedAt = e.completedAt
    deviceId = e.deviceId
  }
}

@Model final class OutboxRecord {
  #Unique<OutboxRecord>([\.seq])
  #Index<OutboxRecord>([\.compactionKey])
  var seq: Int = 0
  var payload: Data = Data()
  /// Set when `payload` failed to decode; kept for inspection, excluded from `pending`.
  var quarantined: Bool = false
  /// `SyncOp.compactionKey` of the payload (nil for listens and rows written before it existed).
  var compactionKey: String?

  init(seq: Int, payload: Data, compactionKey: String? = nil) {
    self.seq = seq
    self.payload = payload
    self.compactionKey = compactionKey
  }
}

/// One-row, never-deleted high-water mark so outbox `seq` stays monotonic across drains.
@Model final class OutboxCounterRecord {
  var nextSeq: Int = 1

  init(nextSeq: Int = 1) { self.nextSeq = nextSeq }
}
