import Foundation
import MWPCore
import Observation

/// Which profiles are listening on this device. Stored per device in UserDefaults, ordered
/// by the profiles' `sortOrder`, never containing deleted ids once reconciled.
@MainActor @Observable
public final class ListenerSelection {
  public static let defaultsKey = "mwp.listeners"

  public private(set) var selectedIds: [String]
  /// Last known display order of all profiles, used to keep `selectedIds` ordered.
  private var order: [String] = []
  private let defaults: UserDefaults

  public init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    self.selectedIds = defaults.stringArray(forKey: Self.defaultsKey) ?? []
  }

  public func toggle(_ id: String) {
    var set = Set(selectedIds)
    if set.contains(id) { set.remove(id) } else { set.insert(id) }
    apply(set)
  }

  /// Drops ids that are missing or deleted and re-sorts by the profiles' order.
  /// Pass `loaded: false` while profiles have not been read from the store yet: the call
  /// is then ignored, so a not-yet-loaded (empty) list cannot wipe the saved selection.
  public func reconcile(with profiles: [Profile], loaded: Bool = true) {
    guard loaded else { return }
    let live = profiles.filter { !$0.deleted }
    order = live.sorted { ($0.sortOrder, $0.id) < ($1.sortOrder, $1.id) }.map(\.id)
    apply(Set(selectedIds).intersection(order))
  }

  public func buttonTitle(names: [String]) -> String {
    switch names.count {
    case 0: return "Tap who's listening"
    case 1: return "Listen as \(names[0])"
    case 2: return "Listen with \(names[0]) and \(names[1])"
    default:
      return "Listen with \(names.dropLast().joined(separator: ", ")) and \(names[names.count - 1])"
    }
  }

  private func apply(_ set: Set<String>) {
    let rank = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
    selectedIds = set.sorted {
      (rank[$0] ?? Int.max, $0) < (rank[$1] ?? Int.max, $1)
    }
    defaults.set(selectedIds, forKey: Self.defaultsKey)
  }
}
