import Foundation
import MWPCore
import Observation

/// Which profiles are listening on this device. Stored per device in UserDefaults, ordered
/// by the profiles' `sortOrder`, never containing deleted ids once reconciled.
///
/// While kid mode is on the selection is that one profile and cannot be changed. The grown-ups'
/// own selection is kept (and still pruned of deleted ids) and comes back when kid mode ends.
@MainActor @Observable
public final class ListenerSelection {
  public static let defaultsKey = "mwp.listeners"

  public let kidMode: KidModeState
  /// The grown-ups' selection: the saved one, unchanged while kid mode is on.
  private var grownUpIds: [String]
  public var selectedIds: [String] { kidMode.profileId.map { [$0] } ?? grownUpIds }
  /// Last known display order of all profiles, used to keep `selectedIds` ordered.
  private var order: [String] = []
  private let defaults: UserDefaults

  public init(defaults: UserDefaults) {
    self.defaults = defaults
    self.kidMode = KidModeState(defaults: defaults)
    self.grownUpIds = defaults.stringArray(forKey: Self.defaultsKey) ?? []
  }

  /// Ignored while kid mode is on.
  public func toggle(_ id: String) {
    guard !kidMode.isOn else { return }
    var set = Set(selectedIds)
    if set.contains(id) { set.remove(id) } else { set.insert(id) }
    apply(set)
  }

  /// Drops ids that are missing or deleted and re-sorts by the profiles' order.
  /// Pass `loaded: false` while profiles have not been read from the store yet: the call
  /// is then ignored, so a not-yet-loaded (empty) list cannot wipe the saved selection.
  /// If kid mode's profile is gone, kid mode turns off (`KidModeState.removedNoticePending`).
  public func reconcile(with profiles: [Profile], loaded: Bool = true) {
    guard loaded else { return }
    let live = profiles.filter { !$0.deleted }
    order = live.sorted { ($0.sortOrder, $0.id) < ($1.sortOrder, $1.id) }.map(\.id)
    apply(Set(grownUpIds).intersection(order))
    if let kid = kidMode.profileId, !order.contains(kid) { kidMode.listenerRemoved() }
  }

  /// Starts kid mode for one existing profile. False (nothing changes) when `gate` is not
  /// unlocked right now, or the profile is not among the profiles last reconciled. The grown-ups'
  /// selection is kept for when it ends.
  ///
  /// `gate` is the grown-up check the caller has passed (`GrownUpGate`): it is a parameter so a
  /// path that has no gate does not compile, and a gate that is locked or has run out refuses.
  @discardableResult
  public func enterKidMode(profileId: String, gate: GrownUpGate) -> Bool {
    guard gate.isUnlocked(), order.contains(profileId) else { return false }
    kidMode.enter(profileId: profileId)
    return true
  }

  /// Ends kid mode; the grown-ups' previous selection is back. False (nothing changes) when
  /// `gate` is not unlocked right now. The grown-ups' selection may be empty: the app holds it
  /// empty while a story plays (`ListenerSync.action(holdEmptySelection:)`), so leaving never
  /// stops the story.
  ///
  /// `gate` is the grown-up check the caller has passed, as for `enterKidMode`.
  @discardableResult
  public func exitKidMode(gate: GrownUpGate) -> Bool {
    guard gate.isUnlocked(), kidMode.isOn else { return false }
    kidMode.exit()
    return true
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
    grownUpIds = set.sorted {
      (rank[$0] ?? Int.max, $0) < (rank[$1] ?? Int.max, $1)
    }
    defaults.set(grownUpIds, forKey: Self.defaultsKey)
  }
}
