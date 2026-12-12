/// When the app lets go of the audio session so another app (a Spotify playlist that Start bedtime
/// paused) is told it may resume: the system sends it an interruption-ended notification with
/// `shouldResume` (`AVAudioSession.setActive(false, options: .notifyOthersOnDeactivation)`).
///
/// Only a stop that is the app's own doing hands the audio back; an ordinary pause never does, so
/// a grown-up pausing a story mid-way does not start music. Casting never does either: the
/// speaker plays, this phone's session is not the one in use.
public enum AudioHandback: String, Sendable, Equatable {
  /// A sleep timer stopped playback (the last story of a Start bedtime run, the end of a story,
  /// or the minutes ran out).
  case sleepTimer
  /// Playback stopped and no story is loaded any more: the user stopped it, the app unloaded the
  /// story, or the library or list ended.
  case nothingLoaded

  /// Whether, and why, the audio goes back to other apps now. Called after queued engine work has
  /// finished, so `isPlaying` is what the engine settled on.
  public static func reason(
    sleepTimerFired: Bool, isPlaying: Bool, isLoaded: Bool, isCasting: Bool
  ) -> AudioHandback? {
    if isPlaying || isCasting { return nil }
    if sleepTimerFired { return .sleepTimer }
    if !isLoaded { return .nothingLoaded }
    return nil
  }
}
