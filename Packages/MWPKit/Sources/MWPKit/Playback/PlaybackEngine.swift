import Foundation
import MWPCore
import Observation
import os

/// Plays stories for the current listeners and records their progress.
///
/// Every public command and every player event runs through one serial queue on the main
/// actor: a command starts only after the previous one (including all its awaits) finished.
/// So a story the user picks, an auto-advance, a listener change and a sleep-timer pause never
/// interleave half-way. Events also carry the generation of the item they belong to; events
/// from an item that ended or was replaced are dropped.
///
/// One `PlaybackRecorder` per play-through, created before the item plays. Next and
/// auto-advance always start at 0:00 and overwrite that story's saved place; choosing a story
/// resumes the earliest saved place among the listeners (`PlaybackRules`).
///
/// ## Queue model: library mode and list mode
///
/// What plays after, and before, the current story depends on the mode:
///
/// - **Library mode** (the default): the library's play order (`CatalogIndex.nextEpisode`,
///   `previousEpisode`), carrying on across seasons and collections to the library's last story.
/// - **List mode**: after `play(list:shuffled:listeners:)` the engine holds a `PlayList` (the
///   stories in the order to play them, shuffled once when made, so Previous retraces the run).
///   Next, Previous, the auto-advance, the lock screen's and CarPlay's buttons, `hasNext`, the
///   sleep timer's run and the queue a Cast speaker is given (`RemoteQueue`) all read the same
///   list, through `nextInOrder`/`activeList`. The list ends at its last story: there is no
///   fall-back to library order, so Next on the last item does nothing (no error) and the
///   auto-advance after it just stops. The ended story stays current and the list stays set, so
///   Previous, or Play, still work from the end.
///
/// Every other rule is the same in both modes: auto-advance, Next and Previous start at 0:00, a
/// story counts as heard at 90%, saved places, listens and sync ops are written by the same
/// recorder, and Previous over 5 s restarts the story (at the first item it restarts too).
///
/// The list is cleared (library mode again) when a story outside it starts (a pick in the app,
/// CarPlay or Siri; `settleList`), or on `stop()`/`unload()`. Choosing a story *in* the list
/// keeps it and carries on from there. Stories that have left the catalog are skipped, in both
/// directions. While this device is offline, a story that isn't downloaded is skipped too (a
/// list is a sequence the user asked for as a whole: the downloaded ones still play), and the
/// list ends quietly if none is left. The list is not kept across a relaunch: the Continue story
/// is. A speaker adopted after a relaunch is the one exception: a list queue sent to a speaker
/// is saved with its tag and the ids of the list (`SavedBedtimeRun.listIds`), with or without a
/// `.stories(n)` run, and a session that resumes onto that tag gets the list back, so the
/// speaker's queue (and the run's count and stop, if any) go on following it. The saved list is
/// forgotten when the list ends, a story outside it is chosen, the player goes back to this
/// device, or 6 hours pass. End of story is kept with the list, and follows the same rule as a
/// `.stories` run: on our own tag the speaker's queue is taken over with its stop, and the timer
/// comes back while the speaker is on the story it was set on; on another sender's queue (or one
/// with no tag) that holds that story, our list queue is sent in its place, with the stop. A
/// minutes timer is not restored, so the list plays on after a relaunch. If the list can't be
/// restored (a story left the catalog), the speaker goes on in library order from the story it
/// is on, with the run's stop if there is one, and its queue is loaded again to match.
///
/// The first story of `play(list:)` is started like a story picked in the library (it resumes the
/// earliest saved place among the listeners); Next and the auto-advance start at 0:00.
/// Who the stories after `storyId` are for, when `storyId` is playing for someone else (kid mode
/// ended while it played: the child keeps it, the grown-ups have the rest). The engine applies it
/// when it starts a different story by carrying on (Next, Previous, auto-advance), before that
/// story's first save, so nothing of it is ever recorded for the previous listeners. Empty
/// `listeners`: nobody is chosen, so nothing starts, the engine stops instead.
public struct ListenerHandOver: Equatable, Sendable {
  public var storyId: String
  public var listeners: [String]

  public init(storyId: String, listeners: [String]) {
    self.storyId = storyId
    self.listeners = listeners
  }
}

@MainActor @Observable public final class PlaybackEngine {
  public static let offeredRates: [Float] = [0.8, 1.0, 1.25, 1.5]
  /// At or below this many seconds in, Previous goes to the previous story.
  static let previousRestartThreshold: Double = 5
  /// Leaving a story (Next, another story, stop) at or past this fraction finishes it: the
  /// listen counts and its saved place goes back to 0:00, as at a natural end.
  static let finishedFraction: Double = 0.9

  static let noListenersMessage = "Tap who's listening first."
  static let notDownloadedMessage = "This story isn't downloaded yet."
  static let notLoadedMessage = "Stories aren't loaded yet."
  static let missingStoryMessage = "This story isn't available."
  static let startFailedMessage = "Couldn't start this story."
  static let playbackFailedMessage = "This story stopped playing."
  static let castNeedsInternetMessage = "Casting needs the internet."
  static let castPlayFailedMessage = "Couldn't play on the speaker."
  static let noStoriesMessage = "There are no stories to play."

  public private(set) var current: Episode?
  public private(set) var isPlaying = false
  /// Where the story is, in seconds: always the latest place for whoever reads it. Observers
  /// hear every tick of the player only while `livePosition` is on.
  public private(set) var position: Double {
    get {
      access(keyPath: \.position)
      return storedPosition
    }
    set {
      withMutation(keyPath: \.position) { storedPosition = newValue }
      announcedPosition = newValue
      announcedAt = clock.now()
    }
  }
  @ObservationIgnored private var storedPosition: Double = 0
  /// The place observers last heard, and when (wall clock): with the play state and rate, what
  /// they extrapolate the place to be now (as the lock screen does).
  @ObservationIgnored private var announcedPosition: Double = 0
  @ObservationIgnored private var announcedAt: Date?
  /// The player stalled (buffering, here or on a speaker): its next tick is told to observers,
  /// whatever `livePosition` says, so the lock screen doesn't run on ahead of the story.
  @ObservationIgnored private var announceNextTick = false
  /// Whether observers of `position` hear every tick of the player (about once a second). On
  /// while something on screen shows the place. The app turns it off in the background (#116),
  /// where every tick would re-render views nobody sees: ticks then move `position` silently,
  /// and observers hear the place only when it changes for a reason (a story starting, a seek,
  /// a pause, a handover) and every `quietPositionStep` seconds of story (the lock screen's
  /// drift check). Turning it on again tells them the player's place at once (the last quiet
  /// tick may be `quietTickInterval` old).
  @ObservationIgnored public var livePosition = true {
    didSet {
      if livePosition, !oldValue { position = placeNow }
      updateTickInterval()
    }
  }
  /// How far the story moves between position updates observers hear while `livePosition` is
  /// off.
  public static let quietPositionStep: Double = 30
  /// How often the active player reports `.time`: every second while something on screen shows
  /// the place or the bedtime fade may run (it sets the volume from the ticks), otherwise every
  /// `quietTickInterval` seconds (#116). The recorder's 20 s saves and the 90% listen still
  /// happen, at most one quiet tick late.
  public static let liveTickInterval: Double = 1
  public static let quietTickInterval: Double = 5
  public private(set) var listeners: [String] = []
  /// See `ListenerHandOver`. Ends when it is applied, when the listeners are set explicitly (a
  /// story chosen, `changeListeners`) and when the story is stopped or unloaded.
  public private(set) var listenerHandOver: ListenerHandOver?
  /// The chosen speed (kept while casting, applied again when playback comes back here).
  public private(set) var rate: Float = 1
  /// A story is loaded and hasn't ended: pause, seek and skip have an effect.
  public var isLoaded: Bool { current != nil && !itemEnded }
  /// The stories whose downloaded files must not be deleted: the one loaded (playing or
  /// paused, also on a speaker: it may come back to this device mid-story) and the one being
  /// started, whose file is looked up before the old story is let go. Empty once the last story
  /// has ended.
  public var episodesInUse: Set<String> {
    var ids: Set<String> = []
    if isLoaded, let id = current?.id { ids.insert(id) }
    if let starting { ids.insert(starting) }
    return ids
  }
  /// There is a story after the current one (Next would do something). In list mode, offline,
  /// Next skips stories that aren't downloaded, which this doesn't see (the check is async).
  public var hasNext: Bool {
    guard let current else { return false }
    return nextInOrder(after: current.id) != nil
  }
  /// The stories being played in order, or nil in library mode (see "Queue model" above). Only
  /// set while the current story belongs to it.
  public private(set) var playList: PlayList?
  /// Short, user-facing message from the last failed action; cleared when a story starts.
  public private(set) var lastError: String?
  /// Bumped on every failure, so the same message twice in a row is still noticed.
  public private(set) var errorCount = 0
  public let sleepTimer: SleepTimer
  /// Which kind of player is active. While `.remote`, nothing plays on this device, so the app
  /// should not activate its audio session for playback.
  public private(set) var activePlayerKind: PlayerKind = .local
  /// The speed the story really plays at: remote receivers (Cast) always play at 1x.
  public var effectiveRate: Float { activePlayerKind == .remote ? 1 : rate }

