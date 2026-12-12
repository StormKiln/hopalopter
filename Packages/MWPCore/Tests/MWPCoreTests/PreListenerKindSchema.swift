import Foundation
import SwiftData

/// A frozen copy of the SwiftData models as the last release before listeners had a kind
/// (kid or grown-up) shipped them: the one change from today's models is that `ProfileRecord`
/// has no `kind`. Never edit these to follow `SwiftDataRecords.swift`: they stand for stores
/// already on people's devices, which the current schema must keep opening
/// (`SwiftDataMigrationTests`).
enum PreListenerKindSchema {
  static let schema = Schema([
    ProfileRecord.self, ProgressRecord.self, StateRecord.self, FavouriteRecord.self,
    ListenRecord.self, OutboxRecord.self, OutboxCounterRecord.self,
  ])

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

    init(id: String, name: String, symbol: String, colorHex: String, updatedAt: Date) {
      self.id = id
      self.name = name
      self.avatarSymbol = symbol
      self.avatarColorHex = colorHex
      self.updatedAt = updatedAt
    }
  }

  @Model final class ProgressRecord {
    #Unique<ProgressRecord>([\.profileId, \.episodeId])
    var profileId: String = ""
    var episodeId: String = ""
    var positionSec: Double = 0
    var updatedAt: Date = Date(timeIntervalSince1970: 0)
    var deviceId: String = ""

    init(profileId: String, episodeId: String, positionSec: Double, updatedAt: Date) {
      self.profileId = profileId
      self.episodeId = episodeId
      self.positionSec = positionSec
      self.updatedAt = updatedAt
    }
  }

  @Model final class StateRecord {
    #Unique<StateRecord>([\.profileId])
    var profileId: String = ""
    var lastEpisodeId: String = ""
    var updatedAt: Date = Date(timeIntervalSince1970: 0)
    var deviceId: String = ""

    init() {}
  }

  @Model final class FavouriteRecord {
    #Unique<FavouriteRecord>([\.profileId, \.episodeId])
    var profileId: String = ""
    var episodeId: String = ""
    var isFavourite: Bool = false
    var updatedAt: Date = Date(timeIntervalSince1970: 0)
    var deviceId: String = ""

    init(profileId: String, episodeId: String, isFavourite: Bool, updatedAt: Date) {
      self.profileId = profileId
      self.episodeId = episodeId
      self.isFavourite = isFavourite
      self.updatedAt = updatedAt
    }
  }

  @Model final class ListenRecord {
    #Unique<ListenRecord>([\.id])
    var id: UUID = UUID()
    var profileId: String = ""
    var episodeId: String = ""
    var completedAt: Date = Date(timeIntervalSince1970: 0)
    var deviceId: String = ""

    init(profileId: String, episodeId: String, completedAt: Date) {
      self.profileId = profileId
      self.episodeId = episodeId
      self.completedAt = completedAt
    }
  }

  @Model final class OutboxRecord {
    #Unique<OutboxRecord>([\.seq])
    #Index<OutboxRecord>([\.compactionKey])
    var seq: Int = 0
    var payload: Data = Data()
    var quarantined: Bool = false
    var compactionKey: String?

    init(seq: Int, payload: Data, compactionKey: String?) {
      self.seq = seq
      self.payload = payload
      self.compactionKey = compactionKey
    }
  }

  @Model final class OutboxCounterRecord {
    var nextSeq: Int = 1

    init(nextSeq: Int) { self.nextSeq = nextSeq }
  }
}
