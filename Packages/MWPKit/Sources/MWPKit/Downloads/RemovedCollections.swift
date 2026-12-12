import Foundation

/// Collections whose downloads the user removed, kept across launches so nothing downloads them
/// again behind the user's back. A collection leaves the set when the user plays a story in it
/// or asks to download everything. The same set, under `storiesKey`, holds the single stories the
/// user removed (they leave it when the user downloads them again).
@MainActor public final class RemovedCollections {
  public static let defaultKey = "mwp.downloads.removedCollections"
  public static let storiesKey = "mwp.downloads.removedStories"

  private let defaults: UserDefaults
  private let key: String
  public private(set) var ids: Set<String>

  public init(defaults: UserDefaults = .standard, key: String = RemovedCollections.defaultKey) {
    self.defaults = defaults
    self.key = key
    ids = Set(defaults.stringArray(forKey: key) ?? [])
  }

  public func contains(_ id: String) -> Bool { ids.contains(id) }

  public func insert(_ id: String) {
    guard ids.insert(id).inserted else { return }
    save()
  }

  public func remove(_ id: String) {
    guard ids.remove(id) != nil else { return }
    save()
  }

  public func removeAll() {
    guard !ids.isEmpty else { return }
    ids = []
    save()
  }

  private func save() { defaults.set(ids.sorted(), forKey: key) }
}
