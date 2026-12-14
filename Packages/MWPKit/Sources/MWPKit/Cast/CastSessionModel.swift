import Foundation
import MWPCore
import Observation
import os

/// A player on a remote receiver that can reload its current item under a new URL (the audio
/// key rotated) at the same place.
@MainActor public protocol RemoteAudioPlayer: AudioPlayer {
  /// `upcoming` are the queue items after it.
  func reload(url: URL, artworkURL: URL?, upcoming: [AudioQueueItem])
  /// Takes over the receiver's current item at the reported place and state; `item` says which
  /// queue item that is (the receiver may have gone on to a later one).
  func adopt(_ status: RemoteStatus, item: RemoteItem?)
  /// Whether the receiver's item belongs to the queue this player loaded (not another
  /// sender's of the same stories).
  func owns(_ item: RemoteItem?) -> Bool
  /// The session is suspended: stop reporting positions and statuses (the SDK's view of the
  /// receiver is stale) until the next `load`, `reload` or `adopt`.
  func freeze()
  /// Reads the receiver's state again and follows it (`CastAudioPlayer.resync`).
  func resync()
}

/// What the receiver has loaded when a session resumes. `url` carries the audio key: never
/// log it.
public struct ReceiverMedia: Sendable, Equatable {
  /// The current item's URL (or the locked session's, for a status without media information).
  public var url: URL?
  /// Nil when the receiver reports nothing usable (idle without a reason, unknown).
  public var status: RemoteStatus?
  /// Which queue item is current, when the receiver says.
  public var item: RemoteItem?

  public init(url: URL?, status: RemoteStatus?, item: RemoteItem? = nil) {
    self.url = url
    self.status = status
    self.item = item
  }
}

extension CastAudioPlayer: RemoteAudioPlayer {}
extension CastAudioPlayer: RemoteQueueUpdating {}

/// The Cast session's lifecycle, without the Cast SDK: the app's SDK adapter turns session
/// manager callbacks into `Event`s and this model moves playback between this device and the
/// speaker.
///
/// - Connected (started): the story moves to the speaker at the same place
///   (`PlaybackEngine.switchPlayer`), still playing if it was, and the local audio session is
///   given back. If the handover fails, the Cast session is ended and playback stays here.
/// - Suspended (network trouble, app in the background): the speaker may still be playing and
///   the SDK tries to resume the session. The Cast player is frozen (no polling, statuses
///   ignored) so a stale or empty SDK position can't move the saved place; the engine keeps
///   the last place heard.
/// - Resumed while the story is on the speaker: the speaker has a queue, so by now it may be on a
///   later story. If its current item is this story or a later one of the queue
///   (named by the episode id it carries, else by its URL path; the key may differ), it is
///   adopted at the receiver's place and state: every story it finished meanwhile is credited
///   once (and a story that ended just now ends here too). Otherwise the story is reloaded on
///   the speaker, with its queue, at the engine's place.
/// - Started with nothing loaded here (the app relaunched and the SDK resumed the session): a
///   story the speaker is playing is adopted for the current listeners (`Hooks.listeners`), at
///   the speaker's place and state, rather than leaving the engine empty.
/// - Ended (the SDK's final word): the place is saved, the story comes back to this device
///   paused there, and sync gets a save point. If the speaker was moving on to the next story
///   at that moment, that story is the one that comes back (never loaded on the dying speaker,
///   never playing here): the engine is told the session is ending as soon as `.ending` or
///   `.ended` is sent, ahead of the queued events, and the hand-back is one engine command.
/// - Audio key rotated while casting: the speaker reloads the story under the new key at the
///   same place.
/// - Stop casting (the user asked): the session is ended and the speaker stopped; the SDK's end
///   then brings the story back here paused, as above.
/// - Move to another speaker (the user asked): the Cast SDK holds one session at a time and
///   `startSessionWithDevice:` refuses while one exists ("NO if there is a session currently
///   established"), so its own device dialog can't switch speakers. The model ends the session,
///   stopping the old speaker; once the SDK says it ended (the story is back here, paused at the
///   speaker's place), it starts a session with the new speaker, and the handover to it resumes
///   playing if the story was playing when the move was asked for. A start the SDK refuses is
///   tried once more a moment later (`moveRetryDelay`); if the new speaker still can't be
///   started, or its session fails to start, the story stays here paused and the app says so
///   (`PlaybackEngine.lastError`).
///
/// - Commands that start playback (`PlaybackEngine.beforeStartingPlayback`) are held while the
///   session is settling (`awaitSettled`): connecting, reconnecting after a suspension, ending,
///   being joined again, waiting for the receiver's status, or (just after a launch that has a
///   session to resume) before the SDK has said anything. Which player a command lands on is
///   only right once it has settled; a story started here meanwhile plays over the speaker,
///   which still has the old queue (#101). A hold is short (`commandHold`); then the command
///   goes ahead, except that a session still suspended for a network reason is given up as
///   unreachable first (the story comes back here, with a notice) rather than sent to a
///   speaker that can't be reached.
/// - Lost: the SDK ended a session we did not end, and the end looks like a broken connection
///   (the error is a network error, a timeout or "disconnected", or the session had been
///   suspended; never when the receiver application is gone, which is someone else casting or
///   the speaker told to stop). The story comes back here paused as above, but the speaker was
///   not stopped (the connection is gone) and may still be playing our queue. The chip says so
///   (`notice`) for `lostWindow`. A command that starts playback in that window first joins the
///   speaker again (`Hooks.startSession`, retried while discovery finds it again, within the
///   hold) and takes the session over like a resume: the speaker's own queue is followed
///   (adopted, or reloaded if it isn't ours), never overwritten with the story this device held.
///   If it can't be joined, the command plays here and the notice says the speaker may still
///   be playing. Choosing a speaker, a stop, or the window passing forgets the loss.
/// - A session may be resumed at launch: a time is kept (`CastResumeMarking`) while a session
///   is live or suspended, so a command in the first `launchHold` after a launch waits for the
///   SDK's resume to start, with a marker newer than `resumeWindow` or a saved bedtime/list run
///   waiting.
///
/// Events are handled one at a time, in the order they were sent.
@MainActor @Observable public final class CastSessionModel {
  public enum State: Sendable, Equatable {
    case idle
    case connecting
    case connected(deviceName: String)
    /// The connection dropped for now; the SDK tries to resume it.
    case suspended(deviceName: String)
    case ending
  }