  /// Awaited before a command that starts or resumes playback (`play`, `play(list:)`, `next`,
  /// `previous`, `resume`, and `togglePlayPause` when it would start), outside the command queue.
  /// The Cast session model holds the command here while the speaker's session is coming back
  /// or lost, because which player the command lands on (`activePlayerKind`) is only right once
  /// the session has settled: a story started on this device meanwhile would play over a
  /// speaker that still has the old queue (#101). Never held: pause, seek, skip, and the engine's
  /// own advance. Must not call the engine's commands.
  ///
  /// While commands wait here, only the latest of them runs: a child pressing Next five times
  /// while nothing seems to happen means "skip", not "skip five", and Play after Next means
  /// Play. Pause, `stop()` and `unload()` cancel every command waiting (`holdEpoch`), and a
  /// play/pause toggle while one waits is a pause. A toggle remembers at the tap whether it
  /// meant play.
  @ObservationIgnored public var beforeStartingPlayback: (@MainActor () async -> StartAdmission)?
  /// Counts commands that start playback, to find the latest of those held.
  @ObservationIgnored private var startRequests = 0
  /// Bumped by pause, stop and unload: a start held before it is dropped.
  @ObservationIgnored private(set) var holdEpoch = 0 {
    didSet { if heldStarts > 0 { onHeldStartsCancelled?() } }
  }
  /// Told when a pause or a stop cancels starts held in `beforeStartingPlayback`.
  @ObservationIgnored var onHeldStartsCancelled: (@MainActor () -> Void)?
  /// Counts the starts `beforeStartingPlayback` dropped: nothing plays for them.
  @ObservationIgnored public private(set) var droppedStarts = 0
  /// Commands waiting in `beforeStartingPlayback` now.
  @ObservationIgnored private var heldStarts = 0

  /// Replaced only by `switchPlayer(to:kind:)` and `replaceLocalPlayer(_:)`.
  @ObservationIgnored private(set) var player: any AudioPlayer
  /// This device's player: the active one while `.local`, the one playback comes back to after
  /// casting. Set by every switch to `.local` and by `replaceLocalPlayer(_:)`.
  @ObservationIgnored public private(set) var localPlayer: any AudioPlayer
  /// The active player's position can't be trusted and it isn't paused again; the next switch
  /// replaces it. Either it died with the system's media services (`.mediaServicesLost`), or it
  /// is a speaker going away whose item is no longer the current story.
  @ObservationIgnored private var playerLost = false
  /// The Cast session is ending (`noteRemoteSessionEnding()`): nothing more is loaded on the
  /// speaker. Cleared by the next player switch.
  @ObservationIgnored private var remoteSessionEnding = false
  @ObservationIgnored private let catalog: CatalogStore
  @ObservationIgnored private let endpoint: any ContentEndpointProvider
  @ObservationIgnored private let files: any LocalFileResolving
  @ObservationIgnored private let prefetcher: (any CollectionPrefetcher)?
  @ObservationIgnored private let store: any FamilyStore
  @ObservationIgnored private let outbox: any Outbox
  @ObservationIgnored private let deviceId: @MainActor () -> String
  @ObservationIgnored private let clock: any WallClock
  /// Whether the device can reach the internet right now. An undownloaded story can't be
  /// played while it can't.
  @ObservationIgnored private let isOnline: @MainActor () -> Bool
  @ObservationIgnored private let log = Logger(subsystem: "MWPKit", category: "playback")
  /// Shuffles lists; injected so tests can seed it.
  @ObservationIgnored private var random: BoxedRandomNumberGenerator

  /// Last command in the serial queue.
  @ObservationIgnored private var tail: Task<Void, Never>?
  @ObservationIgnored private var recorder: PlaybackRecorder?
  /// Everyone credited with a listen in the current play-through, across listener changes (so
  /// someone who leaves and rejoins isn't credited twice). Reset when a new play-through starts.
  @ObservationIgnored private var creditedThisPlayThrough: Set<String> = []
  /// A replay began here, and the player hasn't reported a place in it yet: what it reports may
  /// still be from before the jump, which must not count as hearing it again (`isOfReplay`).
  @ObservationIgnored private var replayStart: (place: Double, at: Date)?
  /// The story stopped because it failed (playback error, failed handover): who had been
  /// credited by then. Resuming that story continues the same play-through, so they get no
  /// second listen. Cleared when another play-through starts or the story is left.
  @ObservationIgnored private var interruptedPlayThrough:
    (episodeId: String, credited: Set<String>)?
  /// Bumped whenever the loaded item changes or ends; events carry the value they began with.
  @ObservationIgnored private var generation = 0
  /// The current story played to its end (or failed): nothing is loaded to resume.
  @ObservationIgnored private var itemEnded = false
  /// The story `start` is working on, from the first step until it is loaded (or has failed).
  @ObservationIgnored private var starting: String?
  @ObservationIgnored private var prefetchedCollections: Set<String> = []
  /// Called after a listener's place was saved: a story started (or its listeners changed), was
  /// heard to the end, or was put away (the places the automatic downloads follow).
  @ObservationIgnored public var onPlaceChanged: (@MainActor () -> Void)?
  /// The bedtime fade has lowered the active player's volume (it is put back to 1 at the end of
  /// the fade, or as soon as anything else happens).
  @ObservationIgnored private var volumeLowered = false

  public init(
    player: any AudioPlayer, catalog: CatalogStore, endpoint: any ContentEndpointProvider,
    files: any LocalFileResolving, prefetcher: (any CollectionPrefetcher)?,
    store: any FamilyStore, outbox: any Outbox, deviceId: @escaping @MainActor () -> String,
    clock: any WallClock, sleepTimer: SleepTimer = SleepTimer(),
    isOnline: @escaping @MainActor () -> Bool = { true },
    random: any RandomNumberGenerator = SystemRandomNumberGenerator()
  ) {
    self.random = BoxedRandomNumberGenerator(base: random)
    self.player = player
    self.localPlayer = player
    self.catalog = catalog
    self.endpoint = endpoint
    self.files = files
    self.prefetcher = prefetcher
    self.store = store
    self.outbox = outbox
    self.deviceId = deviceId
    self.clock = clock
    self.sleepTimer = sleepTimer
    self.isOnline = isOnline
    player.rate = rate
    sleepTimer.onFire = { [weak self] in await self?.sleepTimerFired() }
    sleepTimer.onChange = { [weak self] in self?.sleepTimerChanged() }
  }

  /// A fixed device id (tests, previews).
  public convenience init(
    player: any AudioPlayer, catalog: CatalogStore, endpoint: any ContentEndpointProvider,
    files: any LocalFileResolving, prefetcher: (any CollectionPrefetcher)?,
    store: any FamilyStore, outbox: any Outbox, deviceId: String, clock: any WallClock,
    sleepTimer: SleepTimer = SleepTimer(), isOnline: @escaping @MainActor () -> Bool = { true },
    random: any RandomNumberGenerator = SystemRandomNumberGenerator()
  ) {
    self.init(
      player: player, catalog: catalog, endpoint: endpoint, files: files, prefetcher: prefetcher,
      store: store, outbox: outbox, deviceId: { deviceId }, clock: clock, sleepTimer: sleepTimer,
      isOnline: isOnline, random: random)
  }

  // MARK: - Public commands (each queued behind the previous one)

  /// `.userSelected` resumes the earliest saved place among `listeners`; `.startOver` and
  /// `.sequentialAdvance` start at 0:00. Returns false when the command was cancelled while held
  /// for the Cast session (a pause, or a later start, came in first; or the speaker couldn't be
  /// reached and the user did not choose this device): nothing was started. True
  /// means it ran, not that the story started: a failure is in `lastError` and `errorCount`.
  @discardableResult
  public func play(episodeId: String, listeners ids: [String], reason: StartReason) async -> Bool {
    guard await admitStart() != nil else { return false }
    await enqueue { await self.doPlay(episodeId, ids, reason) }.value
    return true
  }

  /// Plays `episodeIds` in that order (`shuffled`: in an order chosen once, now, and kept for the
  /// run), the first story resuming like a story picked in the library (`.userSelected`) and the
  /// others from 0:00, and stops after the last: see "Queue model". Starts the first story
  /// that exists in the catalog (and, offline, is downloaded); ids the catalog doesn't know are
  /// dropped. With nothing to play it says so (`lastError`) and leaves the current story alone.
  /// Replaces any list already playing.
  public func play(list episodeIds: [String], shuffled: Bool, listeners ids: [String]) async {
    guard await admitStart() != nil else { return }
    await enqueue { await self.doPlayList(episodeIds, shuffled: shuffled, ids) }.value
  }

  /// Next story from 0:00: the next in the list, in list mode; else the next in the library
  /// (crossing seasons and collections). Does nothing after the list's or the library's last
  /// story.
  public func next() async {
    guard await admitStart() != nil else { return }
    await enqueue { await self.doNext() }.value
  }

  /// Restarts the current story when more than 5 s in; otherwise the previous story from 0:00
  /// (of the list, in list mode). Before the first story, restarts it.
  public func previous() async {
    guard await admitStart() != nil else { return }
    await enqueue { await self.doPrevious() }.value
  }

  /// Plays or pauses. Pausing is never held, and while a start is held it is a pause (it
  /// cancels the start). A toggle that starts playback is held like any start and, if it was,
  /// plays what it meant at the tap even if something else started meanwhile.
  public func togglePlayPause() async {
    if heldStarts > 0 {
      await pause()
      return
    }
    var held = false
    // The button showed Pause for a story on the speaker: if the story has come back here by the
    // time the tap runs (paused), it must not start this device.
    let pausesSpeaker = isPlaying && activePlayerKind == .remote
    if !isPlaying {
      guard let wasHeld = await admitStart() else { return }
      held = wasHeld
    }
    await enqueue {
      if pausesSpeaker && self.activePlayerKind == .local { return await self.doPause() }
      if self.isPlaying && !held { await self.doPause() } else { await self.doResume() }
    }.value
  }

  /// Told (not awaited, so it may call back into the engine) when a sleep timer stopped playback
  /// that was playing: a `.minutes` timer that ran out, or the end of a story or of a bedtime run
  /// (`stopAfterStory`). Not told when the timer fires on a story that is already paused, nor
  /// when it is only switched off. The audio session uses it to hand the audio back
  /// (`AudioHandback`).
  public var onSleepTimerStop: (@MainActor () -> Void)?

