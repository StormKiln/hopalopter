import Foundation
import MWPCore
import Observation

/// How full a story's heart is for the selected listeners.
public enum HeartFill: Sendable, Equatable {
  /// No selected listener has the story hearted.
  case empty
  /// Some of the selected listeners have it, not all.
  case partial
  /// Every selected listener has it (`FavouritesService.isFavourite` semantics).
  case full
}

/// What one heart button shows and says.
public struct HeartState: Sendable, Equatable {
  public var fill: HeartFill
  /// False when nobody is selected: there is no one to heart it for.
  public var isEnabled: Bool
  /// The action a tap does: "Add to favourites", or "Remove from favourites" once every
  /// selected listener has it.
  public var label: String
  /// Which listeners have it, for VoiceOver: "Favourite for Ivy, not for Theo". Empty when
  /// nobody does.
  public var value: String
}

/// The heart on Now Playing and on story rows. It acts on every selected listener
/// (`ListenerSelection`, as listens are credited): filled when all of them have the story,
/// half filled when only some do, and a tap hearts it for all unless all have it already.
@MainActor @Observable public final class FavouritesModel {
  @ObservationIgnored private let favourites: FavouritesService
  @ObservationIgnored private let profiles: ProfileService
  @ObservationIgnored private let selection: ListenerSelection

  public init(
    favourites: FavouritesService, profiles: ProfileService, selection: ListenerSelection
  ) {
    self.favourites = favourites
    self.profiles = profiles
    self.selection = selection
  }

  /// The selected listeners that still exist, in selection order.
  public var listeners: [Profile] {
    let byId = Dictionary(
      profiles.profiles.filter { !$0.deleted }.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    return selection.selectedIds.compactMap { byId[$0] }
  }

  public func heart(for episodeId: String) -> HeartState {
    let listeners = listeners
    let have = listeners.filter { favourites.isFavourite(episodeId, for: $0.id) }
    let fill: HeartFill =
      have.isEmpty ? .empty : have.count == listeners.count ? .full : .partial
    let missing = listeners.filter { l in !have.contains { $0.id == l.id } }
    let value: String
    switch fill {
    case .empty: value = ""
    case .full: value = "Favourite for \(StoryText.joinedNames(have.map(\.name)))"
    case .partial:
      value =
        "Favourite for \(StoryText.joinedNames(have.map(\.name))), "
        + "not for \(StoryText.joinedNames(missing.map(\.name)))"
    }
    return HeartState(
      fill: fill, isEnabled: !listeners.isEmpty,
      label: fill == .full ? "Remove from favourites" : "Add to favourites", value: value)
  }

  /// Hearts the story for every selected listener, or clears it when all have it. What a tap
  /// does is decided from the heart the person saw (`heart(for:)`), not from a fresh read of the
  /// store: while a sync run is landing the two can differ, and a tap must never do the
  /// opposite of what the heart showed. Returns the new state; nil (and nothing written) when
  /// nobody is selected.
  @discardableResult
  public func toggle(_ episodeId: String) async throws -> Bool? {
    let ids = listeners.map(\.id)
    guard !ids.isEmpty else { return nil }
    let on = heart(for: episodeId).fill != .full
    try await favourites.set(on, episodeId: episodeId, for: ids)
    return on
  }
}