  public enum Event: Sendable, Equatable {
    case starting
    /// A session started, or resumed (after a suspension or an app relaunch). `receiver` is
    /// what the receiver has loaded, when known.
    /// `resumed` is true for a session the SDK resumed (after a suspension or an app relaunch),
    /// false for one the user just started: only a resumed session can have a story of ours on
    /// the speaker to adopt.
    /// `deviceID` is the app's id for the speaker (`Hooks.startSession` takes it), when known.
    case started(
      deviceName: String, receiver: ReceiverMedia? = nil, resumed: Bool = false,
      deviceID: String? = nil)
    case startFailed
    case ending
    case ended
    case suspended
    /// The audio key (or CDN) changed.
    case audioKeyChanged
    /// What the speaker is playing, learned after the session started (a resumed session's
    /// status can arrive after the session does). Adopted if nothing is loaded here.
    case receiverReported(ReceiverMedia)
    /// A resumed session's receiver status didn't come in time.
    case receiverWaitElapsed
    /// The user asked to stop casting.
    case stopRequested
    /// The user asked to move the story to another speaker (`deviceID` is the app's id for it,
    /// `name` what the user saw).
    case moveRequested(deviceID: String, name: String)
    /// A move's refused start is due to be tried again.
    case moveRetryElapsed
    /// Sent just before `.suspended`: why the SDK suspended the session.
    case suspendReported(CastSuspendReason)
    /// Sent just before `.ended` when the SDK ended the session with an error.
    case endReported(CastSessionEndError)
    /// A command that starts playback waited `commandHold` for the session in vain (internal).
    case commandHoldElapsed
    /// The app came to the front (internal, from `noteAppForegrounded`).
    case foregrounded
  }

  /// What the model asks of the app.
  public struct Hooks {
    /// Ends the Cast session (after a failed handover).
    public var endSession: @MainActor () -> Void = {}
    /// Gives the local audio session back (nothing plays on this device while casting).
    public var deactivateLocalAudio: @MainActor () async -> Void = {}
    /// Requests a sync save point (the place was saved when casting stopped).
    public var savePoint: @MainActor () -> Void = {}
    /// Who is listening now (the app's selection), for adopting a story the speaker already
    /// plays when nothing is loaded here.
    public var listeners: @MainActor () -> [String] = { [] }
    /// Ends the Cast session and stops the speaker.
    public var stopCasting: @MainActor () -> Void = {}
    /// Starts a session with the speaker `deviceID`; false if it can't be started.
    public var startSession: @MainActor (_ deviceID: String) -> Bool = { _ in false }

    public init() {}
  }

  public private(set) var state: State = .idle
  /// The receiver's name while connected.
  public var deviceName: String? {
    if case .connected(let name) = state { return name }
    return nil
  }
  /// The line Now Playing shows under the title while a Cast session exists.
  public var statusLine: String? {
    if rejoining, let name = speaker?.name, deviceName == nil { return "Reconnecting to \(name)…" }
    switch state {
    case .connected(let name):
      let failed =
        engine.lastError == PlaybackEngine.castPlayFailedMessage
        || engine.lastError == PlaybackEngine.castNeedsInternetMessage
      return failed ? "Connected to \(name)" : "Playing on \(name)"
    case .suspended(let name): return "Reconnecting to \(name)…"
    case .idle, .connecting, .ending: return nil
    }
  }

