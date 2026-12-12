/// What the app must do to keep playback in step with who is listening.
public enum ListenerAction: Sendable, Equatable {
  case none
  /// Record for these listeners from now on (`PlaybackEngine.changeListeners`).
  case change([String])
  /// Nobody (still existing) is selected: ask who's listening; stop the loaded story first so
  /// nothing is recorded for a removed profile.
  case askWhoIsListening(stopPlayback: Bool)
}

public enum ListenerSync {
  /// Decides how playback follows the selection. `selected` ids missing from
  /// `liveProfileIds` (deleted profiles) are ignored. Does nothing until profiles have loaded,
  /// so a not-yet-read store can't stop playback.
  ///
  /// `choosing`: a listener chooser is open; see below.
  ///
  /// `holdEmptySelection` (see `ListenerChoosing.holdsEmptySelection`): a chooser closed with
  /// nobody selected while the story played. The loaded story then keeps its listeners (no
  /// stop) until someone is selected, as long as they all still exist.
  ///
  /// `holdListeners` (`KidModeFlow.Outcome.holdListeners`): kid mode ended while the story
  /// played. The loaded story keeps its listeners (the child), whatever is now selected, until
  /// the hold is let go (a chooser closes, a story is chosen): switching them mid-story would
  /// write the child's place into the grown-ups' profiles. As long as they all still exist.
  public static func action(
    selected: [String], engineListeners: [String], liveProfileIds: Set<String>,
    profilesLoaded: Bool, storyLoaded: Bool, holdEmptySelection: Bool = false,
    holdListeners: Bool = false, choosing: Bool = false
  ) -> ListenerAction {
    guard profilesLoaded else { return .none }
    if choosing {
      // A chooser is open (`ListenerChoosing`): the pick is applied when it closes. Until then
      // the story keeps its listeners, minus any that were deleted (nothing is recorded for a
      // removed profile; with none left it stops).
      guard storyLoaded else { return .none }
      let kept = engineListeners.filter { liveProfileIds.contains($0) }
      if kept == engineListeners { return .none }
      return kept.isEmpty ? .askWhoIsListening(stopPlayback: true) : .change(kept)
    }
    if holdListeners, storyLoaded, !engineListeners.isEmpty,
      engineListeners.allSatisfy(liveProfileIds.contains)
    {
      return .none
    }
    let desired = selected.filter { liveProfileIds.contains($0) }
    if desired.isEmpty {
      if holdEmptySelection, storyLoaded, !engineListeners.isEmpty,
        engineListeners.allSatisfy(liveProfileIds.contains)
      {
        return .none
      }
      return .askWhoIsListening(stopPlayback: storyLoaded)
    }
    return desired == engineListeners ? .none : .change(desired)
  }
}

/// A screen where listeners are being picked: the phone's "Who's listening?" or CarPlay's
/// Listeners tab.
public enum ListenerChooser: Hashable, Sendable {
  case phone, carPlay
}

/// Which choosers are open. While any is, selection changes wait (picking, and briefly having
/// nobody selected, never stops or re-records the story); the selection is applied once, when
/// the last one closes. The phone closing doesn't end the car's choosing, and vice versa.
public struct ListenerChoosing: Sendable, Equatable {
  public private(set) var open: Set<ListenerChooser> = []

  public init() {}

  public var isChoosing: Bool { !open.isEmpty }

  public mutating func begin(_ chooser: ListenerChooser) { open.insert(chooser) }

  /// Closes `chooser`. True when that was the last one open: apply the selection now.
  public mutating func end(_ chooser: ListenerChooser) -> Bool {
    open.remove(chooser) != nil && open.isEmpty
  }

  /// Choosing ended while a story played: an empty selection is held (the story keeps its
  /// listeners) instead of stopping it.
  public static func holdsEmptySelection(choosingEnded: Bool, isPlaying: Bool) -> Bool {
    choosingEnded && isPlaying
  }
}
