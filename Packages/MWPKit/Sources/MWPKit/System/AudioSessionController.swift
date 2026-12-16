import Foundation
import os

#if os(iOS)
  import AVFoundation
#endif

/// Seam over `AVAudioSession` (unavailable on macOS).
@MainActor public protocol AudioSessionConfiguring {
  /// Category `.playback`, mode `.spokenAudio`, policy `.longFormAudio`.
  func setCategory() throws
  /// Category `.record`, mode `.measurement`: the microphone for voice search, nothing played.
  func setListeningCategory() throws
  /// Category `.ambient`: mixes with whatever else plays, never ducks or interrupts it, plays
  /// nothing itself. For the quiet session that lets the system deliver volume-button presses
  /// while casting.
  func setVolumeWatchCategory() throws
  /// Deactivates without telling other apps they may resume (nothing of theirs was stopped).
  func releaseVolumeWatch() throws
  /// Returns whether the session ended up in the requested state. Deactivating tells other
  /// apps they may resume their audio.
  func setActive(_ active: Bool) async throws -> Bool
  /// What the system reports about the session, for the Cast diagnostics' lines.
  func diagnostics() -> AudioSessionDiagnostics
}

/// The system's own view of the audio session (`CastDiag` lines): never anything identifying.
public struct AudioSessionDiagnostics: Sendable, Equatable {
  /// The category's name (`playback`, `ambient`, `record`, ...).
  public var category: String
  /// Another app is playing audio (`AVAudioSession.isOtherAudioPlaying`).
  public var isOtherAudioPlaying: Bool
  public init(category: String = "unknown", isOtherAudioPlaying: Bool = false) {
    self.category = category
    self.isOtherAudioPlaying = isOtherAudioPlaying
  }
}

extension AudioSessionConfiguring {
  public func diagnostics() -> AudioSessionDiagnostics { AudioSessionDiagnostics() }
}

#if os(iOS)
  @MainActor public struct SystemAudioSession: AudioSessionConfiguring {
    public init() {}

    public func setCategory() throws {
      try AVAudioSession.sharedInstance().setCategory(
        .playback, mode: .spokenAudio, policy: .longFormAudio)
    }

    public func setListeningCategory() throws {
      try AVAudioSession.sharedInstance().setCategory(.record, mode: .measurement)
    }

    public func setVolumeWatchCategory() throws {
      try AVAudioSession.sharedInstance().setCategory(.ambient, mode: .default, options: [])
    }

    public func releaseVolumeWatch() throws {
      try AVAudioSession.sharedInstance().setActive(false, options: [])
    }

    public func diagnostics() -> AudioSessionDiagnostics {
      let session = AVAudioSession.sharedInstance()
      let name = session.category.rawValue.replacingOccurrences(
        of: "AVAudioSessionCategory", with: "")
      return AudioSessionDiagnostics(
        category: name.lowercased(), isOtherAudioPlaying: session.isOtherAudioPlaying)
    }

    public func setActive(_ active: Bool) async throws -> Bool {
      let session = AVAudioSession.sharedInstance()
      if active { return try await session.activate() }
      try session.setActive(false, options: .notifyOthersOnDeactivation)
      return true
    }
  }
#endif

/// Configures the audio session and keeps playback and saved places sane around system events:
/// interruptions (calls, Siri), route changes (headphones unplugged), the app going to the
/// background and the system's media services being reset. Events are handled one at a time, in order. While casting (the engine's player
/// is `.remote`) these local events never pause the speaker; at most the place is saved.
@MainActor public final class AudioSessionController {
  private let engine: PlaybackEngine
  private let session: any AudioSessionConfiguring
  private let notifications: any NotificationSource
  private let log = Logger(subsystem: "MWPKit", category: "audio-session")

  /// One `cast-diag audio <event>` line at `notice` (#149): the session's flags, the category
  /// the system reports and whether another app plays. The lines below that used to be `info`
  /// or `error` only say the same at the default level, so `idevicesyslog` relays them.
  private func diag(_ event: String, _ extra: [(String, String)] = []) {
    let system = session.diagnostics()
    CastDiag.note(
      "audio \(event)",
      [
        ("active", CastDiag.flag(isActive)), ("volumeWatch", CastDiag.flag(isWatchingVolume)),
        ("listening", CastDiag.flag(isListening)),
        ("casting", CastDiag.flag(engine.activePlayerKind == .remote)),
        ("category", system.category),
        ("otherAudioPlaying", CastDiag.flag(system.isOtherAudioPlaying)),
      ] + extra)
  }

