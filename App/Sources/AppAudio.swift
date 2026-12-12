import MWPCore
import MWPKit
import MediaPlayer
import UIKit

/// Audio session and lock-screen controls around one `PlaybackEngine`. The dependency
/// container creates it at launch with the engine it builds; screens start, resume and toggle
/// stories through it so the audio session is active before the first sound.
@MainActor final class AppAudio {
  let engine: PlaybackEngine
  let session: AudioSessionController
  let nowPlaying: NowPlayingController
  /// Pairing is running (set by the container): nothing may start or resume playback, since
  /// the story is unloaded while the device id switches.
  var isPairing: @MainActor () -> Bool = { false }

  init(engine: PlaybackEngine, catalog: CatalogStore) {
    self.engine = engine
    let session = AudioSessionController(
      engine: engine, session: SystemAudioSession(), notifications: NotificationCenterSource())
    self.session = session
    nowPlaying = NowPlayingController(
      engine: engine, catalog: catalog, sink: MPNowPlayingInfoCenter.default(),
      commands: SystemRemoteCommands(),
      artworkImage: { [weak catalog] episode in
        guard let catalog else { return nil }
        return await Self.artwork(for: episode, catalog: catalog)
      },
      activateSession: { await session.activate() })
    session.makeLocalPlayer = { AVQueueAudioPlayer() }
    // The engine takes the rebuilt player itself; the lock screen lost its info and commands.
    session.onLocalPlayerReplaced = { [weak self] _ in self?.nowPlaying.republish() }
    session.start()
    nowPlaying.registerRemoteCommands()
    nowPlaying.startObserving()
    observeStops()
  }

  // MARK: Commands (all refuse while pairing, then activate the session first; while casting
  // the session stays inactive, see `AudioSessionController.activate`)

  /// False when nothing was started: pairing, or the start was cancelled while held for Cast.
  @discardableResult
  func play(episodeId: String, listeners: [String], reason: StartReason) async -> Bool {
    guard !isPairing() else { return false }
    await session.activate()
    return await engine.play(episodeId: episodeId, listeners: listeners, reason: reason)
  }

  /// Plays `episodeIds` in that order, or shuffled once, and stops after the last (the engine's
  /// "Queue model"). For the Favourites screens and Siri.
  func play(list episodeIds: [String], shuffled: Bool, listeners: [String]) async {
    guard !isPairing() else { return }
    await session.activate()
    await engine.play(list: episodeIds, shuffled: shuffled, listeners: listeners)
  }

  /// Activates first: by the time the queued toggle runs it may resume (cheap when active).
  func togglePlayPause() async {
    guard !isPairing() else { return }
    await session.activate()
    await engine.togglePlayPause()
  }

  /// The user's sleep-timer choice. Recorded first, so turning the timer off by hand isn't
  /// mistaken for it firing (which gives the audio focus back).
  func setSleepTimer(_ mode: SleepTimerMode) {
    lastSleepMode = mode
    engine.sleepTimer.set(mode)
  }

  func resume() async {
    guard !isPairing() else { return }
    await session.activate()
    await engine.resume()
  }

  func next() async {
    guard !isPairing() else { return }
    await session.activate()
    await engine.next()
  }

  func previous() async {
    guard !isPairing() else { return }
    await session.activate()
    await engine.previous()
  }

  /// Before pairing or disconnecting: unload the story (place saved, listeners kept) so no
  /// recorder is live while the device id switches, and give the audio focus back.
  func stopForPairing() async {
    await engine.unload()
    await session.deactivateIfIdle()
  }

  /// The car went away (CarPlay disconnected): a story playing on this device pauses, and its
  /// place is saved. A story on a Cast speaker keeps playing; the car has nothing to do with it.
  func pauseForCarDisconnect() async {
    if engine.activePlayerKind == .local, engine.isPlaying { await engine.pause() }
    await engine.flush()
  }

  // MARK: Giving the audio focus back

  private var lastSleepMode: SleepTimerMode = .off

  /// Deactivates the session when playback stopped by itself: the library's last story ended
  /// (nothing left loaded) or the sleep timer fired. A user pause keeps it, so resuming is instant.
  private func observeStops() {
    withObservationTracking {
      _ = engine.isPlaying
      _ = engine.current
      _ = engine.sleepTimer.mode
    } onChange: { [weak self] in
      Task { @MainActor in
        guard let self else { return }
        self.observeStops()  // re-arm before awaiting, so no change is missed
        await self.checkStopped()
      }
    }
  }

  private func checkStopped() async {
    let mode = engine.sleepTimer.mode
    let timerFired = lastSleepMode != .off && mode == .off
    lastSleepMode = mode
    guard timerFired || (!engine.isPlaying && !engine.isLoaded) else { return }
    // Let queued engine work finish first (an auto-advance to the next story, the timer's
    // pause): a flush runs after it in the engine's serial queue.
    await engine.flush()
    guard !engine.isPlaying, timerFired || !engine.isLoaded else { return }
    await session.deactivateIfIdle()
  }

  // MARK: Artwork

  /// Lock-screen artwork: the episode's art, else its season's, else its collection's.
  static func artwork(for episode: Episode, catalog: CatalogStore) async -> UIImage? {
    guard let index = catalog.index else { return nil }
    let season = index.season(episode.seasonId)
    let collection = season.flatMap { index.collection($0.collectionId) }
    let path = [episode.artwork, season?.artwork, collection?.artwork]
      .compactMap { $0 }.first { !$0.isEmpty }
    guard let url = catalog.artworkURL(path) else { return nil }
    return await ArtworkCache.shared.image(for: url)
  }
}