  /// The timer ran out (`.minutes`): pause. It only counts as a stop if the story was playing,
  /// decided inside the command queue: behind a load in progress (an auto-advance) the new story
  /// is what plays by then, and behind a user's pause that was already queued nothing plays.
  private func sleepTimerFired() async {
    holdEpoch += 1
    let wasPlaying = await enqueue {
      let playing = self.isPlaying
      await self.doPause()
      return playing
    }.value
    if wasPlaying { onSleepTimerStop?() }
  }

  /// A story was put away by `unloadKeepingPlace` (kid mode) and none has started since: nothing
  /// ended, so the audio session does not hand the audio back for it.
  public private(set) var putAwayQuietly = false

  /// Pauses and saves the place. Cancels the starts held for the Cast session.
  public func pause() async {
    holdEpoch += 1
    await enqueue { await self.doPause() }.value
  }

  /// Resumes the loaded story; after a story ended, plays it again from its saved place.
  public func resume() async {
    guard await admitStart() != nil else { return }
    await enqueue { await self.doResume() }.value
  }

  /// `resume()` for the Cast session model's own handover, which must not wait for itself.
  func resumeAfterHandover() async { await enqueue { await self.doResume() }.value }

  /// Waits in `beforeStartingPlayback`, then says whether the command still runs: not if a later
  /// start or a pause came in meanwhile, or the gate dropped it (nil). Otherwise whether it
  /// waited.
  private func admitStart() async -> Bool? {
    startRequests += 1
    let mine = startRequests
    let epoch = holdEpoch
    guard let gate = beforeStartingPlayback else { return false }
    heldStarts += 1
    defer { heldStarts -= 1 }
    switch await gate() {
    case .atOnce: return false
    case .held:
      // Only a wait can have let something else in.
      return mine == startRequests && epoch == holdEpoch ? true : nil
    case .dropped:
      droppedStarts += 1
      return nil
    }
  }

  /// Seeks relative to the current position, clamped to the story.
  public func skip(by seconds: Double) async {
    await enqueue { await self.doSkip(seconds) }.value
  }

  /// Seeks to an absolute position, clamped to the story. Does nothing without a loaded story.
  public func seek(to seconds: Double) async {
    await enqueue { await self.doSeek(to: seconds) }.value
  }

  /// Accepts only `offeredRates`. Applies immediately (no queue: it only touches the player).
  @discardableResult public func setRate(_ r: Float) -> Bool {
    guard Self.offeredRates.contains(r) else { return false }
    // Observers extrapolate from the place they heard at the old rate: tell them the place now
    // (in the background the last one may be a quiet tick's), then the new rate.
    position = placeNow
    rate = r
    player.rate = r
    return true
  }

  /// Pauses, saves the place and unloads the story, forgetting the listeners: nothing is left
  /// to resume, so nothing more is recorded for them (e.g. the only listener was removed).
  /// Past 90% the story counts as finished (place back to 0:00).
  public func stop() async {
    holdEpoch += 1
    await enqueue { await self.doStop(keepListeners: false) }.value
  }

  /// Like `stop()` but keeps the listeners, so Continue still offers the story (e.g. its
  /// downloads are being removed).
  public func unload() async {
    holdEpoch += 1
    await enqueue { await self.doStop(keepListeners: true) }.value
  }

  /// Like `unload()`, but the place is saved exactly as it is: a story paused past 90% is not
  /// treated as finished (no reset to 0:00, no listen of its own). For putting a paused story
  /// away so someone else's story can be shown (kid mode), not for a story that has ended.
  public func unloadKeepingPlace() async {
    holdEpoch += 1
    await enqueue { await self.doStop(keepListeners: true, finishing: false) }.value
  }

  /// Sets or clears the `listenerHandOver`. Nothing is saved or reloaded now.
  public func handOverListeners(_ handOver: ListenerHandOver?) { listenerHandOver = handOver }

  /// Saves the place now: pause, interruption, background, route change.
  public func flush() async { await enqueue { await self.doFlush() }.value }

  /// Switching listeners mid-story saves the old set's place (no `finished()`, so no listen
  /// credit unless the place is already past 90%), then starts a fresh play-through for the
  /// new set at the current position. A listener who joins at or past 90% is credited with a
  /// listen right away (accepted: they heard the end); one who stays keeps the credit already
  /// given and gets no second listen. The same set again does nothing. When nothing is
  /// playing this only sets the listeners. An empty list is rejected with `lastError`.
  ///
  /// The device id is read when the fresh recorder is made, so if the device paired mid-play
  /// the outgoing recorder's final save carries the old id and the new recorder the new one.
  /// Mixed ids within a play-through are accepted: `SyncEngine` rewrites foreign-id ops to the
  /// server id before upload.
  public func changeListeners(_ ids: [String]) async {
    await enqueue { await self.doChangeListeners(ids) }.value
  }

  /// Moves playback to `newPlayer` (e.g. a Cast receiver, or back to this device) without
  /// starting a new play-through: the same recorder keeps recording, so the place carries over,
  /// no extra listen is credited and a natural end calls `finished()` once.
  ///
  /// With a story loaded: saves the place, pauses the old player, loads the same story on the
  /// new one at that place and resumes it only if it was playing. The old player's later events
  /// are dropped. With nothing loaded the player is just swapped.
  ///
  /// `.remote` always streams the CDN URL (never a local file); without one it sets
  /// `lastError` and stays on the current player. `.local` prefers the downloaded file; if
  /// nothing can be played it still swaps (the old player may be gone) and leaves the story
  /// unloaded at its saved place, so Play retries from there.
  ///
  /// Remote players may ignore `rate`; the engine keeps its rate and applies it to each player.
  ///
  /// Returns true when the new player loaded the story or nothing was loaded; false when the
  /// handover failed (`lastError` says why). A successful handover clears `lastError`.
  @discardableResult
  public func switchPlayer(to newPlayer: any AudioPlayer, kind: PlayerKind) async -> Bool {
    await enqueue { await self.doSwitchPlayer(newPlayer, kind, oldPlayerLost: false) }.value
  }

  /// Moves playback back to this device's player after a remote session ended, in one queued
  /// command, so nothing can start the next story on the speaker in between. Anything the
  /// speaker reported before this command is handled first (so the engine settles on the item
  /// the receiver last reported); anything it sends after is dropped. The story is loaded here
  /// paused at its saved place, whatever the speaker was doing. Does nothing while `.local`.
  /// Returns false when the story couldn't be loaded here (`lastError` says why).
  ///
  /// `speakerLost`: the speaker is not ours to command (it plays another sender's story, or the
  /// session is gone): it is not told to pause, and the place is the last one heard.
  @discardableResult
  public func returnToLocalPlayer(speakerLost: Bool = false) async -> Bool {
    await enqueue { await self.doReturnToLocalPlayer(speakerLost: speakerLost) }.value
  }

  /// The sleep timer was set, cleared or fired. A fade in progress ends at once. A `.stories`
  /// run starts counting with the story that is loaded now (queued, so a story still loading
  /// counts, not the one it replaces). A receiver plays on through its queue without us, so what
  /// it was told to play after this story has to follow (`RemoteQueue.items`).
  private func sleepTimerChanged() {
    restoreVolume()
    updateTickInterval()
    enqueue(awaited: false) { await self.doTimerChanged() }
  }

  private func doTimerChanged() async {
    if sleepTimer.mode == .endOfStory, isLoaded, let current {
      sleepTimer.storyStarted(current.id)
    }
    if case .stories = sleepTimer.mode, sleepTimer.storiesStarted == 0, isLoaded, let current {
      sleepTimer.storyStarted(current.id)
    }
    await doRefreshRemoteQueue()
    updateTickInterval()
  }

  private func doRefreshRemoteQueue() async {
    guard activePlayerKind == .remote, isLoaded, !playerLost, let episode = current,
      let updater = player as? any RemoteQueueUpdating, let index = catalog.index,
      let endpoint = await endpoint.current(),
      // Still the same story on the speaker after the await.
      activePlayerKind == .remote, current?.id == episode.id, isLoaded
    else { return }
    let items = RemoteQueue.items(
      startingAt: episode, index: index, endpoint: endpoint, sleepTimer: sleepTimer.mode,
      storyNumber: sleepTimer.storiesStarted, list: activeList)
    updater.updateUpcoming(Array(items.dropFirst()), after: episode.id)
    noteRemoteQueueSent()
  }

  /// A speaker that was lost is joined again while this device holds the story, paused (see
  /// `CastSessionModel`): makes `newPlayer` the active remote player without loading anything.
  /// The speaker has gone on with the queue it was given, so the story held here is stale until
  /// the session model has taken over what the speaker is on (`adopt`), or reloaded it.
  /// Does nothing while `.remote`.
  public func reattachRemote(_ newPlayer: any AudioPlayer) async {
    await enqueue { await self.doReattachRemote(newPlayer) }.value
  }

  /// The Cast session is about to end, or has: a story that ends on the speaker from here on
  /// moves on to the next story without loading it there (it is loaded here when the player
  /// switches back). Takes effect at once, ahead of commands already queued. Ignored while
  /// `.local`.
  public func noteRemoteSessionEnding() {
    if activePlayerKind == .remote { remoteSessionEnding = true }
  }

  /// A speaker already plays `episodeId` (a Cast session resumed after the app relaunched, with
  /// nothing loaded here): loads it on the active remote player at the receiver's `position`,
  /// paused unless `playing`, for `ids`, with its queue. Does nothing (returns false) unless the
  /// player is `.remote` with no story loaded, `ids` isn't empty and the story is in the catalog.
  ///
  /// The speaker's queue is loaded again, unless `queueNonce` (the tag its item carries) is the
  /// one of the queue sent for the bedtime run kept across the relaunch: then it is ours, stop
  /// flag and all, and is taken over as it is (the caller then adopts its status).
  ///
  /// A saved `.stories` run follows the speaker: it may have gone on since. If the speaker is on
  /// the story the run stops at or past it, the stop already happened and the timer turns off.
  @discardableResult
  public func adoptRemote(
    episodeId: String, listeners ids: [String], position: Double, playing: Bool,
    queueNonce: String? = nil
  ) async -> Bool {
    await enqueue {
      await self.doAdoptRemote(
        episodeId, ids, position: position, playing: playing, queueNonce: queueNonce)
    }.value
  }