  private var subscriptions: [NotificationSubscription] = []
  /// The playback session is active (read by the Cast diagnostics).
  public private(set) var isActive = false
  /// The session is set up for the microphone (voice search) rather than for playback.
  public private(set) var isListening = false
  /// The playback session was active when listening began, so it is made active again.
  private var reactivateAfterListening = false
  /// The session is active only so the system reports the phone's volume (a press of its
  /// buttons shows the Cast speaker's volume popup): `.ambient`, silent, mixes with other apps.
  /// Never true together with `isActive`.
  public private(set) var isWatchingVolume = false
  /// The quiet volume-watch session just became active. Activating it can change the reported
  /// output volume, which is not a press of the buttons.
  public var onVolumeWatchActivated: (@MainActor () -> Void)?
  /// The app wants the volume watched (casting, in the foreground); kept so a session the
  /// system took (a call) or that was handed to voice search is taken again afterwards.
  private var wantsVolumeWatch = false
  /// In-flight activation/deactivation; later ones wait for it.
  private var sessionOp: Task<Bool, Never>?
  /// Set when an interruption begins while playing (decided inside the event queue, after
  /// earlier events ran); only then does `ended` + `shouldResume` start playback again.
  private var resumeAfterInterruption = false
  private var tail: Task<Void, Never>?

  /// Builds a fresh local player after the system's media services were reset (every audio
  /// object is dead then). Nil: resets only reconfigure the session.
  public var makeLocalPlayer: (@MainActor () -> any AudioPlayer)?
  /// Told about the fresh local player before the engine takes it (Now Playing publishes
  /// again).
  public var onLocalPlayerReplaced: @MainActor (any AudioPlayer) -> Void = { _ in }

  public init(
    engine: PlaybackEngine, session: any AudioSessionConfiguring,
    notifications: any NotificationSource
  ) {
    self.engine = engine
    self.session = session
    self.notifications = notifications
  }

  /// Sets the category and activates the session; call before every play (cheap when already
  /// active). Concurrent calls share one activation. While casting (the engine's player is
  /// `.remote`) nothing plays on this device, so it does nothing and reports success.
  @discardableResult public func activate() async -> Bool {
    await runSessionOp { [self] in
      if engine.activePlayerKind == .remote { return true }
      if isActive { return true }
      // A story starting during voice search (CarPlay, the lock screen) wins the session: the
      // search's end must then leave it alone.
      isListening = false
      do {
        try session.setCategory()
        isActive = try await session.setActive(true)
        if isActive { isWatchingVolume = false }  // the playback session is the active one now
        diag("activate")
      } catch {
        log.error("audio session activation failed: \(error)")
        diag("activate failed", (error as NSError).castDiagFields)
      }
      return isActive
    }
  }

  /// Watches (or stops watching) the phone's volume for a Cast speaker: with the session
  /// inactive the system doesn't report the phone's volume (`AVAudioSession.outputVolume`) to
  /// the app, so a press of the volume buttons goes unseen. Activates a quiet `.ambient`
  /// session (no sound, no ducking, other apps keep playing) while `on`, and lets it go again
  /// without telling other apps to resume. Does nothing to a playback or microphone session
  /// (`isActive` / `isListening`): a story that plays here takes the session over (`activate`).
  /// It doesn't wait for the engine's player to be the speaker's: the Cast session reports
  /// before the handover to the speaker has finished, and a watch refused then would never be
  /// asked for again. `onVolumeWatchActivated` tells when the quiet session really became
  /// active, here or after a call, Siri or voice search gave it back.
  public func setVolumeWatch(_ on: Bool) async {
    wantsVolumeWatch = on
    _ = await runSessionOp { [self] in
      if on { await startVolumeWatch() } else { stopVolumeWatch() }
      return isActive
    }
  }

  private func startVolumeWatch() async {
    guard wantsVolumeWatch, !isWatchingVolume, !isListening, !isActive else { return }
    do {
      try session.setVolumeWatchCategory()
      isWatchingVolume = try await session.setActive(true)
      if isWatchingVolume { onVolumeWatchActivated?() }
      diag("volume watch started")
    } catch {
      log.error("audio session activation for volume buttons failed: \(error)")
      diag("volume watch failed", (error as NSError).castDiagFields)
    }
  }

