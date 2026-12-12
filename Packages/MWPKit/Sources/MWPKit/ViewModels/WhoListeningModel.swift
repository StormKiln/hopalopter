import Foundation
import MWPCore
import Observation

/// "Who's listening?": the profiles to pick from and the picked set.
@MainActor @Observable public final class WhoListeningModel {
  @ObservationIgnored private let service: ProfileService
  @ObservationIgnored private let selection: ListenerSelection
  /// False until profiles were read from the store, so an empty not-yet-loaded list can't
  /// wipe the saved selection (`ListenerSelection.reconcile(with:loaded:)`).
  public private(set) var hasLoaded = false

  public init(profiles: ProfileService, selection: ListenerSelection) {
    self.service = profiles
    self.selection = selection
  }

  /// Non-deleted profiles in display order.
  public var profiles: [Profile] { service.profiles.filter { !$0.deleted } }

  public var selectedProfiles: [Profile] {
    let byId = Dictionary(profiles.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    return selection.selectedIds.compactMap { byId[$0] }
  }

  /// What "Start kid mode" does with these listeners (`KidModeStart`).
  public var kidModeStart: KidModeStart { KidModeStart(profiles: profiles) }

  public func isSelected(_ id: String) -> Bool { selection.selectedIds.contains(id) }

  public func toggle(_ id: String) { selection.toggle(id) }

  /// Someone is selected (and the profiles have loaded, so the selection is trustworthy).
  public var canListen: Bool { hasLoaded && !selectedProfiles.isEmpty }

  public var buttonTitle: String {
    selection.buttonTitle(names: selectedProfiles.map(\.name))
  }

  /// Reads profiles from the store, then drops selected ids that no longer exist.
  public func refresh() async throws {
    try await service.refresh()
    hasLoaded = true
    reconcile()
  }

  /// Call after profiles changed (created, edited, deleted, synced).
  public func reconcile() {
    selection.reconcile(with: service.profiles, loaded: hasLoaded)
  }
}