  /// The speaker's queue was reloaded behind the engine's back (the audio key changed): a
  /// bedtime run keeps the new queue's tag.
  func noteRemoteQueueSent() {
    guard activePlayerKind == .remote else { return }
    sleepTimer.queueSent(
      nonce: (player as? any RemoteQueueAttaching)?.queueNonce, listIds: activeList?.ids)
  }

  /// The system's media services were reset: `fresh` replaces this device's dead player.
  /// Decided when the command runs: while `.local` the story moves to `fresh` paused at the
  /// engine's last known place (the dead player's position can't be trusted, and it isn't
  /// touched), keeping the play-through; while `.remote` `fresh` is only recorded as the
  /// player to come back to.
  public func replaceLocalPlayer(_ fresh: any AudioPlayer) async {
    await enqueue {
      if self.activePlayerKind == .local {
        _ = await self.doSwitchPlayer(fresh, .local, oldPlayerLost: true)
      } else {
        self.localPlayer = fresh
      }
    }.value
  }

  /// The story the current listeners were most recently on, at the place a list tap would
  /// resume. If they finished it (`PlaybackRules.isFinished`: a listen since it was last started,
  /// and nobody has a place in it), the next story from 0:00 instead (the first story of the next
  /// collection, if that was its last), or nil after the library's last story.
  public func continueTarget() async -> (episode: Episode, position: Double)? {
    await enqueue { await self.computeContinueTarget() }.value.map { ($0.episode, $0.position) }
  }

  // MARK: - Queue

  /// Identity (hash of `UnsafeCurrentTask`) of the task running the current command, if any.
  /// Task identity rather than a task-local: tasks a command merely starts (e.g. an
  /// observation callback's `Task {}`) inherit task-locals but may queue and await commands.
  @ObservationIgnored private var runningCommandTask: Int?

  /// True when called from the task that is running a queued command.
  var isInsideRunningCommand: Bool {
    guard let runningCommandTask else { return false }
    return withUnsafeCurrentTask { $0?.hashValue } == runningCommandTask
  }

  /// Runs `op` after every previously queued command. Commands never throw, so one failure
  /// can't break the chain.
  ///
  /// Never enqueue a command from inside a running command and await it: it waits for the
  /// running command, which waits for it (deadlock). Commands call the `do…` functions
  /// directly instead. DEBUG builds assert this; player events (`awaited: false`) are queued
  /// without being awaited, so they may arrive from anywhere.
  @discardableResult
  private func enqueue<T: Sendable>(
    awaited: Bool = true, _ op: @escaping @MainActor @Sendable () async -> T
  ) -> Task<T, Never> {
    assert(
      !awaited || !isInsideRunningCommand,
      "PlaybackEngine command queued from inside a running command (would deadlock)")
    let previous = tail
    let task = Task { @MainActor in
      await previous?.value
      self.runningCommandTask = withUnsafeCurrentTask { $0?.hashValue }
      defer { self.runningCommandTask = nil }
      return await op()
    }
    tail = Task { @MainActor in _ = await task.value }
    return task
  }

  // MARK: - Commands

  private func doPlay(
    _ episodeId: String, _ ids: [String], _ reason: StartReason,
    alreadyCredited: Set<String> = []
  ) async {
    let ids = Self.unique(ids)
    guard !ids.isEmpty else {
      fail(Self.noListenersMessage)
      return
    }
    guard let index = catalog.index else {
      fail(Self.notLoadedMessage)
      return
    }
    guard let episode = index.episode(episodeId) else {
      fail(Self.missingStoryMessage)
      return
    }
    var saved: [Double?] = []
    if reason == .userSelected {
      for id in ids { saved.append(await savedPosition(id, episode.id)) }
    }
    let startAt = PlaybackRules.startPosition(
      reason: reason, savedPositions: saved, duration: episode.durationSec)
    let carriedOn = await self.alreadyCredited(
      episode, startAt: startAt, saved: Array(zip(ids, saved)).map { (id: $0, place: $1) })
    // Another story, for listeners asked for: not the hand-over's carrying on.
    if listenerHandOver?.storyId != episodeId { listenerHandOver = nil }
    await start(
      episode, at: startAt, reason: reason, listeners: ids, index: index,
      alreadyCredited: alreadyCredited.union(carriedOn))
  }

  private func doPlayList(_ episodeIds: [String], shuffled: Bool, _ ids: [String]) async {
    let ids = Self.unique(ids)
    guard !ids.isEmpty else {
      fail(Self.noListenersMessage)
      return
    }
    guard let index = catalog.index else {
      fail(Self.notLoadedMessage)
      return
    }
    let known = episodeIds.filter { index.episode($0) != nil }
    guard !known.isEmpty else {
      fail(Self.noStoriesMessage)
      return
    }
    let list =
      shuffled ? PlayList(ids: known, shuffledUsing: &random) : PlayList(ids: known)
    guard let first = await firstPlayable(list.ids.compactMap(index.episode)) else {
      fail(Self.notDownloadedMessage)
      return
    }
    // The first story is chosen like a story picked in the library: it resumes the earliest
    // saved place among the listeners (0:00 if that is past the finished mark). Next and the
    // auto-advance after it start at 0:00.
    var saved: [Double?] = []
    for id in ids { saved.append(await savedPosition(id, first.id)) }
    let startAt = PlaybackRules.startPosition(
      reason: .userSelected, savedPositions: saved, duration: first.durationSec)
    let carriedOn = await alreadyCredited(
      first, startAt: startAt, saved: Array(zip(ids, saved)).map { (id: $0, place: $1) })
    listenerHandOver = nil  // a list for listeners asked for
    await start(
      first, at: startAt, reason: .userSelected, listeners: ids, index: index,
      alreadyCredited: carriedOn, list: list)
  }

  private func doNext() async {
    guard let current, let index = catalog.index else { return }
    if let list = activeList {
      let candidates = list.following(current.id, index: index)
      if candidates.isEmpty { return }  // the list's last story: nothing to say
      guard let next = await firstPlayable(candidates) else {
        fail(Self.notDownloadedMessage)
        return
      }
      await start(next, at: 0, reason: .sequentialAdvance, listeners: listeners, index: index)
      return
    }
    guard let next = index.nextEpisode(after: current.id) else { return }
    await start(next, at: 0, reason: .sequentialAdvance, listeners: listeners, index: index)
  }

  private func doPrevious() async {
    guard let current, let index = catalog.index else { return }
    if itemEnded {
      await start(current, at: 0, reason: .startOver, listeners: listeners, index: index)
    } else if currentTime > Self.previousRestartThreshold {
      await performSeek(to: 0)
    } else if let previous = await previousInOrder(before: current, index: index) {
      // Going back never adds a story to a bedtime run.
      await start(
        previous, at: 0, reason: .sequentialAdvance, listeners: listeners, index: index,
        runSteps: 0)
    } else {
      await performSeek(to: 0)
    }
  }

  private func doPause() async {
    guard current != nil, !itemEnded else { return }
    player.pause()
    restoreVolume()
    isPlaying = false
    await doFlush()
  }

  private func doResume() async {
    guard let current else { return }
    if itemEnded {
      // After a failure this continues the same play-through: no second listen.
      let carried =
        interruptedPlayThrough.flatMap { $0.episodeId == current.id ? $0.credited : nil } ?? []
      await doPlay(current.id, listeners, .userSelected, alreadyCredited: carried)
      return
    }
    player.rate = rate
    isPlaying = true
    updateTickInterval()  // the fade may apply again: its ticks every second from now
    // Resuming inside a bedtime's last minute starts at the volume for that place.
    applyFade(at: currentTime)
    player.play()
    if let recorder {
      do {
        if try await recorder.resumed() { onPlaceChanged?() }
      } catch { log.error("saving the resumed story as last played failed: \(error)") }
    }
  }

  private func doSkip(_ seconds: Double) async {
    guard let current, !itemEnded, seconds.isFinite else { return }
    var target = max(0, currentTime + seconds)
    if current.durationSec > 0 { target = min(target, current.durationSec) }
    await performSeek(to: target)
  }

  private func doSeek(to seconds: Double) async {
    guard let current, !itemEnded, seconds.isFinite else { return }
    var target = max(0, seconds)
    if current.durationSec > 0 { target = min(target, current.durationSec) }
    await performSeek(to: target)
  }

  private func doStop(keepListeners: Bool, finishing: Bool = true) async {
    let hadRecorder = recorder != nil && current != nil && !itemEnded
    if current != nil, !itemEnded {
      player.pause()
      restoreVolume()
      let p = currentTime
      if p.isFinite { position = p }
      if let recorder {
        if finishing {
          await leave(recorder, at: p)
        } else {
          do { try await recorder.flush(position: p) } catch {
            log.error("flush when putting a story away failed: \(error)")
          }
        }
      }
    }
    generation += 1
    recorder = nil
    interruptedPlayThrough = nil
    itemEnded = true
    current = nil
    playList = nil
    listenerHandOver = nil
    if !keepListeners { listeners = [] }
    isPlaying = false
    position = 0
    putAwayQuietly = !finishing
    if hadRecorder { onPlaceChanged?() }  // saved on the way out, finished or not
  }

  /// The active player's position; the last known one while that player is lost.
  private var currentTime: Double {
    guard !playerLost else { return position }
    let t = player.currentTime
    return isOfReplay(t) ? t : position
  }

  /// Where the story is now, for telling observers between ticks: the player's own place while
  /// a story is loaded and playable, otherwise the place already known.
  private var placeNow: Double {
    guard current != nil, !itemEnded else { return storedPosition }
    let t = currentTime
    return t.isFinite ? t : storedPosition
  }

