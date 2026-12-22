import Foundation
import SwiftData

/// Persistent `FamilyStore`. Mirrors `InMemoryFamilyStore` semantics; every LWW decision goes
/// through `Merge.wins`. Correctness does not rely on `#Unique`: each write fetches first.
///
/// Use one family-store actor per `ModelContainer`: `#Unique` upserts across separate contexts
/// would bypass `Merge.wins`.
@ModelActor public actor SwiftDataFamilyStore: FamilyStore {
  public static func make(inMemory: Bool) throws -> SwiftDataFamilyStore {
    SwiftDataFamilyStore(modelContainer: try SwiftDataStack.makeContainer(inMemory: inMemory))
  }

  public func profiles() async throws -> [Profile] {
    let rows = try modelContext.fetch(
      FetchDescriptor<ProfileRecord>(predicate: #Predicate { !$0.deleted }))
    return rows.map(\.value).sorted { ($0.sortOrder, $0.id) < ($1.sortOrder, $1.id) }
  }

  public func upsert(_ p: Profile) async throws {
    let id = p.id
    let old = try modelContext.fetch(
      FetchDescriptor<ProfileRecord>(predicate: #Predicate { $0.id == id })
    ).first
    if let old {
      guard Merge.wins((p.updatedAt, p.deviceId), over: (old.updatedAt, old.deviceId)) else {
        if Merge.fillsInKind(p, over: old.value) {
          old.kind = p.kind.rawValue
          try modelContext.save()
        }
        return
      }
      old.apply(p)
    } else {
      modelContext.insert(ProfileRecord(p))
    }
    try modelContext.save()
  }

  public func progress(profileId: String, episodeId: String) async throws -> EpisodeProgress? {
    try fetchProgress(profileId, episodeId)?.value
  }

  private func fetchProgress(_ profileId: String, _ episodeId: String) throws -> ProgressRecord? {
    try modelContext.fetch(
      FetchDescriptor<ProgressRecord>(
        predicate: #Predicate { $0.profileId == profileId && $0.episodeId == episodeId })
    ).first
  }

  public func upsert(_ p: EpisodeProgress) async throws {
    try await upsert([p])
  }

  /// One transaction for the whole batch (one fetch per place, one save).
  public func upsert(_ ps: [EpisodeProgress]) async throws {
    // Saved whole or dropped whole: a batch that fails part way (a fetch or the save) must not
    // leave its changes pending in the context, to be saved by some later, unrelated write.
    do {
      var changed = false
      for p in ps {
        if let old = try fetchProgress(p.profileId, p.episodeId) {
          guard Merge.wins((p.updatedAt, p.deviceId), over: (old.updatedAt, old.deviceId))
          else { continue }
          old.apply(p)
        } else {
          modelContext.insert(ProgressRecord(p))
        }
        changed = true
      }
      guard changed else { return }
      try modelContext.save()
    } catch {
      modelContext.rollback()
      throw error
    }
  }

  /// Counts this store's saves from now on (tests pin one save per batch).
  func countSaves() -> SaveCounter { SaveCounter(context: modelContext) }

  public func state(profileId: String) async throws -> ProfileState? {
    try fetchState(profileId)?.value
  }

  private func fetchState(_ profileId: String) throws -> StateRecord? {
    try modelContext.fetch(
      FetchDescriptor<StateRecord>(predicate: #Predicate { $0.profileId == profileId })
    ).first
  }

  public func upsert(_ s: ProfileState) async throws {
    if let old = try fetchState(s.profileId) {
      guard Merge.wins((s.updatedAt, s.deviceId), over: (old.updatedAt, old.deviceId)) else {
        return
      }
      old.apply(s)
    } else {
      modelContext.insert(StateRecord(s))
    }
    try modelContext.save()
  }

  public func favourite(profileId: String, episodeId: String) async throws -> Favourite? {
    try fetchFavourite(profileId, episodeId)?.value
  }

  private func fetchFavourite(_ profileId: String, _ episodeId: String) throws
    -> FavouriteRecord?
  {
    try modelContext.fetch(
      FetchDescriptor<FavouriteRecord>(
        predicate: #Predicate { $0.profileId == profileId && $0.episodeId == episodeId })
    ).first
  }

  public func setFavourite(_ f: Favourite) async throws {
    if let old = try fetchFavourite(f.profileId, f.episodeId) {
      guard Merge.wins((f.updatedAt, f.deviceId), over: (old.updatedAt, old.deviceId)) else {
        return
      }
      old.apply(f)
    } else {
      modelContext.insert(FavouriteRecord(f))
    }
    try modelContext.save()
  }

  public func favourites(profileId: String) async throws -> [Favourite] {
    let tombstones = try modelContext.fetchCount(
      FetchDescriptor<ProfileRecord>(
        predicate: #Predicate { $0.id == profileId && $0.deleted }))
    if tombstones > 0 { return [] }
    let rows = try modelContext.fetch(
      FetchDescriptor<FavouriteRecord>(
        predicate: #Predicate { $0.profileId == profileId && $0.isFavourite }))
    return rows.map(\.value).sorted { $0.episodeId < $1.episodeId }
  }

  public func insert(_ e: ListenEvent) async throws {
    let id = e.id
    let existing = try modelContext.fetchCount(
      FetchDescriptor<ListenRecord>(predicate: #Predicate { $0.id == id }))
    guard existing == 0 else { return }
    modelContext.insert(ListenRecord(e))
    try modelContext.save()
  }

  public func listenCount(profileId: String, episodeId: String) async throws -> Int {
    try modelContext.fetchCount(
      FetchDescriptor<ListenRecord>(
        predicate: #Predicate { $0.profileId == profileId && $0.episodeId == episodeId }))
  }

  public func lastListen(profileId: String, episodeId: String) async throws -> Date? {
    var latest = FetchDescriptor<ListenRecord>(
      predicate: #Predicate { $0.profileId == profileId && $0.episodeId == episodeId },
      sortBy: [SortDescriptor(\.completedAt, order: .reverse)])
    latest.fetchLimit = 1
    return try modelContext.fetch(latest).first?.completedAt
  }

  public func removeAll() async throws {
    do {
      try modelContext.delete(model: ProfileRecord.self)
      try modelContext.delete(model: ProgressRecord.self)
      try modelContext.delete(model: StateRecord.self)
      try modelContext.delete(model: FavouriteRecord.self)
      try modelContext.delete(model: ListenRecord.self)
      try modelContext.save()
    } catch {
      modelContext.rollback()
      throw error
    }
  }
}