  /// What Now Playing says while there is no session but the speaker may still be playing our
  /// queue (the session was lost, `Event.ended` not asked for). Nil otherwise.
  public private(set) var notice: String?
  /// A command that starts playback is waiting for the session (Now Playing shows progress).
  public private(set) var isHoldingCommand = false
  /// The speaker that was lost is being joined again: the SDK adapter treats the session that
  /// starts next like a resumed one.
  public private(set) var isRejoining = false

  @ObservationIgnored public var hooks = Hooks()
  @ObservationIgnored private let engine: PlaybackEngine
  @ObservationIgnored private let castPlayer: any RemoteAudioPlayer
  @ObservationIgnored private let endpoint: any ContentEndpointProvider
  @ObservationIgnored private let catalog: CatalogStore
  @ObservationIgnored private var tail: Task<Void, Never>?
  /// How long a resumed session waits for the receiver's first status before reloading.
  @ObservationIgnored private let receiverWait: Duration
  /// The session was resumed, so a story of ours may already be on the speaker.
  @ObservationIgnored private var resumedSession = false
  /// A resumed session whose receiver status hasn't arrived: nothing is reloaded or adopted
  /// until it does (the engine's place may be stale) or `receiverWait` passes.
  @ObservationIgnored private var awaitingReceiver = false
  @ObservationIgnored private var receiverWaitTask: Task<Void, Never>?
  /// The speaker the user is moving the story to, and whether it was playing when they asked:
  /// started once the current session has ended. `retried`: its start was refused once.
  @ObservationIgnored private var pendingMove:
    (deviceID: String, name: String, playing: Bool, retried: Bool)?
  /// How long after a refused start a move tries again.
  @ObservationIgnored private let moveRetryDelay: Duration
  @ObservationIgnored private var moveRetryTask: Task<Void, Never>?
  /// How long a command that starts playback waits for the session to settle.
  @ObservationIgnored private let commandHold: Duration
  /// The speaker of the current (or last) session: name and the app's id for it, if known.
  @ObservationIgnored private var speaker: (name: String, id: String?)?
  /// The app asked for the session to end through the user (`stopRequested`, a move): its end is
  /// not a loss. (A failed handover ends the session with the story already back here, so it
  /// is not a loss either, without this.)
  @ObservationIgnored private var endAskedFor = false
  /// The session ended without our asking while the story was on the speaker: the speaker may
  /// still be playing our queue.
  @ObservationIgnored private var lostSpeaker: (name: String, id: String?)?
  @ObservationIgnored private var lostExpiry: Task<Void, Never>?
  @ObservationIgnored private let lostWindow: Duration
  /// A session with `lostSpeaker` was asked for, and has neither started nor failed.
  private var rejoining: Bool {
    get { isRejoining }
    set { isRejoining = newValue }
  }
  @ObservationIgnored private let rejoinRetry: Duration
  /// The session was suspended since it started (or its resume began): its end is a loss
  /// unless the receiver is gone.
  @ObservationIgnored private var suspendedSinceStart = false
  @ObservationIgnored private var lastSuspendReason: CastSuspendReason?
  /// The app is in the background since this time (a session was live), or came back at
  /// `wokeAt` after `duration`: a loss found out after a long time away is not acted on.
  @ObservationIgnored private var backgroundedAt: Date?
  @ObservationIgnored private var lastAway: (duration: TimeInterval, wokeAt: Date)?
  @ObservationIgnored private let awayLimit: Duration
  /// A loss is found out when the app wakes, shortly after: this long counts as the same wake.
  private static let wakeWindow: TimeInterval = 60
  /// The session was given up on after the hold while the SDK still keeps it suspended: the
  /// state stays `.suspended` (Stop is still there), but commands are no longer held for it.
  @ObservationIgnored private var suspendGivenUp = false
  /// `PlaybackEngine.holdEpoch` when the speaker was asked to be joined again: a pause since
  /// then is applied once the session has taken over.
  @ObservationIgnored private var rejoinEpoch: Int?
  @ObservationIgnored private var lastEndError: CastSessionEndError?
  @ObservationIgnored private var holdWaiters: [Int: HoldWaiter] = [:]
  @ObservationIgnored private var nextTicket = 0
  /// Bumped when a command gives up waiting: every command waiting then goes ahead.
  @ObservationIgnored private var giveUpEpoch = 0
  @ObservationIgnored private var holding = 0
  @ObservationIgnored private let resumeMarker: (any CastResumeMarking)?
  @ObservationIgnored private let resumeWindow: Duration
  @ObservationIgnored private let now: @MainActor () -> Date
  /// A launch with a session to resume: commands wait for the SDK's first word, up to
  /// `launchHold`.
  @ObservationIgnored private var launchWaiting = false
  @ObservationIgnored private var launchTask: Task<Void, Never>?
  @ObservationIgnored private let log = Logger(subsystem: "MWPKit", category: "cast")