  private func doFlush() async {
    await doFlush(at: currentTime)
  }

  private func doFlush(at p: Double) async {
    guard let recorder, !itemEnded else { return }
    if p.isFinite { position = p }
    do { try await recorder.flush(position: p) } catch { log.error("flush failed: \(error)") }
  }

  private func doChangeListeners(_ ids: [String]) async {
    let ids = Self.unique(ids)
    guard !ids.isEmpty else {
      fail(Self.noListenersMessage)
      return
    }
    listenerHandOver = nil  // set explicitly
    if recorder != nil, Set(ids) == Set(listeners) {
      listeners = ids
      return
    }
    listeners = ids
    guard let episode = current, !itemEnded else { return }
    let p = currentTime
    if let old = recorder {
      recorder = nil
      do { try await old.flush(position: p) } catch {
        log.error("flush on listener change failed: \(error)")
      }
      creditedThisPlayThrough.formUnion(await old.creditedListeners)
    }
    let carried = creditedThisPlayThrough.intersection(ids)
    do {
      let fresh = try await makeRecorder(episode, ids, alreadyCredited: carried)
      try await fresh.flush(position: p)
      recorder = fresh
    } catch {
      log.error("recorder for new listeners failed: \(error)")
      fail(Self.startFailedMessage)
    }
  }

  private func doReattachRemote(_ newPlayer: any AudioPlayer) async {
    guard activePlayerKind == .local else { return }
    guard current != nil, !itemEnded else {
      swapPlayer(to: newPlayer, kind: .remote)
      return
    }
    if isPlaying { player.pause() }
    restoreVolume()
    isPlaying = false
    // The old player's events (and the speaker's, from before it left) are stale from here on.
    generation += 1
    let gen = generation
    swapPlayer(to: newPlayer, kind: .remote)
    (newPlayer as? any RemoteQueueAttaching)?.rebind { [weak self] event in
      guard let self else { return Task {} }
      return self.enqueue(awaited: false) { await self.handle(event, generation: gen) }
    }
    noteRemoteQueueSent()
  }

  private func doReturnToLocalPlayer(speakerLost: Bool) async -> Bool {
    guard activePlayerKind == .remote else { return true }
    isPlaying = false  // the handover below leaves the story paused
    return await doSwitchPlayer(localPlayer, .local, oldPlayerLost: speakerLost)
  }

  /// Whether the listener's last story is this one, or not known.
  private func wasLastOn(_ episodeId: String, _ profileId: String) async -> Bool {
    do {
      guard let state = try await store.state(profileId: profileId) else { return true }
      return state.lastEpisodeId == episodeId
    } catch {
      log.error("reading the last played story failed: \(error)")
      return true
    }
  }

  private func doAdoptRemote(
    _ episodeId: String, _ ids: [String], position: Double, playing: Bool, queueNonce: String?
  ) async -> Bool {
    let ids = Self.unique(ids)
    guard activePlayerKind == .remote, !isLoaded, !ids.isEmpty, let index = catalog.index,
      let episode = index.episode(episodeId), position.isFinite
    else { return false }
    // Who already has this listen? The engine before the relaunch credits at the 90% tick and
    // that tick saves the place, so a saved place at or past 90% means credited. (It may have
    // been suspended with the phone locked and never got there: then nobody is credited yet,
    // and flushing at the speaker's place below credits those who are past 90% exactly once.)
    // Not if they were last on another story: the speaker went on to this one by itself, and the
    // place is from an earlier visit.
    var credited = Set<String>()
    if episode.durationSec > 0 {
      for id in ids {
        if let saved = await savedPosition(id, episode.id),
          saved >= Self.finishedFraction * episode.durationSec,
          await wasLastOn(episode.id, id)
        {
          credited.insert(id)
        }
      }
    }
    // A bedtime run saved by the last launch is only taken up if this speaker is on its queue:
    // our own queue tag, or a story the run's queue holds. Anything else (the receiver timed
    // out and another sender or a later session owns it) is unrelated and forgets the run.
    //
    // If that queue was built from a play list, the list comes back with the run (its ids were
    // saved with it): the engine goes on following the list, in order, from the story the
    // speaker is on. A list that can't be restored (a story has left the catalog, or the
    // speaker is on a story outside it) is not guessed at as a list: the queue is loaded again
    // below (never taken over by its tag), in library order from the story the speaker is on,
    // with the stop where library order puts it. How far the speaker is along the run still
    // comes from the saved ids, ghosts included (`storiesOn`): the speaker's queue held them.
    var restoredList: PlayList?
    if let pending = sleepTimer.pendingRun {
      let saved = Self.restoreList(pending.listIds, containing: episode, index: index)
      let ours = queueNonce != nil && queueNonce == pending.queueNonce
      let within = pending.storyId.flatMap { index.episode($0) }.map {
        Self.storiesOn(from: $0, to: episode, index: index, list: saved, savedIds: pending.listIds)
          != nil
      }
      if ours || within == true {
        sleepTimer.applyPendingRun()
        restoredList = saved
        // End of story kept with a list: its stop is on the item after the story it was set on.
        // The speaker being on another story means the stop already happened: the timer is off
        // but the queue is still ours, so a speaker that is playing isn't reloaded.
        if sleepTimer.runStoryId != episode.id { sleepTimer.endStopPassed() }
      } else {
        sleepTimer.discardPendingRun()
      }
    }
    // A bedtime run kept across the relaunch: how far on the speaker is from the story it was on.
    var steps = 1
    if case .stories(let n) = sleepTimer.mode, let runId = sleepTimer.runStoryId,
      let runEpisode = index.episode(runId)
    {
      if let at = Self.storiesOn(
        from: runEpisode, to: episode, index: index, list: restoredList,
        savedIds: sleepTimer.queueListIds)
      {
        steps = at
        // On the stop item or beyond: the speaker stopped there while the app was away.
        if sleepTimer.storiesStarted + at > n { sleepTimer.set(.off) }
      } else {
        steps = 0  // behind the run's story, or unknown: going back adds nothing
      }
    }
    // Taking over the speaker's own queue sends nothing, so the queue rebuilt for it below only
    // names the items the speaker reports back (by episode id). It runs from the adopted story
    // for up to 50 items, which can be longer than what the speaker has left (its queue was
    // capped at its own first story), and that is harmless: the extra items are never reported,
    // and `updateUpcoming` treats a shorter capped tail as the same queue (no reload). Where the
    // two really differ (flags), the next refresh sends one reload that puts the speaker right.
    var keepQueue: String?
    var onARun = restoredList != nil
    if case .stories = sleepTimer.mode { onARun = true }
    if let queueNonce, queueNonce == sleepTimer.queueNonce, onARun,
      sleepTimer.queueListIds == nil || restoredList != nil,
      player is any RemoteQueueAttaching
    {
      keepQueue = queueNonce
    }
    // `.startOver` saves the receiver's place right away (a paused story ticks no more).
    await start(
      episode, at: max(0, position), reason: .startOver, listeners: ids, index: index,
      alreadyCredited: credited, autoplay: playing,
      // The speaker's queue may have run on into a collection the user removed: adopting it
      // must not bring that collection back.
      userChose: false, runSteps: steps, attachNonce: keepQueue, list: restoredList)
    return isLoaded
  }

  /// How many stories on from `runStory` the speaker's `episode` is in the queue the run sent,
  /// or nil if it is behind it or not in it. With a restored `list` or no saved list, that queue
  /// is the list's or the library's. With `savedIds` but no restored list (a story has left the
  /// catalog), it is the saved ids' own order, counted by position: the speaker's queue held
  /// every one of them, whether or not the catalog still knows it.
  private static func storiesOn(
    from runStory: Episode, to episode: Episode, index: CatalogIndex, list: PlayList?,
    savedIds: [String]?
  ) -> Int? {
    if list == nil, let savedIds {
      guard let from = savedIds.firstIndex(of: runStory.id),
        let to = savedIds.firstIndex(of: episode.id), to >= from
      else { return nil }
      return to - from
    }
    return RemoteQueue.episodes(startingAt: runStory, index: index, list: list)
      .firstIndex { $0.id == episode.id }
  }

  /// The play list saved with a bedtime run: `ids` in order, if every story is still in the
  /// catalog and `episode` is one of them. nil otherwise (and for a run in library order).
  private static func restoreList(
    _ ids: [String]?, containing episode: Episode, index: CatalogIndex
  ) -> PlayList? {
    guard let ids, ids.contains(episode.id), ids.allSatisfy({ index.episode($0) != nil }) else {
      return nil
    }
    return PlayList(ids: ids)
  }

  private func doSwitchPlayer(
    _ newPlayer: any AudioPlayer, _ kind: PlayerKind, oldPlayerLost: Bool
  ) async -> Bool {
    guard let episode = current, !itemEnded else {
      swapPlayer(to: newPlayer, kind: kind)
      return true
    }
    let url = await resolveURL(for: episode, kind: kind)
    if url == nil, kind == .remote {
      fail(Self.castNeedsInternetMessage)
      return false
    }
    let itemMetadata = await metadata(
      for: episode, kind: kind, storyNumber: sleepTimer.storyNumber(afterStarting: episode.id),
      list: playList)

    let lost = oldPlayerLost || playerLost
    let wasPlaying = isPlaying && !lost
    var p = lost ? position : player.currentTime
    if !p.isFinite { p = position }
    if !lost { player.pause() }
    restoreVolume()
    isPlaying = false
    // From here on the old player's events are stale.
    generation += 1
    let gen = generation
    position = p
    if let recorder {
      do { try await recorder.flush(position: p) } catch {
        log.error("flush on player handover failed: \(error)")
      }
    }
    swapPlayer(to: newPlayer, kind: kind)

    guard let url else {
      await unloadAfterFailedHandover(Self.notDownloadedMessage)
      return false
    }
    do {
      try await newPlayer.load(url, startAt: p, metadata: itemMetadata) { [weak self] event in
        guard let self else { return Task {} }
        return self.enqueue(awaited: false) { await self.handle(event, generation: gen) }
      }
    } catch {
      log.error("loading on the new player failed: \(error)")
      await unloadAfterFailedHandover(
        kind == .remote ? Self.castPlayFailedMessage : Self.startFailedMessage)
      return false
    }
    lastError = nil
    noteRemoteQueueSent()
    if wasPlaying {
      newPlayer.rate = rate
      newPlayer.play()
      isPlaying = true
    }
    return true
  }

