import Foundation

public actor InMemoryFamilyStore: FamilyStore {
  private struct Key: Hashable {
    let profileId: String
    let episodeId: String
  }

  private var profilesByID: [String: Profile] = [:]
  private var progressByKey: [Key: EpisodeProgress] = [:]
  private var statesByProfile: [String: ProfileState] = [:]
  private var favouritesByKey: [Key: Favourite] = [:]
  private var events: [UUID: ListenEvent] = [:]

  public init() {}

  public func profiles() async throws -> [Profile] {
    profilesByID.values
      .filter { !$0.deleted }
      .sorted { ($0.sortOrder, $0.id) < ($1.sortOrder, $1.id) }
  }

  public func upsert(_ p: Profile) async throws {
    if let old = profilesByID[p.id],
      !Merge.wins((p.updatedAt, p.deviceId), over: (old.updatedAt, old.deviceId))
    {
      if Merge.fillsInKind(p, over: old) { profilesByID[p.id]?.kind = p.kind }
      return
    }
    profilesByID[p.id] = p
  }

  public func progress(profileId: String, episodeId: String) async throws -> EpisodeProgress? {
    progressByKey[Key(profileId: profileId, episodeId: episodeId)]
  }

  public func upsert(_ p: EpisodeProgress) async throws {
    let key = Key(profileId: p.profileId, episodeId: p.episodeId)
    if let old = progressByKey[key],
      !Merge.wins((p.updatedAt, p.deviceId), over: (old.updatedAt, old.deviceId))
    {
      return
    }
    progressByKey[key] = p
  }

  public func state(profileId: String) async throws -> ProfileState? {
    statesByProfile[profileId]
  }

  public func upsert(_ s: ProfileState) async throws {
    if let old = statesByProfile[s.profileId],
      !Merge.wins((s.updatedAt, s.deviceId), over: (old.updatedAt, old.deviceId))
    {
      return
    }
    statesByProfile[s.profileId] = s
  }

  public func favourite(profileId: String, episodeId: String) async throws -> Favourite? {
    favouritesByKey[Key(profileId: profileId, episodeId: episodeId)]
  }

  public func setFavourite(_ f: Favourite) async throws {
    let key = Key(profileId: f.profileId, episodeId: f.episodeId)
    if let old = favouritesByKey[key],
      !Merge.wins((f.updatedAt, f.deviceId), over: (old.updatedAt, old.deviceId))
    {
      return
    }
    favouritesByKey[key] = f
  }

  public func favourites(profileId: String) async throws -> [Favourite] {
    if profilesByID[profileId]?.deleted == true { return [] }
    return favouritesByKey.values
      .filter { $0.profileId == profileId && $0.isFavourite }
      .sorted { $0.episodeId < $1.episodeId }
  }

  public func insert(_ e: ListenEvent) async throws {
    if events[e.id] == nil { events[e.id] = e }
  }

  public func listenCount(profileId: String, episodeId: String) async throws -> Int {
    events.values.filter { $0.profileId == profileId && $0.episodeId == episodeId }.count
  }

  public func lastListen(profileId: String, episodeId: String) async throws -> Date? {
    events.values.filter { $0.profileId == profileId && $0.episodeId == episodeId }
      .map(\.completedAt).max()
  }

  public func removeAll() async throws {
    profilesByID = [:]
    progressByKey = [:]
    statesByProfile = [:]
    favouritesByKey = [:]
    events = [:]
  }
}