  public init(
    engine: PlaybackEngine, castPlayer: any RemoteAudioPlayer,
    endpoint: any ContentEndpointProvider,
    catalog: CatalogStore, receiverWait: Duration = .seconds(3),
    moveRetryDelay: Duration = .milliseconds(250), commandHold: Duration = .seconds(8),
    rejoinRetry: Duration = .milliseconds(500), lostWindow: Duration = .seconds(300),
    launchHold: Duration = .seconds(5), resumeMarker: (any CastResumeMarking)? = nil,
    resumeWindow: Duration = .seconds(1800), awayLimit: Duration = .seconds(600),
    now: @escaping @MainActor () -> Date = { Date() }
  ) {
    self.awayLimit = awayLimit
    self.commandHold = commandHold
    self.rejoinRetry = rejoinRetry
    self.lostWindow = lostWindow
    self.resumeMarker = resumeMarker
    self.resumeWindow = resumeWindow
    self.now = now
    self.receiverWait = receiverWait
    self.moveRetryDelay = moveRetryDelay
    self.engine = engine
    self.castPlayer = castPlayer
    self.endpoint = endpoint
    self.catalog = catalog
    engine.beforeStartingPlayback = { [weak self] in await self?.awaitSettled() ?? false }
    // A session the SDK may resume at this launch: it says nothing until it has found the
    // speaker again, and a story started meanwhile would play here (and drop a saved run).
    let marked = resumeMarker?.load().map {
      now().timeIntervalSince($0) < Double(resumeWindow.components.seconds)
    }
    if marked == true || engine.sleepTimer.pendingRun != nil {
      launchWaiting = true
      launchTask = Task { [weak self] in
        try? await Task.sleep(for: launchHold)
        guard !Task.isCancelled else { return }
        self?.launchSettled()
      }
    }
  }

  private func launchSettled() {
    launchWaiting = false
    launchTask?.cancel()
    launchTask = nil
    wakeHeldCommands()
  }

  /// The app went to the background: if a session is live, the time it may be resumed from is
  /// now (the app may be killed there).
  public func noteAppBackgrounded() {
    switch state {
    case .connected, .suspended:
      resumeMarker?.save(now())
      backgroundedAt = now()
    case .idle, .connecting, .ending: break
    }
  }

  /// The app is in front again. A session loss the SDK reports in the next minute is the same
  /// wake: how long the app was away counts for it.
  public func noteAppForegrounded() {
    // Whatever the receiver did while the app was away, the phone shows what it does now (#149).
    send(.foregrounded)
    guard let since = backgroundedAt else { return }
    lastAway = (now().timeIntervalSince(since), now())
    backgroundedAt = nil
  }

  /// How long the app has been away, as far as a loss detected now is concerned.
  private var timeAway: TimeInterval {
    if let since = backgroundedAt { return now().timeIntervalSince(since) }
    if let away = lastAway, now().timeIntervalSince(away.wokeAt) < Self.wakeWindow {
      return away.duration
    }
    return 0
  }

  /// Queues `event` behind the ones already sent. The returned task finishes once it's handled.
  @discardableResult public func send(_ event: Event) -> Task<Void, Never> {
    switch event {
    case .ending, .ended:
      // At once, not when this event's turn comes: a story ending on the speaker right now is
      // already queued in the engine and must not load the next one there.
      engine.noteRemoteSessionEnding()
    default: break
    }
    let previous = tail
    let task = Task { @MainActor in
      await previous?.value
      await self.handle(event)
      self.wakeHeldCommands()
    }
    tail = task
    return task
  }