  private func stopVolumeWatch() {
    guard isWatchingVolume else { return }
    isWatchingVolume = false
    do { try session.releaseVolumeWatch() } catch {
      // Still active as `.ambient`: leave the category alone (it can't change under an active
      // session without surprises); the next play sets it again.
      log.error("audio session release after volume buttons failed: \(error)")
      return
    }
    // Back to the playback category, so the next play (or Control Centre) never meets `.ambient`.
    do { try session.setCategory() } catch {
      log.error("audio session category after volume buttons failed: \(error)")
    }
    diag("volume watch stopped")
  }

  /// Gives the audio focus back to other apps when a stop that is ours to hand back happened
  /// (`AudioHandback`): the engine reported a sleep timer stop (`sleepTimerFired`, set by the
  /// controller itself from `PlaybackEngine.onSleepTimerStop`), or nothing is loaded any more. An
  /// ordinary pause and casting keep the session as it is. Waits for the engine's queued work (an
  /// auto-advance, the timer's pause) before deciding, then deactivates at once.
  public func handBackIfStopped(sleepTimerFired: Bool = false) async {
    guard sleepTimerFired || (!engine.isPlaying && !engine.isLoaded) else { return }
    await engine.flush()
    guard
      let reason = AudioHandback.reason(
        sleepTimerFired: sleepTimerFired, isPlaying: engine.isPlaying,
        isLoaded: engine.isLoaded, isCasting: engine.activePlayerKind == .remote,
        putAwayQuietly: engine.putAwayQuietly)
    else { return }
    await deactivateIfIdle(handingBack: reason)
  }

  /// Gives the audio focus back to other apps when nothing plays on this device: playback
  /// stopped by itself (story list ended, sleep timer fired), or it moved to a speaker (Cast).
  /// `handingBack` names the stop for the log when the session really was let go.
  public func deactivateIfIdle(handingBack reason: AudioHandback? = nil) async {
    _ = await runSessionOp { [self] in
      guard !isListening, isActive, !engine.isPlaying || engine.activePlayerKind == .remote
      else {
        // Nothing to give back, but the handover to a speaker may have finished since the
        // watch was first asked for.
        await startVolumeWatch()
        return false
      }
      do {
        _ = try await session.setActive(false)
        isActive = false
        if let reason { log.notice("audio handed back to other apps (\(reason.rawValue))") }
        diag("deactivate", [("reason", reason?.rawValue ?? "idle")])
      } catch {
        log.error("audio session deactivation failed: \(error)")
        diag("deactivate failed", (error as NSError).castDiagFields)
      }
      // Handed to a speaker: the volume is still watched, with the quiet session.
      await startVolumeWatch()
      return isActive
    }
  }

  /// Switches the session to the microphone for voice search, and reports whether it is ready.
  /// Pause the story first. While casting nothing changes for the speaker: the session only
  /// records, and the phone's mic hears the room, not the speaker's route.
  @discardableResult public func beginListening() async -> Bool {
    await runSessionOp { [self] in
      if isListening { return true }
      let wasActive = isActive
      do {
        try session.setListeningCategory()
        guard try await session.setActive(true) else {
          log.error("audio session would not activate for listening")
          isActive = false
          try? session.setCategory()
          return false
        }
      } catch {
        log.error("audio session listening setup failed: \(error)")
        isActive = false  // the category may have changed: configure playback again next time
        try? session.setCategory()
        return false
      }
      reactivateAfterListening = wasActive
      isActive = false  // the record session isn't the playback one
      isWatchingVolume = false
      isListening = true
      diag("listening began")
      return true
    }
  }

  /// Puts the playback session back: its category again and, if it was active when listening
  /// began and the story plays on this device, active again so resuming is instant. Otherwise
  /// the session is let go (other apps may resume) and the next play activates it. Does
  /// nothing when not listening, or when a story already took the session.
  public func endListening() async {
    _ = await runSessionOp { [self] in
      guard isListening else { return false }
      isListening = false
      // Each step on its own: a record session that won't deactivate must not leave the
      // category on record.
      do { _ = try await session.setActive(false) } catch {
        log.error("audio session deactivation after listening failed: \(error)")
      }
      do {
        try session.setCategory()
        if reactivateAfterListening, engine.activePlayerKind == .local {
          isActive = try await session.setActive(true)
        }
      } catch {
        log.error("audio session restore after listening failed: \(error)")
      }
      reactivateAfterListening = false
      await startVolumeWatch()
      return isActive
    }
  }