  private func swapPlayer(to newPlayer: any AudioPlayer, kind: PlayerKind) {
    player = newPlayer
    playerLost = false
    remoteSessionEnding = false
    if kind == .local {
      localPlayer = newPlayer
      sleepTimer.queueSent(nonce: nil, listIds: nil)  // no queue on a speaker any more
    }
    activePlayerKind = kind
    newPlayer.rate = rate
    updateTickInterval()
  }

  /// The place is already saved: leave the story unloaded so Play starts it again from there.
  private func unloadAfterFailedHandover(_ message: String) async {
    generation += 1
    await rememberInterruptedPlayThrough()
    recorder = nil
    itemEnded = true
    isPlaying = false
    fail(message)
  }

  private struct ContinueTarget: Sendable {
    var episode: Episode
    var position: Double
  }

  private func computeContinueTarget() async -> ContinueTarget? {
    guard let index = catalog.index, !listeners.isEmpty else { return nil }
    var latest: ProfileState?
    for id in listeners {
      guard let state = await profileState(id) else { continue }
      if latest.map({ state.updatedAt > $0.updatedAt }) ?? true { latest = state }
    }
    guard let latest, let episode = index.episode(latest.lastEpisodeId) else { return nil }
    var saved: [Double?] = []
    var finished = false
    for id in listeners {
      let position = await savedPosition(id, episode.id)
      saved.append(position)
      if PlaybackRules.isFinished(
        position: position ?? 0, lastListen: await lastListen(id, episode.id),
        startedAt: latest.updatedAt)
      {
        finished = true
      }
    }
    if finished, saved.allSatisfy({ ($0 ?? 0) <= 0 }) {
      return index.nextEpisode(after: episode.id).map { ContinueTarget(episode: $0, position: 0) }
    }
    let position = PlaybackRules.startPosition(
      reason: .userSelected, savedPositions: saved, duration: episode.durationSec)
    return ContinueTarget(episode: episode, position: position)
  }

  // MARK: - Item lifecycle (always called from inside a queued command)

  private func start(
    _ episode: Episode, at startAt: Double, reason: StartReason, listeners ids: [String],
    index: CatalogIndex, alreadyCredited: Set<String> = [], autoplay: Bool = true,
    userChose: Bool? = nil, runSteps: Int = 1, attachNonce: String? = nil,
    list newList: PlayList? = nil
  ) async {
    starting = episode.id
    defer { starting = nil }
    // A story starting here is not the speaker's run resuming (an adoption has already taken
    // the saved run up, or forgotten it): a run saved by the last launch is over.
    sleepTimer.discardPendingRun()
    // Resolve first: if there's nothing to play, the current story is left exactly as it is.
    // Offline, a story that isn't downloaded can't be played: say so, rather than loading a
    // stream that fails (and saving place 0 for a story that never played).
    if await cannotPlayOffline(episode) {
      fail(Self.notDownloadedMessage)
      return
    }
    guard let url = await resolveURL(for: episode, kind: activePlayerKind) else {
      fail(activePlayerKind == .remote ? Self.castNeedsInternetMessage : Self.notDownloadedMessage)
      return
    }
    let itemMetadata = await metadata(
      for: episode, kind: activePlayerKind,
      storyNumber: sleepTimer.storyNumber(afterStarting: episode.id, steps: runSteps),
      list: newList ?? playList)

    // Committed to starting it. Carrying on from a story that plays for someone else (kid mode
    // ended), it is for the grown-ups, from its first save; with nobody chosen it isn't started.
    var ids = ids
    guard let carried = takeHandOver(for: episode.id, carrying: ids) else {
      await doStop(keepListeners: false)
      fail(Self.noListenersMessage)
      return
    }
    ids = carried

    putAwayQuietly = false
    // Tear down the current item: its events are stale from here on; save its place.
    generation += 1
    let gen = generation
    let previous = recorder
    recorder = nil
    if current != nil, !itemEnded {
      player.pause()
      if let previous { await leave(previous, at: currentTime) }
    }
    // Quiet first, then full volume: nothing is heard of the old story at the wrong level.
    restoreVolume()
    isPlaying = false

    let fresh: PlaybackRecorder
    do {
      fresh = try await makeRecorder(episode, ids, alreadyCredited: alreadyCredited)
      // Next/Start over overwrite the saved place right away, not on the first tick.
      if reason != .userSelected { try await fresh.flush(position: startAt) }
      let sink: AudioEventSink = { [weak self] event in
        guard let self else { return Task {} }
        return self.enqueue(awaited: false) { await self.handle(event, generation: gen) }
      }
      if let attachNonce, let attacher = player as? any RemoteQueueAttaching {
        let first = AudioQueueItem(
          episodeId: itemMetadata.episodeId, url: url, title: itemMetadata.title,
          subtitle: itemMetadata.subtitle, artworkURL: itemMetadata.artworkURL)
        attacher.attach(
          queue: [first] + itemMetadata.upcoming, nonce: attachNonce, startAt: startAt,
          playing: autoplay, onEvent: sink)
      } else {
        try await player.load(url, startAt: startAt, metadata: itemMetadata, onEvent: sink)
      }
    } catch {
      log.error("starting story failed: \(error)")
      generation += 1
      current = episode
      settleList(newList, on: episode)
      listeners = ids
      itemEnded = true
      fail(Self.startFailedMessage)
      return
    }

    recorder = fresh
    creditedThisPlayThrough = alreadyCredited.intersection(ids)
    replayStart = nil
    interruptedPlayThrough = nil
    sleepTimer.storyStarted(episode.id, steps: runSteps)
    current = episode
    settleList(newList, on: episode)
    listeners = ids
    position = startAt
    itemEnded = false
    lastError = nil
    player.rate = rate
    if attachNonce != nil {
      isPlaying = autoplay  // the speaker is already doing it: nothing is sent
    } else if autoplay {
      player.play()
      isPlaying = true
    }
    noteRemoteQueueSent()

    // Choosing a story always asks for its collection (it may have been removed since, and
    // choosing a story brings it back). Next / auto-advance only ask the first time, and never
    // bring back a collection the user removed (the advance may have run on into it).
    if let collectionId = index.collection(forEpisode: episode.id)?.id {
      let first = prefetchedCollections.insert(collectionId).inserted
      if userChose ?? (reason != .sequentialAdvance) {
        prefetcher?.ensureCollection(collectionId, index: index)
      } else if first {
        prefetcher?.prefetchUnlessRemoved(collectionId, index: index)
      }
    }
  }

  /// The listeners a story starting now is for. A different story than the hand-over's, started
  /// with the engine's own listeners (carrying on), takes the hand-over's, and nil when there are
  /// none. Anything else (the same story again, listeners someone chose) is as asked.
  private func takeHandOver(for episodeId: String, carrying ids: [String]) -> [String]? {
    guard let handOver = listenerHandOver, handOver.storyId != episodeId else { return ids }
    listenerHandOver = nil
    guard ids == listeners else { return ids }
    return handOver.listeners.isEmpty ? nil : handOver.listeners
  }

  private func handle(_ event: AudioPlayerEvent, generation gen: Int) async {
    guard gen == generation else { return }
    switch event {
    case .time(let t):
      guard t.isFinite else { return }
      guard isOfReplay(t) else { return }
      replayStart = nil
      if livePosition || announceNextTick || abs(t - announcedPosition) >= Self.quietPositionStep
        || isBehindAnnouncement(t)
      {
        position = t
      } else {
        storedPosition = t  // the place moves on; nobody is told (see `livePosition`)
      }
      announceNextTick = false
      updateTickInterval()
      applyFade(at: t)
      if let recorder {
        do { try await recorder.tick(position: t) } catch { log.error("tick failed: \(error)") }
      }
    case .ended:
      await itemDidEnd()
    case .mediaServicesLost:
      // Not the story's end: save the last known place, drop the dead item's later events and
      // wait for `replaceLocalPlayer` to load it on a fresh player (same recorder).
      log.error("media services lost under the current item")
      restoreVolume()
      generation += 1
      playerLost = true
      isPlaying = false
      await doFlush(at: position)
    case .failed(let reason):
      log.error("playback failed: \(reason)")
      // A dead or reset player may report 0: never move the saved place back to it.
      let p = player.currentTime
      await doFlush(at: p.isFinite && p > 0 ? p : position)
      generation += 1
      player.pause()
      restoreVolume()
      await rememberInterruptedPlayThrough()
      recorder = nil
      itemEnded = true
      isPlaying = false
      fail(activePlayerKind == .remote ? Self.castPlayFailedMessage : Self.playbackFailedMessage)
    case .stalled:
      announceNextTick = true
      await doFlush()
    case .itemChanged(let id, let finished, let catchingUp):
      await receiverMoved(to: id, finished: finished, catchingUp: catchingUp)
    case .playState(let playing):
      // The player already did it; only the engine's state follows. A pause saves the place.
      guard current != nil, !itemEnded, playing != isPlaying else { return }
      isPlaying = playing
      if !playing { await doFlush() }
    }
  }