  private func handle(_ event: Event) async {
    switch event {
    case .starting, .started, .startFailed, .ending, .ended, .suspended:
      launchSettled()  // the SDK has spoken: the state below takes over from the launch wait
    default: break
    }
    switch event {
    case .starting:
      starting()
    case .started(let name, let receiver, let resumed, let deviceID):
      await connected(name, receiver: receiver, resumed: resumed, deviceID: deviceID)
    case .startFailed:
      stopWaitingForReceiver()
      if rejoining, let name = speaker?.name { noteUnreachable(name) }
      rejoining = false
      if pendingMove != nil { moveFailed() }
      // A resume that failed leaves the story on a speaker that can't be reached: the same as
      // the session being lost, if the session had been suspended.
      let lost = engine.activePlayerKind == .remote && suspendedSinceStart
      await moveBackHere()
      if lost { noteLost() }
      resumeMarker?.save(nil)
      suspendGivenUp = false
      state = .idle
    case .ending:
      if state != .idle { state = .ending }
    case .ended:
      stopWaitingForReceiver()
      resumedSession = false
      let lost =
        engine.activePlayerKind == .remote && !endAskedFor && endLooksLikeALoss()
      logEnd(lost: lost)
      await moveBackHere()
      if lost { noteLost() }
      endAskedFor = false
      suspendGivenUp = false
      lastEndError = nil
      suspendedSinceStart = false
      resumeMarker?.save(nil)  // the SDK has let go of it: nothing to resume at a relaunch
      state = .idle
      // The SDK has let the old session go (it refuses a new one before), so the move can go on.
      startMove()
    case .suspendReported(let reason):
      lastSuspendReason = reason
    case .endReported(let error):
      lastEndError = error
    case .suspended:
      stopWaitingForReceiver()
      suspendedSinceStart = true
      resumeMarker?.save(now())
      if case .connected(let name) = state {
        state = .suspended(deviceName: name)
        if engine.activePlayerKind == .remote { castPlayer.freeze() }
      }
    case .audioKeyChanged:
      await reloadOnSpeaker()
    case .receiverReported(let media):
      guard case .connected = state, engine.activePlayerKind == .remote else { return }
      if awaitingReceiver {
        stopWaitingForReceiver()
        await resumeOnSpeaker(media)
        await pauseIfAskedWhileRejoining()
      } else if resumedSession {
        await adoptSpeakersStory(media)
      }
    case .receiverWaitElapsed:
      guard awaitingReceiver else { return }
      stopWaitingForReceiver()
      await reloadOnSpeaker()
      await pauseIfAskedWhileRejoining()
    case .stopRequested:
      forgetMove()
      clearLoss()
      resumeMarker?.save(nil)
      switch state {
      case .connected, .suspended:
        endAskedFor = true
        hooks.stopCasting()
      case .idle, .connecting, .ending: break
      }
    case .moveRequested(let deviceID, let name):
      guard case .connected = state else { return }
      forgetMove()
      pendingMove = (deviceID, name, engine.isPlaying, false)
      resumeMarker?.save(nil)
      endAskedFor = true
      hooks.stopCasting()
    case .moveRetryElapsed:
      // Only while the move is still wanted and no session has come up meanwhile.
      guard pendingMove?.retried == true, state == .idle else { return }
      startMove()
    case .commandHoldElapsed:
      await commandGaveUp()
    case .foregrounded:
      // A reconnecting session says nothing yet (its resume adopts the receiver, as does the
      // wait for its status); with no session nothing is on a speaker.
      guard case .connected = state, engine.activePlayerKind == .remote, !awaitingReceiver else {
        return
      }
      castPlayer.resync()
    }
  }

  /// Starts the session for the pending move. The SDK may still refuse just after the old
  /// session ended: one retry after `moveRetryDelay`, then the move is given up.
  private func startMove() {
    guard let move = pendingMove, !hooks.startSession(move.deviceID) else { return }
    guard move.retried else {
      pendingMove?.retried = true
      moveRetryTask = Task { [weak self, moveRetryDelay] in
        try? await Task.sleep(for: moveRetryDelay)
        guard !Task.isCancelled else { return }
        self?.send(.moveRetryElapsed)
      }
      return
    }
    moveFailed()
  }

  /// The new speaker couldn't be started: the story stays here, paused, and the user is told.
  private func moveFailed() {
    guard let move = pendingMove else { return }
    log.error("couldn't start a session with the speaker moved to; the story stays here")
    forgetMove()
    engine.report(Self.moveFailedMessage(move.name))
  }

  private func forgetMove() {
    pendingMove = nil
    moveRetryTask?.cancel()
    moveRetryTask = nil
  }

  static func moveFailedMessage(_ name: String) -> String {
    "Couldn't start \(name); the story is paused here."
  }

  /// The SDK is about to start or resume a session. A resume of the one we have (the story is on
  /// the speaker) is a reconnect, not a new start: the chip says "Reconnecting", not "Cast".
  private func starting() {
    if engine.activePlayerKind == .remote {
      switch state {
      case .connected(let name):
        state = .suspended(deviceName: name)  // the SDK found the connection dead
        suspendedSinceStart = true
        castPlayer.freeze()
        return
      case .suspended: return
      case .idle, .connecting, .ending: break
      }
    }
    // A session someone chose (or the SDK resumed) is not the one we lost: forget that one, so
    // a later command can't join a speaker the user has moved away from.
    if !rejoining { clearLoss() }
    suspendGivenUp = false
    notice = nil
    state = .connecting
  }