  private func runSessionOp(_ op: @escaping @MainActor () async -> Bool) async -> Bool {
    let previous = sessionOp
    let task = Task { @MainActor in
      _ = await previous?.value
      return await op()
    }
    sessionOp = task
    return await task.value
  }

  /// Starts listening for system notifications.
  public func start() {
    guard subscriptions.isEmpty else { return }
    // A sleep timer stopped playback: the one stop the engine reports itself, so a timer that is
    // merely switched off (kid mode does it directly) can never look like one.
    engine.onSleepTimerStop = { [weak self] in
      self?.enqueue { await $0.handBackIfStopped(sleepTimerFired: true) }
    }
    subscriptions = [
      notifications.observe(SystemNotifications.interruption) { [weak self] in
        self?.handleInterruption($0)
      },
      notifications.observe(SystemNotifications.routeChange) { [weak self] in
        self?.handleRouteChange($0)
      },
      notifications.observe(SystemNotifications.didEnterBackground) { [weak self] _ in
        self?.enqueue { await $0.engine.flush() }
      },
      notifications.observe(SystemNotifications.mediaServicesReset) { [weak self] _ in
        self?.enqueue { await $0.mediaServicesWereReset() }
      },
    ]
  }

  public func stop() {
    engine.onSleepTimerStop = nil
    for subscription in subscriptions { subscription.cancel() }
    subscriptions = []
  }

  /// Waits until every event received so far has been handled.
  func settled() async { await tail?.value }

  private func handleInterruption(_ info: NotificationInts) {
    guard let raw = info[SystemNotifications.interruptionTypeKey] else { return }
    if raw == SystemNotifications.interruptionBegan {
      enqueue { c in
        c.isActive = false  // the system took the session
        c.isWatchingVolume = false
        c.diag("interruption began")
        // While casting nothing plays here: the speaker keeps going, only the place is saved.
        guard c.engine.activePlayerKind == .local else {
          c.resumeAfterInterruption = false
          await c.engine.flush()
          return
        }
        c.resumeAfterInterruption = c.engine.isPlaying
        await c.engine.pause()  // saves the place too
      }
    } else {
      let options = info[SystemNotifications.interruptionOptionKey] ?? 0
      let shouldResume = options & SystemNotifications.shouldResume != 0
      enqueue { c in
        let resume = c.resumeAfterInterruption && shouldResume
        c.diag("interruption ended", [("shouldResume", CastDiag.flag(shouldResume))])
        c.resumeAfterInterruption = false
        // Casting: nothing to resume here, but the volume is watched again.
        if c.wantsVolumeWatch {
          _ = await c.runSessionOp {
            await c.startVolumeWatch()
            return c.isActive
          }
        }
        guard resume, await c.activate() else { return }
        await c.engine.resume()
      }
    }
  }

  private func handleRouteChange(_ info: NotificationInts) {
    guard info[SystemNotifications.routeChangeReasonKey] == SystemNotifications.oldDeviceUnavailable
    else { return }
    enqueue { c in
      c.resumeAfterInterruption = false
      c.isActive = false
      c.diag("route lost")
      // The lost route (headphones, car) wasn't playing a story that is on a Cast speaker.
      if c.engine.activePlayerKind == .remote {
        await c.engine.flush()
      } else {
        await c.engine.pause()
      }
    }
  }

  /// The system's media services restarted: the session's configuration and every player are
  /// gone. Configures the session again and hands a fresh local player to the engine
  /// (`PlaybackEngine.replaceLocalPlayer`). The session is activated again on the next play.
  private func mediaServicesWereReset() async {
    log.error("media services were reset; rebuilding the local player")
    isActive = false
    isWatchingVolume = false
    diag("media services reset")
    resumeAfterInterruption = false
    do { try session.setCategory() } catch {
      log.error("audio session configuration after reset failed: \(error)")
    }
    if wantsVolumeWatch {
      _ = await runSessionOp { [self] in
        await startVolumeWatch()
        return isActive
      }
    }
    guard let makeLocalPlayer else { return }
    let fresh = makeLocalPlayer()
    onLocalPlayerReplaced(fresh)
    // The engine decides in its own queue whether the story moves to it (local) or it is just
    // kept for when casting ends.
    await engine.replaceLocalPlayer(fresh)
  }

  private func enqueue(_ op: @escaping @MainActor (AudioSessionController) async -> Void) {
    let previous = tail
    tail = Task { @MainActor [self] in
      await previous?.value
      await op(self)
    }
  }
}