  private func itemDidEnd() async {
    await endCurrentItem()
    // Stops here: end of story; the last story of a bedtime run; or a run with no story left
    // (the library or the list ended before the count did: stopping there leaves nothing armed).
    let next = current.flatMap { nextInOrder(after: $0.id) }
    // The list is over: nothing is kept of it for a relaunch.
    if activeList != nil, next == nil { sleepTimer.queueSent(nonce: nil, listIds: nil) }
    var isStoriesRun = false
    if case .stories = sleepTimer.mode { isStoriesRun = true }
    if sleepTimer.mode == .endOfStory || sleepTimer.isOnLastStory || (isStoriesRun && next == nil) {
      await stopAfterStory(settlingOn: next)
      return
    }
    if activePlayerKind == .remote, remoteSessionEnding {
      // The speaker is going away: the next story becomes current here, not loaded there. The
      // handover back to this device loads it (paused).
      if let next {
        await moveToItem(next)
        playerLost = true  // the speaker's position is the finished story's
      }
      return
    }
    // The library's or the list's last story ended: nothing more plays.
    guard let next, let current, let index = catalog.index else { return }
    // Offline, the next story may not be downloaded (the story that just ended was the last of
    // a downloaded collection): stop quietly, as at the library's end. A list skips on to the
    // next downloaded story instead, and stops quietly if there is none. Nothing is started, so
    // no recorder is made and no place is saved for a story that never played.
    let target: Episode?
    if let list = activeList {
      target = await firstPlayable(list.following(current.id, index: index))
    } else {
      target = await cannotPlayOffline(next) ? nil : next
    }
    guard let target else {
      if isStoriesRun { sleepTimer.set(.off) }  // the run can't go on: nothing stays armed
      return
    }
    await start(target, at: 0, reason: .sequentialAdvance, listeners: listeners, index: index)
  }

  /// The current story played to its end: its events are stale from here on and it is credited
  /// once. Nothing else starts.
  private func endCurrentItem() async {
    await settleReplayAtEnd()
    generation += 1
    let finishing = recorder
    recorder = nil
    interruptedPlayThrough = nil
    itemEnded = true
    isPlaying = false
    // The item is over, so nothing is heard when the volume comes back (a bedtime fade ended).
    restoreVolume()
    if let duration = current?.durationSec, duration > 0 { position = duration }
    if let finishing { await finish(finishing) }
  }

  /// The end-of-story timer (or the last story of a `.stories` run) stopped playback at the end
  /// of a story; the timer turns itself off.
  ///
  /// Here, the story that ended stays current (Play starts it again). On a speaker, `next` (the
  /// story the speaker moves on to) is loaded there paused at 0:00: the speaker's queue goes on
  /// without us, and whether it stopped by itself at the next item (the queue's autoplay-off
  /// item) or played on (it didn't honour the flag, or the phone's pause reached it mid-load) is
  /// up to the receiver. A load is the one command that leaves it in a known state, with the
  /// phone following it: Play then plays that story there, and Pause pauses it. Leaving the
  /// ended story current instead stopped the phone listening to a speaker that could still be
  /// playing, so the phone showed Play over it and Play started the ended story over.
  private func stopAfterStory(settlingOn next: Episode?) async {
    // Off first: the story loaded below gets a queue without the stop.
    sleepTimer.set(.off)
    onSleepTimerStop?()
    guard activePlayerKind == .remote, !remoteSessionEnding else { return }
    // If nothing can be loaded below, the speaker must not play on regardless.
    player.pause()
    guard let next, let index = catalog.index else { return }
    await start(
      next, at: 0, reason: .sequentialAdvance, listeners: listeners, index: index,
      autoplay: false)
  }

  /// A remote receiver went on to `id`, an item of the queue it was given, by itself: no load
  /// and no new generation (the queue is one load). Going ahead finishes the story we were on
  /// and every one the receiver played through in between, once each; the story it moved to
  /// starts at 0:00, with a new recorder. Going back (someone used the speaker's own controls)
  /// leaves the story as a Previous would. The story already current, and stories the catalog
  /// doesn't know, change nothing, so a repeated report credits nothing twice.
  ///
  /// The story we were on counts as finished only if the receiver said it played to its end
  /// (`finished`) or the last place heard was past 90%: so "next" on the speaker's own controls
  /// behaves like Next in the app (`leave`). Stories wholly skipped over, though, always count
  /// as finished: we can't tell otherwise, and a receiver only goes through a queue by itself
  /// at a natural end (this happens when the app was suspended and catches up).
  ///
  /// With the end-of-story timer set, a move seen live is the stop (`stopAfterStory`). So is a
  /// move onto the story the `.stories(n)` timer holds the speaker at (the one after the Nth);
  /// moves before that are the run going on, and count their stories. A move found while
  /// `catchingUp` already happened on the speaker, which stopped there by itself or has since
  /// been played again from its own controls: the timer has done its work and only turns off,
  /// and the phone follows whatever the speaker does now (no pause, no reload). A catching-up
  /// move that is still inside the run keeps the timer, with the count moved on.
  private func receiverMoved(to id: String, finished: Bool, catchingUp: Bool) async {
    guard let episode = current, !itemEnded, id != episode.id, let index = catalog.index,
      let target = index.episode(id)
    else { return }
    let ahead = RemoteQueue.episodes(startingAt: episode, index: index, list: activeList)
    guard let at = ahead.firstIndex(where: { $0.id == id }) else {
      // The player's own clock already belongs to the new item: use the last place heard.
      if let old = recorder { await leave(old, at: position) }
      recorder = nil
      await moveToItem(target, steps: 0)  // going back adds no story to a bedtime run
      // The story is now the run's last, or no longer: the speaker's stop has to follow.
      if case .stories = sleepTimer.mode { await doRefreshRemoteQueue() }
      return
    }
    let heldByTimer: Bool
    switch sleepTimer.mode {
    case .endOfStory: heldByTimer = true
    case .stories(let n): heldByTimer = sleepTimer.storyNumber(afterStarting: id, steps: at) > n
    case .off, .minutes: heldByTimer = false
    }
    if heldByTimer, catchingUp {
      sleepTimer.set(.off)
    } else if heldByTimer {
      // Stops where the story ended, on the story the speaker moved to (`stopAfterStory`).
      await endCurrentItem()
      for skipped in ahead[1..<at] { await creditSkipped(skipped) }
      await stopAfterStory(settlingOn: target)
      return
    }
    if finished { await settleReplayAtEnd() }
    let leaving = recorder
    recorder = nil
    // The player's own clock already belongs to the new item: use the last place heard.
    if let leaving {
      if finished { await finish(leaving) } else { await leave(leaving, at: position) }
    }
    for skipped in ahead[1..<at] { await creditSkipped(skipped) }
    await moveToItem(target, steps: at)
  }

  /// `episode` is now the current story, from 0:00, with a fresh recorder (its saved place is
  /// overwritten right away). The player isn't touched. A bedtime run moves on `steps` stories.
  private func moveToItem(_ episode: Episode, steps: Int = 1) async {
    replayStart = nil
    creditedThisPlayThrough = []
    interruptedPlayThrough = nil
    // The speaker went on by itself. With nobody chosen it isn't stopped from here (the callers
    // go on with this story, and the speaker plays on): the listeners stay as they were, so the
    // story's first save is the child's, until the app asks who's listening. Accepted: it needs
    // kid mode left on a playing story, nobody chosen, and the receiver moving on by itself.
    if let carried = takeHandOver(for: episode.id, carrying: listeners) { listeners = carried }
    do {
      let fresh = try await makeRecorder(episode, listeners)
      try await fresh.flush(position: 0)
      recorder = fresh
    } catch {
      log.error("recorder for the next story failed: \(error)")
      generation += 1
      current = episode
      settleList(nil, on: episode)
      itemEnded = true
      isPlaying = false
      fail(Self.startFailedMessage)
      return
    }
    sleepTimer.storyStarted(episode.id, steps: steps)
    current = episode
    settleList(nil, on: episode)
    position = 0
    itemEnded = false
    lastError = nil
  }

  /// A story the receiver played through while we weren't listening: one `finished()` for the
  /// current listeners.
  private func creditSkipped(_ episode: Episode) async {
    do {
      await finish(try await makeRecorder(episode, listeners))
    } catch {
      log.error("recorder for a skipped story failed: \(error)")
    }
  }

  /// Before dropping the recorder of a story that failed: remembers who it credited.
  private func rememberInterruptedPlayThrough() async {
    guard let episode = current else { return }
    var credited = creditedThisPlayThrough
    if let recorder { credited.formUnion(await recorder.creditedListeners) }
    interruptedPlayThrough = (episode.id, credited)
  }

  /// `finished()` once per natural end; retried once, then logged.
  private func finish(_ recorder: PlaybackRecorder) async {
    do {
      try await recorder.finished()
    } catch {
      log.error("finished() failed, retrying: \(error)")
      do { try await recorder.finished() } catch {
        log.error("finished() retry failed: \(error)")
      }
    }
    onPlaceChanged?()
  }

  /// Saves the place of a story being left; at or past 90% it counts as finished instead.
  private func leave(_ recorder: PlaybackRecorder, at p: Double) async {
    if let duration = current?.durationSec, duration > 0, p.isFinite,
      p >= Self.finishedFraction * duration
    {
      await finish(recorder)
      return
    }
    do { try await recorder.flush(position: p) } catch {
      log.error("flush when leaving a story failed: \(error)")
    }
  }

  private func performSeek(to seconds: Double) async {
    if seconds > Self.previousRestartThreshold { replayStart = nil }  // a place the user chose
    if seconds <= Self.previousRestartThreshold { await doFlush() }  // may be past 90% by now
    await player.seek(to: seconds)
    position = seconds
    if seconds <= Self.previousRestartThreshold { await beginReplayIfHeard() }
    // Back to full volume, unless the new place is itself inside a bedtime's last minute.
    applyFade(at: seconds)
    // Saved at once: the recorder only saves every 20 s on its own, and a seek is a choice
    // worth keeping if the app is killed straight after.
    if let recorder {
      do { try await recorder.flush(position: seconds) } catch {
        log.error("save after seek failed: \(error)")
      }
    }
  }

