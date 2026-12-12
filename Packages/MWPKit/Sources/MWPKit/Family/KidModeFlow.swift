import Foundation

/// Entering and leaving kid mode without changing who a story is for behind anyone's back.
///
/// Switching the engine's listeners mid-story saves the story's place for the new listeners
/// (`PlaybackEngine.changeListeners`), so doing it to a story that is only paused would write
/// one person's place into another's profile. So:
/// - A story that is **playing** carries on, audio untouched. Entering moves it to the child
///   from then on; leaving holds the child as its listener for that story only
///   (`Outcome.heldStoryId`, `ListenerSync.action(holdListeners:)`) whatever the grown-ups have
///   selected. The hold ends when another story is loaded (it ended, Next, a chosen story) or a
///   chooser opens: their selection applies from the start of the next one.
/// - Anything else that is loaded (**paused**) is put away first (`PlaybackEngine.unloadKeepingPlace`: its
///   place is saved exactly as it is, for the listeners it was for; the sleep timer set for it
///   is turned off), and the new selection then applies to an engine with nothing loaded, so
///   each person's Continue shows their own story.
@MainActor public enum KidModeFlow {
  public struct Outcome: Equatable, Sendable {
    /// Leaving while a story plays: the id of that story. The engine keeps the child as its
    /// listener while it is the loaded story, and no longer once another story is (auto-advance,
    /// Next, Previous, a chosen story): the grown-ups' selection applies from the start of that
    /// one. Nil when nothing is held.
    public var heldStoryId: String?

    public init(heldStoryId: String?) { self.heldStoryId = heldStoryId }

    /// Whether the child is still held as the listener of `loadedStory` (the engine's current
    /// story id, nil when nothing is loaded).
    public func holds(loadedStory: String?) -> Bool {
      heldStoryId != nil && heldStoryId == loadedStory
    }
  }

  /// Starts kid mode for `profileId` (see `ListenerSelection.enterKidMode`). Nil, with nothing
  /// changed or stopped, when the gate is locked or the profile unknown. The caller then lets
  /// the engine follow the selection (`ListenerSync`).
  public static func enter(
    profileId: String, gate: GrownUpGate, selection: ListenerSelection, engine: PlaybackEngine
  ) async -> Outcome? {
    guard selection.canEnterKidMode(profileId: profileId, gate: gate) else { return nil }
    if !engine.isPlaying { await putAway(engine) }
    guard selection.enterKidMode(profileId: profileId, gate: gate) else { return nil }
    engine.handOverListeners(nil)  // from now on the stories are the child's
    return Outcome(heldStoryId: nil)
  }

  /// Ends kid mode (see `ListenerSelection.exitKidMode`). Nil, with nothing changed or stopped,
  /// when the gate is locked or kid mode is off.
  ///
  /// A story that plays carries on for the child, and the engine is told it is the grown-ups'
  /// (`liveProfileIds`: those of the selection that still exist, all of them when nil) once
  /// another story starts (`PlaybackEngine.listenerHandOver`): Next or auto-advance must never
  /// save that story's place for the child.
  public static func leave(
    gate: GrownUpGate, selection: ListenerSelection, engine: PlaybackEngine,
    liveProfileIds: Set<String>? = nil
  ) async -> Outcome? {
    guard selection.canExitKidMode(gate: gate) else { return nil }
    let held = engine.isPlaying ? engine.current?.id : nil
    if held == nil { await putAway(engine) }
    guard selection.exitKidMode(gate: gate) else { return nil }
    engine.handOverListeners(
      held.map { handOver(story: $0, selected: selection.selectedIds, live: liveProfileIds) })
    return Outcome(heldStoryId: held)
  }

  /// The hand-over for the held `story`: whoever is selected and still exists (`live`, all when
  /// nil), none meaning nobody is chosen.
  public static func handOver(
    story: String, selected: [String], live: Set<String>? = nil
  ) -> ListenerHandOver {
    ListenerHandOver(
      storyId: story, listeners: selected.filter { live?.contains($0) ?? true })
  }

  /// A story that is not playing goes away as it is (its place kept, not finished), and the
  /// sleep timer someone set for it goes with it: the next person's stories must not count
  /// toward it. Nothing loaded: nothing to do, the timer included.
  private static func putAway(_ engine: PlaybackEngine) async {
    guard engine.current != nil else { return }
    await engine.unloadKeepingPlace()
    engine.sleepTimer.set(.off)
  }
}