  private func connected(
    _ name: String, receiver: ReceiverMedia?, resumed: Bool, deviceID: String?
  ) async {
    speaker = (name, deviceID)
    let rejoined = rejoining
    clearLoss()
    rejoining = false
    suspendedSinceStart = false
    suspendGivenUp = false
    lastSuspendReason = nil
    resumeMarker?.save(now())
    resumedSession = resumed || rejoined
    // Whatever session this is, a move asked for earlier is settled by it.
    let move = pendingMove
    forgetMove()
    // Resumed after a suspension: the story is still meant to be on the speaker.
    if engine.activePlayerKind == .remote {
      state = .connected(deviceName: name)
      await resumeOnSpeaker(receiver)
      return
    }
    state = .connecting
    if rejoined, engine.isLoaded {
      // The speaker we lost, joined again: it has gone on with its own queue while the story
      // here stood still, so this is a resume. Nothing is loaded; what the speaker is on is
      // followed (or reloaded if the queue isn't ours), as after a suspension.
      await engine.reattachRemote(castPlayer)
      state = .connected(deviceName: name)
      await hooks.deactivateLocalAudio()
      await resumeOnSpeaker(receiver)
      await pauseIfAskedWhileRejoining()
      return
    }
    if await engine.switchPlayer(to: castPlayer, kind: .remote) {
      state = .connected(deviceName: name)
      await hooks.deactivateLocalAudio()
      // A session the user just started has nothing of ours on the speaker; a resumed one may.
      if resumed { await adoptSpeakersStory(receiver) }
      // The story came back here paused when the old speaker's session ended: it plays on.
      if move?.playing == true, !resumed { await engine.resumeAfterHandover() }
      return
    }
    log.error("handover to the speaker failed; ending the Cast session")
    // A failed load leaves the (unloaded) speaker active: come back to this device.
    if engine.activePlayerKind == .remote {
      await engine.switchPlayer(to: engine.localPlayer, kind: .local)
    }
    state = .idle
    hooks.endSession()
  }

  // MARK: Commands while the session settles

  private struct HoldWaiter {
    var continuation: CheckedContinuation<Void, Never>
    var timeout: Task<Void, Never>
  }

  /// Whether the session is between states: a command that starts playback now would pick its
  /// player on stale information.
  private var isSettling: Bool {
    if rejoining || awaitingReceiver || launchWaiting { return true }
    switch state {
    case .suspended: return !suspendGivenUp
    case .connecting, .ending: return true
    case .connected, .idle: return false
    }
  }

  /// The loss can be acted on: no session, and a speaker to join again.
  private var canRejoin: Bool { lostSpeaker != nil && state == .idle && !rejoining }

  /// Holds a command that starts playback (`PlaybackEngine.beforeStartingPlayback`) until the
  /// session has settled, for at most `commandHold`. A session that was lost is joined again
  /// first (retried while the speaker isn't found), so the command lands on the speaker that
  /// still has the old queue. Returns whether it waited.
  private func awaitSettled() async -> Bool {
    guard isSettling || lostSpeaker != nil else { return false }
    holding += 1
    isHoldingCommand = true
    defer {
      holding -= 1
      isHoldingCommand = holding > 0
    }
    let ticket = nextTicket
    nextTicket += 1
    let epoch = giveUpEpoch
    let clock = ContinuousClock()
    let deadline = clock.now + commandHold
    while giveUpEpoch == epoch {
      var retryAt: Duration?
      if canRejoin, let lost = lostSpeaker {
        if let id = lost.id, hooks.startSession(id) {
          lostSpeaker = nil
          rejoining = true
          rejoinEpoch = engine.holdEpoch
        } else if lost.id != nil {
          retryAt = rejoinRetry  // not found (yet): discovery may find it again
        } else {
          lostSpeaker = nil  // no id to join it by
          noteUnreachable(lost.name)
        }
      }
      guard isSettling || retryAt != nil else { break }
      let remaining = deadline - clock.now
      guard remaining > .zero else {
        // In vain: this command and every other one waiting go ahead.
        log.error("a command gave up waiting for the Cast session")
        giveUpEpoch += 1
        await send(.commandHoldElapsed).value
        wakeHeldCommands()
        return true
      }
      await waitForChange(ticket: ticket, upTo: min(remaining, retryAt ?? remaining))
    }
    return true
  }