  /// Back at the start of a story heard past 90%: hearing it again is another listen, and the
  /// story counts as started again. Before 90% it stays the same play-through.
  private func beginReplayIfHeard() async {
    guard let episode = current, !itemEnded, let recorder,
      !(await recorder.creditedListeners.isEmpty)
    else { return }
    do {
      self.recorder = try await makeRecorder(episode, listeners)
      creditedThisPlayThrough = []
      replayStart = (place: position, at: clock.now())
    } catch { log.error("starting a replay failed; it is not counted: \(error)") }
  }

  /// Whether `place` can be from the replay that just began: before 90%, or as far as it can have
  /// got by now (the phone may have slept while a speaker played it). Always, without one.
  private func isOfReplay(_ place: Double) -> Bool {
    guard let replayStart, let duration = current?.durationSec, duration > 0,
      place >= Self.finishedFraction * duration
    else { return true }
    let elapsed = max(0, clock.now().timeIntervalSince(replayStart.at))
    let reach = replayStart.place + elapsed * Double(max(1, effectiveRate))
    return place <= reach + Self.previousRestartThreshold
  }

  /// The story ended before the replay could have: that was the end of the first time, which has
  /// its listen.
  private func settleReplayAtEnd() async {
    guard let episode = current, !isOfReplay(episode.durationSec) else { return }
    replayStart = nil
    creditedThisPlayThrough = Set(listeners)
    do {
      recorder = try await makeRecorder(
        episode, listeners, alreadyCredited: creditedThisPlayThrough)
    } catch {
      log.error("putting a replay away failed: \(error)")
      recorder = nil
    }
  }

  /// Who has this listen already when a story starts at `startAt`: the 90% tick credits and saves
  /// the place, so a place saved past it, on the story they were last on, is a listen that is
  /// carried on (the app was closed since). Not from the start: that is a replay.
  private func alreadyCredited(
    _ episode: Episode, startAt: Double, saved: [(id: String, place: Double?)]
  ) async -> Set<String> {
    let mark = Self.finishedFraction * episode.durationSec
    guard episode.durationSec > 0, startAt > Self.previousRestartThreshold else { return [] }
    var credited = Set<String>()
    for (id, place) in saved where (place ?? 0) >= mark {
      if await wasLastOn(episode.id, id) { credited.insert(id) }
    }
    return credited
  }

  // MARK: - Quiet position

  /// `t` is more than the lock screen's tolerance behind where observers extrapolate the story
  /// to be (it stalled, or played slower): they must hear it, or the scrubber runs on ahead.
  private func isBehindAnnouncement(_ t: Double) -> Bool {
    guard isPlaying, let announcedAt else { return false }
    let elapsed = max(0, clock.now().timeIntervalSince(announcedAt))
    let expected = announcedPosition + Double(effectiveRate) * elapsed
    return expected - t > NowPlayingController.seekTolerance
  }

  /// Ticks every second only while they are needed (see `liveTickInterval`).
  private func updateTickInterval() {
    let wanted = livePosition || fadeApplies ? Self.liveTickInterval : Self.quietTickInterval
    if player.tickInterval != wanted { player.tickInterval = wanted }
  }

  // MARK: - Bedtime fade

  /// The bedtime fade may run: the story playing here is the last of a `.stories` run (its count
  /// reached, or the library's last story, where the run ends anyway). Never on a speaker, which
  /// keeps its own volume.
  private var fadeApplies: Bool {
    guard activePlayerKind == .local, isPlaying, !playerLost, !itemEnded, let current,
      case .stories = sleepTimer.mode
    else { return false }
    return sleepTimer.isOnLastStory || nextInOrder(after: current.id) == nil
  }

  /// Sets the volume for the place `t` of the story if the fade applies; otherwise makes sure
  /// nothing is left lowered. Driven by the player's position ticks.
  private func applyFade(at t: Double) {
    guard fadeApplies, let duration = current?.durationSec else {
      restoreVolume()
      return
    }
    let volume = BedtimeFade.volume(position: t, duration: duration, rate: rate)
    if volume < 1 {
      player.volume = volume
      volumeLowered = true
    } else {
      restoreVolume()
    }
  }

  /// Back to full volume, at once: after the fade ended, was cancelled (pause, seek, Previous,
  /// the timer changed) or moved away (another story or player). Does nothing if it wasn't lowered.
  private func restoreVolume() {
    guard volumeLowered else { return }
    volumeLowered = false
    player.volume = 1
  }

  // MARK: - Queue model helpers

  /// The list, while the current story belongs to it (list mode); nil in library mode.
  private var activeList: PlayList? {
    guard let playList, let current, playList.contains(current.id) else { return nil }
    return playList
  }

  /// The story after `id` in the mode's order: in list mode the list's next (nil at its end,
  /// never library order), else the library's. Only for the current story (`activeList`).
  private func nextInOrder(after id: String) -> Episode? {
    guard let index = catalog.index else { return nil }
    if let list = activeList { return list.next(after: id, index: index) }
    return index.nextEpisode(after: id)
  }

  private func previousInOrder(before episode: Episode, index: CatalogIndex) async -> Episode? {
    if let list = activeList {
      return await firstPlayable(list.preceding(episode.id, index: index))
    }
    return index.previousEpisode(before: episode.id)
  }

  /// The first of `candidates` this device can play now: any, but offline only a downloaded one.
  private func firstPlayable(_ candidates: [Episode]) async -> Episode? {
    for candidate in candidates where !(await cannotPlayOffline(candidate)) { return candidate }
    return nil
  }

  /// `episode` is now the current story: `newList` (from `play(list:)`) takes over; a list that
  /// doesn't hold it is over (a story outside it was chosen, or the speaker went to one).
  private func settleList(_ newList: PlayList?, on episode: Episode) {
    if let newList { playList = newList }
    if let playList, !playList.contains(episode.id) { self.playList = nil }
  }

  // MARK: - Helpers

  /// Tells the user about a problem outside the engine's own commands (e.g. a Cast move that
  /// couldn't start), on the same surface as the engine's errors.
  func report(_ message: String) { fail(message) }

  private func fail(_ message: String) {
    lastError = message
    errorCount += 1
  }

  private func makeRecorder(
    _ episode: Episode, _ ids: [String], alreadyCredited: Set<String> = []
  ) async throws -> PlaybackRecorder {
    let recorder = try await PlaybackRecorder(
      episode: episode, listeners: ids, deviceId: deviceId(), store: store, outbox: outbox,
      clock: clock, alreadyCredited: alreadyCredited)
    onPlaceChanged?()  // the recorder saved these listeners' place when it was made
    return recorder
  }

  /// This device is offline and `episode` has no downloaded file, so a local player can't play it.
  private func cannotPlayOffline(_ episode: Episode) async -> Bool {
    guard activePlayerKind == .local, !isOnline() else { return false }
    return await files.localURL(for: episode) == nil
  }

  /// `.local` prefers a downloaded file; `.remote` always streams from the CDN (a receiver
  /// can't open this device's files).
  private func resolveURL(for episode: Episode, kind: PlayerKind) async -> URL? {
    if kind == .local, let local = await files.localURL(for: episode) { return local }
    return await endpoint.current()?.url(for: episode.audioPath)
  }

  /// What a remote receiver shows: the story title, "Collection, season N" and artwork (the
  /// episode's, else its season's, else its collection's) via the content endpoint, plus, for a
  /// remote player, the story's id and the stories after it (`RemoteQueue`).
  private func metadata(
    for episode: Episode, kind: PlayerKind, storyNumber: Int, list: PlayList?
  ) async -> AudioItemMetadata {
    let current = await endpoint.current()
    var meta = Self.itemMetadata(for: episode, index: catalog.index, endpoint: current)
    guard kind == .remote else { return meta }
    // A receiver plays on through the stories after this one by itself (it has no queue of its
    // own), and names each item in its statuses.
    meta.episodeId = episode.id
    if let index = catalog.index, let current {
      meta.upcoming = Array(
        RemoteQueue.items(
          startingAt: episode, index: index, endpoint: current, sleepTimer: sleepTimer.mode,
          storyNumber: storyNumber, list: list
        ).dropFirst())
    }
    return meta
  }

  nonisolated static func itemMetadata(
    for episode: Episode, index: CatalogIndex?, endpoint current: ContentEndpoint?
  ) -> AudioItemMetadata {
    let season = index?.season(episode.seasonId)
    let collection = index?.collection(forEpisode: episode.id)
    var subtitle = collection?.title ?? ""
    if let season {
      subtitle += (subtitle.isEmpty ? "Season " : ", season ") + "\(season.number)"
    }
    let artwork = (episode.artwork ?? season?.artwork ?? collection?.artwork)
      .flatMap { path in current?.url(for: path) }
    return AudioItemMetadata(title: episode.title, subtitle: subtitle, artworkURL: artwork)
  }

  private func savedPosition(_ profileId: String, _ episodeId: String) async -> Double? {
    do {
      return try await store.progress(profileId: profileId, episodeId: episodeId)?.positionSec
    } catch {
      log.error("progress read failed: \(error)")
      return nil
    }
  }

  private func profileState(_ profileId: String) async -> ProfileState? {
    do { return try await store.state(profileId: profileId) } catch {
      log.error("state read failed: \(error)")
      return nil
    }
  }

  private func lastListen(_ profileId: String, _ episodeId: String) async -> Date? {
    do { return try await store.lastListen(profileId: profileId, episodeId: episodeId) } catch {
      log.error("last listen read failed: \(error)")
      return nil
    }
  }

  private static func unique(_ ids: [String]) -> [String] {
    var seen = Set<String>()
    return ids.filter { seen.insert($0).inserted }
  }
}

/// What `PlaybackEngine.beforeStartingPlayback` did with a command that starts playback.
public enum StartAdmission: Sendable, Equatable {
  /// It runs now: nothing was waited for.
  case atOnce
  /// It waited, and runs unless something else came in meanwhile.
  case held
  /// It must not run.
  case dropped
}
