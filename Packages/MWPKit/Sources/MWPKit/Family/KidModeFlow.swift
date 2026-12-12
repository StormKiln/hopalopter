import Foundation

/// Entering and leaving kid mode without changing who a story is for behind anyone's back.
///
/// Switching the engine's listeners mid-story saves the story's place for the new listeners
/// (`PlaybackEngine.changeListeners`), so doing it to a story that is only paused would write
/// one person's place into another's profile. So:
/// - A story that is **playing** carries on, audio untouched. Entering moves it to the child
///   from then on; leaving holds the child as its listener (`Outcome.holdListeners`,
///   `ListenerSync.action(holdListeners:)`) whatever the grown-ups have selected, until the
///   next story or chooser applies their selection, as at launch.
/// - Anything else that is loaded (**paused**) is put away first (`PlaybackEngine.unload`: its
///   place is saved for the listeners it was for), and the new selection then applies to an
///   engine with nothing loaded, so each person's Continue shows their own story.
@MainActor public enum KidModeFlow {
  public struct Outcome: Equatable, Sendable {
    /// Leaving while a story plays: keep the engine's listeners until the hold is let go.
    public var holdListeners: Bool
  }

  /// Starts kid mode for `profileId` (see `ListenerSelection.enterKidMode`). Nil, with nothing
  /// changed or stopped, when the gate is locked or the profile unknown. The caller then lets
  /// the engine follow the selection (`ListenerSync`).
  public static func enter(
    profileId: String, gate: GrownUpGate, selection: ListenerSelection, engine: PlaybackEngine
  ) async -> Outcome? {
    guard selection.canEnterKidMode(profileId: profileId, gate: gate) else { return nil }
    if !engine.isPlaying { await engine.unload() }
    guard selection.enterKidMode(profileId: profileId, gate: gate) else { return nil }
    return Outcome(holdListeners: false)
  }

  /// Ends kid mode (see `ListenerSelection.exitKidMode`). Nil, with nothing changed or stopped,
  /// when the gate is locked or kid mode is off.
  public static func leave(
    gate: GrownUpGate, selection: ListenerSelection, engine: PlaybackEngine
  ) async -> Outcome? {
    guard selection.canExitKidMode(gate: gate) else { return nil }
    let playing = engine.isPlaying
    if !playing { await engine.unload() }
    guard selection.exitKidMode(gate: gate) else { return nil }
    return Outcome(holdListeners: playing)
  }
}
