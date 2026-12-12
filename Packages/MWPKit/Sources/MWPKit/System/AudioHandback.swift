/// When the app lets go of the audio session so another app (a Spotify playlist that Start bedtime
/// paused) is told it may resume: the system sends it an interruption-ended notification with
/// `shouldResume` (`AVAudioSession.setActive(false, options: .notifyOthersOnDeactivation)`).
///
/// Only a stop that is the app's own doing hands the audio back; an ordinary pause never does, so
/// a grown-up pausing a story mid-way does not start music. Casting never does either: the
/// speaker plays, this phone's session is not the one in use.
public enum AudioHandback: String, Sendable, Equatable {
  /// A sleep timer stopped playback that was playing: the last story of a Start bedtime run, the
  /// end of a story, or the minutes ran out. A timer that fires on a story already paused is
  /// not this: a pause never hands the audio back, however late the timer is.
  case sleepTimer
  /// Playback stopped and no story is loaded any more, whatever the reason: the user stopped it,
  /// the story could not be played (a failed load or hand-over), the story's downloads or
  /// collection were removed (the app unloads it), the list or the library ended, or a story
  /// that ended by itself with no timer. Except kid mode putting a paused story away
  /// (`PlaybackEngine.unloadKeepingPlace`): that ends nothing, so it hands nothing back.
  case nothingLoaded

  /// Whether, and why, the audio goes back to other apps now. Called after queued engine work has
  /// finished, so `isPlaying` is what the engine settled on.
  public static func reason(
    sleepTimerFired: Bool, isPlaying: Bool, isLoaded: Bool, isCasting: Bool,
    putAwayQuietly: Bool = false
  ) -> AudioHandback? {
    if isPlaying || isCasting { return nil }
    if sleepTimerFired { return .sleepTimer }
    if !isLoaded && !putAwayQuietly { return .nothingLoaded }
    return nil
  }
}