  private func waitForChange(ticket: Int, upTo hold: Duration) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let timeout = Task { [weak self] in
        try? await Task.sleep(for: hold)
        guard !Task.isCancelled else { return }
        self?.wakeHeldCommand(ticket)
      }
      holdWaiters[ticket] = HoldWaiter(continuation: continuation, timeout: timeout)
    }
  }

  private func wakeHeldCommand(_ ticket: Int) {
    guard let waiter = holdWaiters.removeValue(forKey: ticket) else { return }
    waiter.timeout.cancel()
    waiter.continuation.resume()
  }

  /// After every event, and when a command gives up: held commands look at the session again,
  /// oldest first.
  private func wakeHeldCommands() {
    for ticket in holdWaiters.keys.sorted() { wakeHeldCommand(ticket) }
  }

  /// A command waited `commandHold` and the session has not settled.
  private func commandGaveUp() async {
    if rejoining {
      rejoining = false
      if let name = speaker?.name { noteUnreachable(name) }
    } else if let lost = lostSpeaker {
      lostSpeaker = nil
      noteUnreachable(lost.name)
    } else if case .suspended(let name) = state, engine.activePlayerKind == .remote,
      lastSuspendReason?.isNetwork == true
    {
      // Suspended for a network reason and still not back: the speaker can't be reached from
      // here. Playing on regardless would send the story to a player whose connection is
      // dead, so it comes back here (paused, as at the end of a session) and this command
      // plays here. The SDK still keeps the session suspended, so the state stays: Stop
      // casting is still there, a resume takes the story to the speaker again, and its end
      // is handled like any other (the story is already here).
      log.error("session still suspended after the hold: treating the speaker as unreachable")
      await moveBackHere()
      suspendGivenUp = true
      noteUnreachable(name)
    }
  }

  /// A Pause came in while the speaker was being joined again: the session has taken over what
  /// the speaker is playing, which may be playing, so it is paused now. (Waits while the
  /// receiver's status is still to come.)
  private func pauseIfAskedWhileRejoining() async {
    guard let epoch = rejoinEpoch, !awaitingReceiver else { return }
    rejoinEpoch = nil
    if engine.holdEpoch != epoch { await engine.pause() }
  }

  /// Whether the end of a session we did not ask for is the connection breaking (the speaker
  /// may still be playing our queue) and not the speaker being let go: never when the receiver
  /// application is gone (someone else cast, or it was told to stop).
  private func endLooksLikeALoss() -> Bool {
    // Found out after a long time away (a night's lock): the speaker has very likely finished
    // or been reset since, and joining it again would cast to a room nobody asked for.
    if timeAway > Double(awayLimit.components.seconds) { return false }
    if let error = lastEndError, error.isCastError {
      if error.receiverIsGone { return false }
      if error.isNetwork { return true }
    }
    return suspendedSinceStart
  }

  /// Which path the session took, for telling them apart on a device (codes and reasons only).
  private func logEnd(lost: Bool) {
    let code = lastEndError.map { String($0.code) } ?? "none"
    let castDomain = lastEndError?.isCastError ?? false
    let reason = lastSuspendReason.map { String(describing: $0) } ?? "none"
    log.error(
      "session ended: error code \(code, privacy: .public) cast domain \(castDomain, privacy: .public), suspended before \(self.suspendedSinceStart, privacy: .public), last suspend reason \(reason, privacy: .public), story on speaker \(self.engine.activePlayerKind == .remote, privacy: .public), asked for \(self.endAskedFor, privacy: .public), lost \(lost, privacy: .public)"
    )
  }

  /// The story was on the speaker and the session broke without our asking: the speaker is out
  /// of reach and may still be playing our queue. Remembered for `lostWindow`.
  private func noteLost() {
    guard let speaker else { return }
    lostSpeaker = speaker
    notice = "Lost connection to \(speaker.name)."
    expireLossLater()
  }

  private func noteUnreachable(_ name: String) {
    notice = "Couldn\u{2019}t reach \(name). It may still be playing."
    expireLossLater()
  }

  private func expireLossLater() {
    lostExpiry?.cancel()
    lostExpiry = Task { [weak self, lostWindow] in
      try? await Task.sleep(for: lostWindow)
      guard !Task.isCancelled else { return }
      self?.clearLoss()
    }
  }

  /// Forgets a loss: the speaker is not joined again and the notice goes.
  private func clearLoss() {
    lostSpeaker = nil
    notice = nil
    lostExpiry?.cancel()
    lostExpiry = nil
  }

  /// Saves the place, then loads the story here paused at it.
  private func moveBackHere() async {
    guard engine.activePlayerKind == .remote else { return }
    // The session is already over, so nothing reaches the speaker. One engine command pauses,
    // saves the last place the speaker reported (frozen since a suspension, if any; the Cast
    // player never falls back to 0 on its own) and loads the story here, so a story that ended
    // meanwhile can't start the next one in between. The engine's local player is used: rebuilt
    // there if the media services were reset meanwhile.
    await engine.returnToLocalPlayer()
    hooks.savePoint()
  }

  /// Relaunch: the engine has nothing loaded but the speaker may be playing one of our stories.
  /// Adopts it for the current listeners at the speaker's place and state. Nothing else: with
  /// nobody selected nothing may play or be recorded, and a speaker that is buffering, ended or
  /// failed gives no place to adopt.
  private func adoptSpeakersStory(_ receiver: ReceiverMedia?) async {
    guard engine.current == nil, let receiver, let status = receiver.status,
      let episode = episode(for: receiver)
    else { return }
    let place: (position: Double, playing: Bool)
    switch status {
    case .playing(let position): place = (position, true)
    case .paused(let position): place = (position, false)
    case .buffering, .itemFinished, .ended, .failed: return
    }
    let listeners = hooks.listeners()
    guard !listeners.isEmpty else { return }
    await engine.adoptRemote(
      episodeId: episode.id, listeners: listeners, position: place.position,
      playing: place.playing, queueNonce: receiver.item?.nonce)
  }

  private func stopWaitingForReceiver() {
    awaitingReceiver = false
    receiverWaitTask?.cancel()
    receiverWaitTask = nil
  }

  /// Adopts the receiver's item when it is the current story or a later one of its queue, else
  /// reloads the current story there. With no receiver status yet it waits for one (the app
  /// adopts or reloads when it comes, or after `receiverWait`): the engine's place is stale.
  private func resumeOnSpeaker(_ receiver: ReceiverMedia?) async {
    guard engine.isLoaded, let current = engine.current else { return }
    guard receiver?.status != nil else {
      awaitingReceiver = true
      receiverWaitTask?.cancel()
      receiverWaitTask = Task { [weak self, receiverWait] in
        try? await Task.sleep(for: receiverWait)
        guard !Task.isCancelled else { return }
        self?.send(.receiverWaitElapsed)
      }
      return
    }
    // The speaker played the last story of a `.stories` run out and stopped, with nothing to say
    // which item that was: the run is over. Reloading the story held here would start it again.
    if case .stories = engine.sleepTimer.mode, let status = receiver?.status,
      status == .ended || status == .itemFinished,
      receiver?.item == nil || castPlayer.owns(receiver?.item)
    {
      engine.sleepTimer.runFinished()
      return
    }
    // Only our own queue is followed: another sender's of the same stories (same nonce check)
    // isn't ours, and gets this story reloaded over it.
    if let receiver, let status = receiver.status, castPlayer.owns(receiver.item),
      let target = episode(for: receiver), let index = catalog.index,
      RemoteQueue.episodes(startingAt: current, index: index, list: engine.playList).contains(
        where: { $0.id == target.id })
    {
      castPlayer.adopt(
        status, item: RemoteItem(episodeId: target.id, itemId: receiver.item?.itemId))
      // The status taken may be the SDK's from before the session dropped; the receiver has
      // gone on since.
      castPlayer.resync()
      return
    }
    await reloadOnSpeaker()
  }

  /// The catalog story a receiver item is: by the episode id it carries, else by its URL path
  /// (the key may differ).
  private func episode(for receiver: ReceiverMedia) -> Episode? {
    guard let index = catalog.index else { return nil }
    if let id = receiver.item?.episodeId, let episode = index.episode(id) { return episode }
    guard let url = receiver.url else { return nil }
    return index.collections
      .flatMap { index.seasons(inCollection: $0.id) }
      .flatMap { index.episodes(inSeason: $0.id) }
      .first { Self.isSameStory(url, audioPath: $0.audioPath) }
  }

  /// Same file on the CDN, whatever the key (the query is ignored).
  static func isSameStory(_ url: URL, audioPath: String) -> Bool {
    let path = url.path
    let wanted = audioPath.hasPrefix("/") ? audioPath : "/" + audioPath
    return path == wanted || path.hasSuffix(wanted)
  }

  /// Reloads the current story on the speaker under the current key at the same place.
  private func reloadOnSpeaker() async {
    guard engine.activePlayerKind == .remote else { return }
    // The speaker may have moved on and told the engine, which hasn't acted on it yet: let it
    // catch up, so the story reloaded is the one the speaker is really on.
    await engine.flush()
    guard engine.activePlayerKind == .remote, engine.isLoaded, let episode = engine.current,
      let current = await endpoint.current(),
      // Still the same story on the speaker after the await.
      engine.activePlayerKind == .remote, engine.current?.id == episode.id, engine.isLoaded,
      let index = catalog.index
    else { return }
    // The story and the stories after it, all under the new key.
    let items = RemoteQueue.items(
      startingAt: episode, index: index, endpoint: current, sleepTimer: engine.sleepTimer.mode,
      storyNumber: engine.sleepTimer.storiesStarted, list: engine.playList)
    castPlayer.reload(
      url: items[0].url, artworkURL: items[0].artworkURL, upcoming: Array(items.dropFirst()))
    engine.noteRemoteQueueSent()
  }
}
