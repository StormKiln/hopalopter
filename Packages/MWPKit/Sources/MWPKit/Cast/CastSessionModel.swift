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
  /// The receiver application runs with nothing loaded (idle, no media at all): ending the
  /// session then stops nothing that plays.
  public var hasNoMedia: Bool
  /// The receiver's queue has an item after (or loading after) the current one: an idle
  /// "finished" status then is a step in a queue that goes on, not a receiver that is done.
  public var queueContinues: Bool

  public init(
    url: URL?, status: RemoteStatus?, item: RemoteItem? = nil, hasNoMedia: Bool = false,
    queueContinues: Bool = false
  ) {
    self.url = url
    self.status = status
    self.item = item
    self.hasNoMedia = hasNoMedia
    self.queueContinues = queueContinues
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
///   later story. If its current item is this story or a later one of the queue we loaded
///   (it carries our queue's nonce; named by the episode id it carries, else by its URL path;
///   the key may differ), it is adopted at the receiver's place and state: every story it
///   finished meanwhile is credited once (and a story that ended just now ends here too), and the
///   receiver is asked for its status again (`CastAudioPlayer.resync`), since the one adopted may
///   be the SDK's from before the connection dropped. Nothing is ever loaded over what the speaker
///   has. If it is not our queue (another sender's, or nothing, or no status within
///   `receiverWait`), the story comes back to this device paused and `notice` says so (#149). The
///   speaker is never touched: it is not told to pause, nothing is loaded on it, and the session
///   is not ended, because the SDK stops the receiver when the last sender ends its session
///   (`GCKSessionManager.h`), whatever plays there. The session stays connected (`isDetached`,
///   "Connected to ..."): the SDK has `suspendSessionWithReason:`, but it auto-resumes suspended
///   sessions and refuses `startSessionWithDevice:` while one exists, which would bring the same
///   re-adoption back with no button to leave it. While detached the speaker's volume is gone
///   (`Hooks.speakerLeft`), Move is not offered (`canMoveStory`: it stops the old speaker), an SDK
///   resume of the session leaves the phone alone, Stop leaves it without asking the receiver to
///   stop (`Hooks.disconnect`), and `reconnectOffer` lets the user ask the app to follow it again. Only a receiver with nothing loaded at all (or one
///   that finished) has its session ended: nothing plays there.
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
///   being joined again, waiting for the receiver's status, being checked after a wake, or (just
///   after a launch that has a session to resume) before the SDK has said anything. Which player
///   a command lands on is only right once it has settled; a story started here meanwhile plays
///   over the speaker, which still has the old queue (#101). A hold is short (`commandHold`).
/// - Nothing starts on this device by itself because a speaker couldn't be reached (#149). A held
///   command runs if the session settled on the speaker. Otherwise, with the app in front, it
///   asks (`question`): Reconnect, or Play on this phone; the command then runs where the user
///   said, or not at all. With the phone locked nobody can answer, so it is dropped, and the
///   notice and the same choice (`reconnectOffer`, `canPlayHere`) wait for the next wake. In
///   CarPlay the tap itself is the answer: the car plays. Once the app has said that the
///   speaker stopped or plays something else, the story is known to be here and Play plays here.
/// - A wake (`noteAppForegrounded`) checks a connected session: the receiver has to answer a status
///   request (`Hooks.receiverAnswers`), else the connection is dead whatever the SDK says and the
///   SDK is asked to reconnect it (`Hooks.reconnectSession`). A session that stays suspended for
///   `reconnectWait` with the app in front is given up: the story comes back here paused, with
///   the notice and the choice. The SDK keeps trying, and if it gets the session back the
///   speaker is followed (`followOnResume`).
/// - Lost: the SDK ended a session we did not end, and the end looks like a broken connection
///   (the error is a network error, a timeout or "disconnected", or the session had been
///   suspended; never when the receiver application is gone, which is someone else casting or
///   the speaker told to stop, and then `notice` says the speaker stopped). However long the app
///   was away. The story comes back here paused as above, but the speaker was not stopped (the
///   connection is gone) and may still be playing our queue. Starting a session launches the
///   receiver application when something else (YouTube, Spotify) runs on the speaker now
///   (`GCKLaunchOptions.relaunchIfRunning` only protects our own application), so the app joins
///   a lost speaker again without asking (at the wake, or for a command) only when what runs there
///   looks like ours (`wakeVerdict`): discovery has seen the speaker since the wake, it is busy,
///   and its status text is the one recorded while our session was connected
///   (`recordSpeakerStatusText`) or names a story of our queue (the speaker goes on through it
///   while the phone is locked). Then it is joined without loading anything
///   (`Hooks.startSession`; the SDK joins our receiver application) and its queue is followed as
///   after a resume. Idle means nothing of ours runs there: the loss is forgotten ("X
///   stopped."). When the status can't be read the story is here, paused, and the user chooses.
///   Reconnect is their word that the speaker may be taken over (the UI says it replaces what
///   plays there): when that join finds nothing playing the story is handed over and loaded
///   there; another sender's media is still left alone. Choosing a speaker, a stop, or the window
///   passing (counted while the app is in front) forgets the loss. A session the app asked for on
///   its own is a join until the SDK says it started or failed, however long that takes: it
///   never loads the story on the speaker (but for the join the user asked for), and a Stop
///   casting or Play on this phone while it is joined ends the session as soon as it starts
///   (leaving it without stopping when it isn't ours).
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
    /// The user (or the app) is starting a session.
    case starting
    /// The SDK is resuming a session it had: after a suspension or an app relaunch.
    case resuming(deviceName: String, deviceID: String?)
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
    /// The app came to the front (from `noteAppForegrounded`, however long it was away). With a
    /// speaker session connected the receiver's state is read again; a lost speaker is joined
    /// again; a reconnecting session is left to the SDK's resume.
    case foregrounded
    /// Joining a lost speaker again (when the app came to the front) did not settle in
    /// `commandHold` (internal).
    case rejoinGaveUp
    /// The user tapped "Reconnect" (`reconnectOffer`): follow the speaker again, which is
    /// consent to join it.
    case reconnectRequested
    /// The user chose this device (`answer(.playHere)`): the speaker is let go. `resume`: the story
    /// loaded here plays now (no command is waiting to).
    case playHereRequested(resume: Bool)
    /// The receiver answered a status request without a status: likely nothing is loaded.
    case receiverHadNoStatus
    /// A wake's check of the connected receiver is done (internal; `check` tells an old one).
    case receiverChecked(check: Int, answered: Bool)
    /// The session stayed suspended for `reconnectWait` with the app in front (internal).
    case reconnectWaitElapsed
  }

  /// What a command that starts playback asks when the speaker couldn't be followed.
  public struct Question: Sendable, Equatable, Identifiable {
    /// Tells a question from the next one with the same words.
    public var id: Int
    /// What happened (the notice).
    public var text: String
    /// The speaker Reconnect is for; nil when there is nothing to reconnect to.
    public var reconnectTo: String?
    /// Reconnecting replaces whatever plays on the speaker.
    public var reconnectReplaces: Bool
  }

  public enum Answer: Sendable, Equatable { case reconnect, playHere, cancel }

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
    /// Leaves the Cast session without asking the receiver to stop (the user's Stop casting while
    /// the session's media is not ours: `endSessionAndStopCasting:NO`). The SDK still stops the
    /// receiver when this phone is its only sender.
    public var disconnect: @MainActor () -> Void = {}
    /// The model left a speaker's session connected but is no longer casting to it (its media
    /// isn't ours): the speaker's volume control is gone.
    public var speakerLeft: @MainActor () -> Void = {}
    /// The verdict on the lost speaker is settled (or given up): the scan `rescanSpeakers` asked
    /// for can go back to what it was.
    public var rescanFinished: @MainActor () -> Void = {}
    /// Has discovery look for the speakers again (the app came to the front with a speaker
    /// lost), so `speakerSighting` is current.
    public var rescanSpeakers: @MainActor () -> Void = {}
    /// What discovery last saw of the speaker `deviceID`; nil when it hasn't.
    public var speakerSighting: @MainActor (_ deviceID: String) -> SpeakerSighting? = { _ in nil }
    /// Asks the receiver for its status again, and treats what it reports next as the
    /// session's first (a joined or resumed session's status may be on the way).
    public var refreshReceiver: @MainActor () -> Void = {}
    /// What the receiver has loaded now, as far as the SDK knows.
    public var receiverMedia: @MainActor () -> ReceiverMedia? = { nil }
    /// Asks the connected receiver for its status; false if it doesn't answer in time.
    public var receiverAnswers: @MainActor () async -> Bool = { true }
    /// The story is about to play on this device by the user's choice: its audio session.
    public var activateLocalAudio: @MainActor () async -> Void = {}
    /// Whether whoever holds the phone may take a speaker over (not a child in kid mode).
    public var mayReconnect: @MainActor () -> Bool = { true }
    /// Has the SDK drop the session's dead connection and reconnect it (it stays our session, and
    /// nothing is said to the receiver). False if there is no session to reconnect.
    public var reconnectSession: @MainActor () -> Bool = { true }
    /// The app is on a car's screen: a command there can't be answered on the phone.
    public var isCarPlayConnected: @MainActor () -> Bool = { false }

    public init() {}
  }

  public private(set) var state: State = .idle {
    didSet {
      // Names stay out of the line (`CastDiag`).
      if oldValue != state {
        CastDiag.note("model", [("change", "\(oldValue.diagName)->\(state.diagName)")])
      }
    }
  }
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
      if awaitingReceiver { return "Reconnecting to \(name)…" }
      if isDetached { return "Connected to \(name)" }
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
  /// The speaker that was lost is being joined again (or was asked to be and hasn't answered
  /// yet): the SDK adapter treats the session that starts next like a resumed one.
  public var isRejoining: Bool { rejoining || joinPendingActive }
  /// A session is connected but the story is here: its media is not ours (or the receiver didn't
  /// answer), so nothing is sent to it. Stop casting still ends it.
  public private(set) var isDetached = false
  /// The name of the speaker the user can ask to follow again ("Reconnect to ..."); nil when
  /// there is none.
  public private(set) var reconnectOffer: String?
  /// Tapping the offer starts a session with the speaker, which replaces whatever application
  /// runs there (ours or not): the question to the user says so. False when the session is
  /// already connected and the offer only follows it again.
  public var reconnectReplacesWhatPlays: Bool {
    if case .suspended = state { return false }
    return reconnectOffer != nil && !isDetached
  }
  /// The speaker was lost and may still be playing our queue: the story plays here only if the
  /// user says so ("Play on this phone", `answer(.playHere)`).
  public private(set) var canPlayHere = false
  /// A command that starts playback waits for the user's word; `answer(_:)` settles it.
  public private(set) var question: Question?
  /// The story can be moved to another speaker: a connected session that is ours (not one we
  /// left, nor one that is still reconnecting).
  public var canMoveStory: Bool {
    if case .connected = state { return !isDetached && !awaitingReceiver }
    return false
  }

  @ObservationIgnored public var hooks = Hooks()
  @ObservationIgnored private let engine: PlaybackEngine
  @ObservationIgnored private let castPlayer: any RemoteAudioPlayer
  @ObservationIgnored private let endpoint: any ContentEndpointProvider
  @ObservationIgnored private let catalog: CatalogStore
  @ObservationIgnored private var tail: Task<Void, Never>?
  /// How long a resumed session waits for the receiver's first status before leaving the speaker
  /// alone (a wake brings the phone and its Wi-Fi back slowly).
  @ObservationIgnored private let receiverWait: Duration
  /// The session was resumed, so a story of ours may already be on the speaker.
  @ObservationIgnored private var resumedSession = false
  /// A resumed session whose receiver status hasn't arrived: nothing is reloaded or adopted
  /// until it does (the engine's place may be stale) or `receiverWait` passes.
  private var awaitingReceiver = false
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
  /// A session with `lostSpeaker` was asked for, and the app is still waiting for it (the chip
  /// says "Reconnecting"). The wait is `commandHold`; a start that lands later is still a join
  /// (`joinPending`).
  private var rejoining = false
  /// The app asked the SDK for a session on its own (not the user): whatever starts next, until
  /// it starts or fails (or `joinWindow` passes), is that join, so nothing is ever loaded on
  /// it. `id` is the speaker asked for.
  @ObservationIgnored private var joinPending: (id: String?, until: Date)?
  private var joinPendingActive: Bool {
    guard let joinPending else { return false }
    return now() < joinPending.until
  }
  /// The user asked to stop casting while a join was under way: the session is ended as soon as
  /// it starts, never adopted.
  private var stopAfterStart: PendingStop?

  /// Only for the session that was under way: not one the user starts later.
  private struct PendingStop {
    var id: String?
    var until: Date
    /// It is the SDK's resume of a session, not a join the app asked for.
    var resumeOnly: Bool
    /// Asked for by "Play on this phone": commands don't wait for that session.
    var playsHere: Bool

    func covers(_ deviceID: String?, resumed: Bool, now: Date) -> Bool {
      now < until && (resumed || !resumeOnly)
        && (id == nil || deviceID == nil || id == deviceID)
    }
  }

  private func pendingStop(playsHere: Bool) -> PendingStop {
    PendingStop(
      id: isRejoining ? joinPending?.id : speaker?.id,
      until: joinPending?.until ?? now().addingTimeInterval(Self.joinWindow),
      resumeOnly: !isRejoining, playsHere: playsHere)
  }
  /// The join under way was the user's answer to "Cast the story to X? This replaces what's
  /// playing there." (the Reconnect offer): if it finds the receiver with nothing playing, the
  /// story is handed over there.
  @ObservationIgnored private var joinConfirmed = false
  /// A confirmed join is waiting for the receiver's first status for the same.
  @ObservationIgnored private var confirmedJoinOpen = false
  /// What discovery must have seen of a lost speaker after.
  @ObservationIgnored private var wokeAt: Date?
  @ObservationIgnored private var questionWaiters: [CheckedContinuation<Answer?, Never>] = []
  @ObservationIgnored private var questionCount = 0
  /// The user's last answer, and how many there were: it settles every command held by then.
  @ObservationIgnored private var lastAnswer = Answer.cancel
  @ObservationIgnored private var answerCount = 0
  /// Counts the times the user chose this device: a command held meanwhile runs here.
  @ObservationIgnored private var hereChoices = 0
  /// Counts the times a pause took back the commands held.
  @ObservationIgnored private var takenBack = 0
  /// An event is being acted on (one at a time): the state is half changed.
  @ObservationIgnored private var isHandlingEvent = false
  /// The user chose this device over the session's speaker: only they bring the speaker back.
  @ObservationIgnored private var leftByChoice = false
  /// The SDK is resuming a session it had: the speaker may be playing our queue.
  @ObservationIgnored private var isResuming = false
  /// The user asked to reconnect to the lost speaker, and it hasn't come to anything yet.
  private var reconnecting = false
  /// Counts the times the app said the story is here because the speaker wasn't followed, so a
  /// held command can tell that it happened while it waited.
  @ObservationIgnored private var speakerOutcomes = 0
  /// The session was given up on while the SDK still tries to resume it: if it does, the speaker
  /// is followed, not handed the story this device last heard.
  @ObservationIgnored private var followOnResume = false
  /// A wake is waiting for the connected receiver's answer.
  private var checkingReceiver = false
  @ObservationIgnored private var receiverCheck = 0
  @ObservationIgnored private let reconnectWait: Duration
  @ObservationIgnored private var reconnectWaitTask: Task<Void, Never>?
  /// The speaker's status text while our session was connected (what our application shows
  /// there); a busy speaker with the same text is running ours.
  @ObservationIgnored private var recordedStatusText: String?
  /// Who "Reconnect" is for.
  @ObservationIgnored private var reconnectTarget: (name: String, id: String?)?
  @ObservationIgnored private var wakeGeneration = 0
  @ObservationIgnored private let rejoinRetry: Duration
  /// The session was suspended since it started (or its resume began): its end is a loss
  /// unless the receiver is gone.
  @ObservationIgnored private var suspendedSinceStart = false
  @ObservationIgnored private var lastSuspendReason: CastSuspendReason?
  /// The app is in front. A lost speaker is joined again only then (however long the app was
  /// away), and a loss's window counts only then.
  @ObservationIgnored private var inFront = true
  /// How long a join the app asked for stays a join.
  @ObservationIgnored private static let joinWindow: TimeInterval = 120
  /// Joining the lost speaker again, started by the app coming to the front (or a loss found out
  /// while it is in front).
  @ObservationIgnored private var wakeRejoinTask: Task<Void, Never>?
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
    catalog: CatalogStore, receiverWait: Duration = .seconds(15),
    moveRetryDelay: Duration = .milliseconds(250), commandHold: Duration = .seconds(8),
    rejoinRetry: Duration = .milliseconds(500), lostWindow: Duration = .seconds(300),
    launchHold: Duration = .seconds(5), resumeMarker: (any CastResumeMarking)? = nil,
    resumeWindow: Duration = .seconds(12 * 3600), reconnectWait: Duration = .seconds(12),
    now: @escaping @MainActor () -> Date = { Date() }
  ) {
    self.commandHold = commandHold
    self.rejoinRetry = rejoinRetry
    self.lostWindow = lostWindow
    self.resumeMarker = resumeMarker
    self.resumeWindow = resumeWindow
    self.reconnectWait = reconnectWait
    self.now = now
    self.receiverWait = receiverWait
    self.moveRetryDelay = moveRetryDelay
    self.engine = engine
    self.castPlayer = castPlayer
    self.endpoint = endpoint
    self.catalog = catalog
    // Whoever sends a queue to the speaker (a command, the lock screen, CarPlay, a reload), its
    // tag is what a relaunch adopts.
    (castPlayer as? any RemoteQueueAttaching)?.onQueueSent = { [weak self] nonce in
      self?.queueSent(nonce)
    }
    engine.beforeStartingPlayback = { [weak self] in await self?.awaitSettled() ?? .atOnce }
    // Pause (or the headset's button) takes back the command the question is about.
    engine.onHeldStartsCancelled = { [weak self] in
      guard let self else { return }
      takenBack += 1
      if question != nil { answer(.cancel) }
    }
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

  /// A session is live: the time it may be resumed from is now, and the tag of the queue on the
  /// speaker is kept with it, so a relaunch can tell our queue from another sender's.
  private func markResumable() {
    resumeMarker?.save(now())
    if let nonce = (castPlayer as? any RemoteQueueAttaching)?.queueNonce {
      resumeMarker?.saveQueueNonce(nonce)
    }
  }

  private func queueSent(_ nonce: String) {
    switch state {
    case .connected, .suspended: resumeMarker?.saveQueueNonce(nonce)
    case .idle, .connecting, .ending: break  // `connected` keeps it once the handover is done
    }
  }

  /// The app went to the background: if a session is live, the time it may be resumed from is
  /// now (the app may be killed there).
  public func noteAppBackgrounded() {
    inFront = false
    stopReconnectWait()  // counted from the next wake
    if question != nil { answer(.cancel) }  // nobody is looking any more
    switch state {
    case .connected, .suspended: markResumable()
    case .idle, .connecting, .ending: break
    }
  }

  /// The app is in front again, after however long: the phone shows what the speaker does now
  /// (#149), see `Event.foregrounded`.
  public func noteAppForegrounded() {
    inFront = true
    wokeAt = now()
    send(.foregrounded)
  }

  /// What the speaker's status text is while our session runs on it (the SDK adapter calls this
  /// when the session connects and whenever the speaker's status changes meanwhile; nil
  /// forgets it).
  public func recordSpeakerStatusText(_ text: String?) {
    recordedStatusText = (text?.isEmpty == false) ? text : nil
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
      self.isHandlingEvent = true
      await self.handle(event)
      self.isHandlingEvent = false
      self.wakeHeldCommands()
    }
    tail = task
    return task
  }

  private func handle(_ event: Event) async {
    switch event {
    case .starting, .resuming, .started, .startFailed, .ending, .ended, .suspended:
      launchSettled()  // the SDK has spoken: the state below takes over from the launch wait
      checkingReceiver = false
      receiverCheck += 1
    default: break
    }
    defer {
      switch event {
      // What was asked is out of date: the held command looks at the session again.
      case .starting, .resuming, .started, .startFailed, .ended: withdrawQuestion()
      default: break
      }
    }
    switch event {
    case .starting:
      isResuming = false
      starting()
    case .resuming(let name, let deviceID):
      isResuming = true
      if speaker == nil { speaker = (name, deviceID) }  // after a relaunch
      starting()
    case .started(let name, let receiver, let resumed, let deviceID):
      await connected(name, receiver: receiver, resumed: resumed, deviceID: deviceID)
    case .startFailed:
      isResuming = false
      stopWaitingForReceiver()
      stopReconnectWait()
      let wasJoining = isRejoining
      // Not once the user has let the speaker go: the story may be playing here by now.
      if wasJoining, stopAfterStart == nil, let speaker { noteUnreachable(speaker) }
      rejoining = false
      joinPending = nil
      stopAfterStart = nil
      joinConfirmed = false
      confirmedJoinOpen = false
      isDetached = false
      if pendingMove != nil { moveFailed() }
      // A resume that failed leaves the story on a speaker that can't be reached: the same as
      // the session being lost, if the session had been suspended.
      let lost = storyIsOnSpeaker && suspendedSinceStart
      followOnResume = false
      await moveBackHere()
      if lost { noteLost() }
      resumeMarker?.save(nil)
      suspendGivenUp = false
      state = .idle
      if lost { rejoinOnWake() }
    case .ending:
      if state != .idle { state = .ending }
    case .ended:
      isResuming = false
      stopWaitingForReceiver()
      stopReconnectWait()
      if !isRejoining { stopAfterStart = nil }
      resumedSession = false
      if isDetached {
        isDetached = false
        withdrawOffer()
      }
      let onSpeaker = storyIsOnSpeaker
      followOnResume = false
      let lost = onSpeaker && !endAskedFor && endLooksLikeALoss()
      logEnd(lost: lost)
      await moveBackHere()
      if lost {
        noteLost()
      } else if onSpeaker, !endAskedFor, let name = speaker?.name {
        // The speaker was let go (someone else cast, or it was told to stop): never silent.
        noteStopped(name)
      }
      endAskedFor = false
      suspendGivenUp = false
      lastEndError = nil
      suspendedSinceStart = false
      resumeMarker?.save(nil)  // the SDK has let go of it: nothing to resume at a relaunch
      state = .idle
      // The SDK has let the old session go (it refuses a new one before), so the move can go on.
      startMove()
      if lost { rejoinOnWake() }
    case .suspendReported(let reason):
      lastSuspendReason = reason
    case .endReported(let error):
      lastEndError = error
    case .suspended:
      log.info("session suspended: the player is frozen until the SDK resumes or ends it")
      stopWaitingForReceiver()
      suspendedSinceStart = true
      markResumable()
      if case .connected(let name) = state {
        state = .suspended(deviceName: name)
        if engine.activePlayerKind == .remote { castPlayer.freeze() }
      }
      startReconnectWait()
    case .audioKeyChanged:
      await reloadOnSpeaker()
    case .receiverReported(let media):
      if case .connected = state, isDetached, !leftByChoice, !engine.isLoaded,
        isQueueSentLast(media.item)
      {
        // It said nothing in time, and now turns out to play our queue: nothing is here instead.
        withdrawQuestion()
        await followWithNothingLoaded(media)
        return
      }
      guard case .connected = state, engine.activePlayerKind == .remote else { return }
      if awaitingReceiver {
        stopWaitingForReceiver()
        if engine.isLoaded {
          await resumeOnSpeaker(media)
        } else {
          await adoptSpeakersStory(media)
        }
        await pauseIfAskedWhileRejoining()
      } else if resumedSession {
        await adoptSpeakersStory(media)
      }
    case .receiverHadNoStatus:
      // Only frees a tap that waits with nothing loaded here: too little to end a session on.
      guard awaitingReceiver, !engine.isLoaded else { return }
      stopWaitingForReceiver()
    case .receiverWaitElapsed:
      guard awaitingReceiver else { return }
      stopWaitingForReceiver()
      await leaveSpeaker(.silent, "it reported no status")
      await pauseIfAskedWhileRejoining()
    case .stopRequested:
      forgetMove()
      clearLoss()
      cancelWakeRejoin()
      stopReconnectWait()
      followOnResume = false
      joinConfirmed = false
      confirmedJoinOpen = false
      // A join under way: whatever session starts is ended as soon as it does (never adopted). A
      // resume of the session stopped here may be on its way too.
      var underWay = isRejoining
      if case .suspended = state { underWay = true }
      if underWay { stopAfterStart = pendingStop(playsHere: false) }
      resumeMarker?.save(nil)
      switch state {
      case .connected, .suspended:
        endAskedFor = true
        // A session whose media isn't ours: the user leaves it, nothing is said to the receiver.
        if isDetached { hooks.disconnect() } else { hooks.stopCasting() }
      case .idle, .connecting, .ending: break
      }
    case .moveRequested(let deviceID, let name):
      // A move stops the old speaker: never one we left (someone else's media plays there).
      guard case .connected = state, !isDetached else { return }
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
      await foregrounded()
    case .rejoinGaveUp:
      // The app stops waiting; a start that lands later is still a join (`joinPending`).
      if rejoining {
        rejoining = false
        if let speaker { noteUnreachable(speaker) }
      } else if let lost = lostSpeaker {
        lostSpeaker = nil
        noteUnreachable(lost)
      }
    case .reconnectRequested:
      await reconnectRequested()
    case .playHereRequested(let resume):
      // The speaker came back before the answer did: it is followed, and says so.
      if case .connected = state, engine.activePlayerKind == .remote {
        leftByChoice = false
        return
      }
      await letSpeakerGo()
      await hooks.activateLocalAudio()
      if resume { await engine.resumeAfterHandover() }
    case .receiverChecked(let check, let answered):
      guard check == receiverCheck else { return }
      checkingReceiver = false
      guard !answered, case .connected(let name) = state, engine.activePlayerKind == .remote,
        !awaitingReceiver
      else { return }
      log.error("the connected speaker did not answer after the wake: reconnecting")
      state = .suspended(deviceName: name)
      lastSuspendReason = .networkError
      suspendedSinceStart = true
      castPlayer.freeze()
      if hooks.reconnectSession() {
        startReconnectWait()
      } else {
        await handle(.ended)  // the SDK holds no session: it will never say so itself
      }
    case .reconnectWaitElapsed:
      guard case .suspended(let name) = state, !suspendGivenUp, !isDetached else { return }
      await giveUpSuspended(name)
    }
  }

  /// The story is on the speaker, or was until the app gave up on a session the SDK still tries
  /// to resume.
  private var storyIsOnSpeaker: Bool { engine.activePlayerKind == .remote || followOnResume }

  /// The SDK gets `reconnectWait` to bring a suspended session back, while the app is in front.
  private func startReconnectWait() {
    guard inFront, case .suspended = state, !suspendGivenUp, !isDetached else { return }
    reconnectWaitTask?.cancel()
    reconnectWaitTask = Task { [weak self, reconnectWait] in
      try? await Task.sleep(for: reconnectWait)
      guard !Task.isCancelled else { return }
      self?.send(.reconnectWaitElapsed)
    }
  }

  private func stopReconnectWait() {
    reconnectWaitTask?.cancel()
    reconnectWaitTask = nil
  }

  /// The app is in front (`Event.foregrounded`).
  private func foregrounded() async {
    // Whatever the app says about a speaker is on screen again: its time starts over (#149).
    if notice != nil { expireLossLater() }
    switch state {
    case .connected:
      // A speaker session the SDK holds: what the receiver says now (it may have changed while
      // the app was away, unheard). A status still to come, or one being waited for, is adopted
      // by the resume's own logic.
      guard engine.activePlayerKind == .remote, !awaitingReceiver else { return }
      log.info("came to the front on a connected speaker: reading the receiver's state")
      castPlayer.resync()
      checkingReceiver = true
      receiverCheck += 1
      let check = receiverCheck
      Task { [weak self] in
        let answered = await self?.hooks.receiverAnswers() ?? true
        self?.send(.receiverChecked(check: check, answered: answered))
      }
    case .suspended:
      // The SDK is reconnecting: its resume (or end) is what brings the speaker back; the
      // phone shows "Reconnecting".
      log.info("came to the front while the session is reconnecting")
      startReconnectWait()
    case .idle:
      // A speaker lost while the app was away is looked at now, whatever the time away.
      rejoinOnWake()
    case .connecting, .ending: break
    }
  }

  /// What the app may do about a lost speaker on its own (`rejoinOnWake`).
  private enum WakeVerdict {
    /// Discovery has not seen the speaker since the wake: its status isn't known to be current.
    case wait
    /// Busy, with the status text recorded while our session was connected or the same
    /// text for a story of our queue: ours runs there.
    case join
    /// Nothing runs there.
    case idle
    /// We can't tell (busy without a text, or with one we don't know; or neither busy nor idle):
    /// never joined on its own; the user may choose to.
    case unknown
  }

  private func wakeVerdict(_ id: String) -> WakeVerdict {
    guard let sighting = hooks.speakerSighting(id), sighting.at >= wokeAt ?? .distantPast else {
      return .wait
    }
    if sighting.isIdle { return .idle }
    guard sighting.isBusy, let text = sighting.statusText else { return .unknown }
    return text == recordedStatusText || namesOurQueue(text) ? .join : .unknown
  }

  /// The status text is our receiver's for the story we last heard on the speaker or a later one
  /// of its queue.
  private func namesOurQueue(_ text: String) -> Bool {
    guard let current = engine.current, let index = catalog.index else { return false }
    guard let recorded = recordedStatusText else { return false }
    // How our receiver words it, from the text recorded while it played one of our stories: the
    // whole text has to match. Another app's text can contain a title too ("YouTube: ...").
    let titles = index.collections
      .flatMap { index.seasons(inCollection: $0.id) }
      .flatMap { index.episodes(inSeason: $0.id) }
      .map(\.title).filter { !$0.isEmpty }
    guard
      let title = titles.filter({ recorded.contains($0) }).max(by: { $0.count < $1.count }),
      let range = recorded.range(of: title)
    else { return false }
    let before = recorded[..<range.lowerBound]
    let after = recorded[range.upperBound...]
    return RemoteQueue.episodes(startingAt: current, index: index, list: engine.playList).contains {
      !$0.title.isEmpty && text == before + $0.title + after
    }
  }

  /// Looks at the lost speaker with the app in front, and joins it again on its own only when
  /// that is safe (`wakeVerdict`); otherwise the story stays here with a notice and an offer to
  /// reconnect. Never loads anything: the session that starts is taken over like a resume
  /// (`connected`).
  private func rejoinOnWake() {
    guard inFront, canRejoin, wakeRejoinTask == nil, lostSpeaker != nil else { return }
    startWakeRejoin(consented: false)
  }

  private func startWakeRejoin(consented: Bool) {
    if !consented { hooks.rescanSpeakers() }
    wakeGeneration += 1
    let generation = wakeGeneration
    reconnecting = consented
    wakeRejoinTask = Task { [weak self] in
      await self?.runWakeRejoin(consented: consented)
      guard let self, wakeGeneration == generation else { return }
      wakeRejoinTask = nil
      reconnecting = false
      wakeHeldCommands()
    }
  }

  private func cancelWakeRejoin() {
    wakeGeneration += 1
    wakeRejoinTask?.cancel()
    wakeRejoinTask = nil
    reconnecting = false
  }

  /// `consented`: the user asked (Reconnect, or a command that starts playback): the speaker is
  /// joined without looking at what runs there.
  private func runWakeRejoin(consented: Bool) async {
    guard let first = lostSpeaker else { return }
    guard first.id != nil else {
      log.error("lost speaker has no id to join it by")
      lostSpeaker = nil
      noteUnreachable(first)
      return
    }
    defer { if !consented { hooks.rescanFinished() } }
    let clock = ContinuousClock()
    let deadline = clock.now + commandHold
    /// The SDK was asked to join (it may have refused, or not found the speaker yet).
    var asked = false
    while !Task.isCancelled {
      if canRejoin, let lost = lostSpeaker, let id = lost.id {
        var verdict = WakeVerdict.join
        if !consented { verdict = wakeVerdict(id) }
        switch verdict {
        case .join:
          asked = true
          if hooks.startSession(id) {
            log.info(
              "joining the lost speaker: \(consented ? "the user asked" : "discovery sees our application on it", privacy: .public)"
            )
            joinStarted(id)
            lostSpeaker = nil
          }
        case .idle:
          log.error("lost speaker is idle: nothing of ours runs there, not joining it")
          lostSpeaker = nil
          noteStopped(lost.name)
          return
        case .unknown:
          log.error("lost speaker's status can't be read: not joining it, offering to reconnect")
          lostSpeaker = nil
          offerReconnect(lost)
          return
        case .wait: break
        }
      }
      // Settled: joined (the session's events took over) or given up on elsewhere.
      guard rejoining || lostSpeaker != nil else { return }
      guard clock.now < deadline else {
        if rejoining || asked {
          log.error("joining the lost speaker again didn't settle in time")
          await send(.rejoinGaveUp).value
        } else {
          log.error(
            "discovery has not seen the lost speaker again: not joining it, offering to reconnect"
          )
          if let lost = lostSpeaker { offerReconnect(lost) }
        }
        return
      }
      try? await Task.sleep(for: rejoinRetry)
    }
  }

  /// The app asked the SDK for a session with `id` on its own account (not the user's choice of
  /// a speaker): until it starts or fails, whatever session starts is a join.
  private func joinStarted(_ id: String?) {
    rejoining = true
    joinPending = (id, now().addingTimeInterval(Self.joinWindow))
    rejoinEpoch = engine.holdEpoch
    withdrawOffer()
  }

  /// The user tapped "Reconnect".
  private func reconnectRequested() async {
    guard let target = reconnectTarget ?? lostSpeaker else { return }
    switch state {
    case .connected where isDetached:
      await followDetachedSpeaker()
    case .idle where !rejoining:
      log.info("the user asked to reconnect to the lost speaker")
      joinConfirmed = true
      lostSpeaker = target
      cancelWakeRejoin()
      startWakeRejoin(consented: true)
    case .suspended where suspendGivenUp:
      // The SDK still holds the session (it refuses a new one) and tries to resume it.
      log.info("the user asked to reconnect: waiting for the SDK's resume again")
      clearLoss()
      suspendGivenUp = false
      startReconnectWait()
    default: break
    }
  }

  /// A connected session whose media was not ours (or silent) is followed again: its status is
  /// asked for, and what it reports is followed if it is our queue (never loaded over).
  private func followDetachedSpeaker() async {
    guard case .connected = state else { return }
    log.info("following the speaker's session again at the user's request")
    await engine.flush()  // a story on its way to being loaded here counts
    let media = hooks.receiverMedia()
    if engine.isLoaded, let media, isQueueSentLast(media.item), !castPlayer.owns(media.item) {
      guard canAdopt(media) else {
        // Nothing would replace the story here.
        if let speaker {
          speakerOutcomes += 1
          notice = "Couldn\u{2019}t pick up the story on \(speaker.name)."
          expireLossLater()
        }
        return
      }
      // Our queue from before a relaunch: it is adopted in place of the story started here since,
      // which keeps its place.
      await engine.unloadKeepingPlace()
    }
    guard engine.isLoaded else {
      hooks.refreshReceiver()
      await followWithNothingLoaded(media)
      return
    }
    isDetached = false
    withdrawOffer()
    notice = nil
    lostExpiry?.cancel()
    await engine.reattachRemote(castPlayer)
    await hooks.deactivateLocalAudio()
    hooks.refreshReceiver()
    await resumeOnSpeaker(hooks.receiverMedia())
  }

  /// The speaker is in the middle of a story, and somebody is selected to hear it.
  private func canAdopt(_ media: ReceiverMedia) -> Bool {
    switch media.status {
    case .playing, .paused: return episode(for: media) != nil && !hooks.listeners().isEmpty
    case .buffering, .itemFinished, .ended, .failed, nil: return false
    }
  }

  private func followWithNothingLoaded(_ media: ReceiverMedia?) async {
    leftByChoice = false
    isDetached = false
    clearLoss()
    resumedSession = true
    await engine.switchPlayer(to: castPlayer, kind: .remote)
    await hooks.deactivateLocalAudio()
    await adoptOrWait(media)
  }

  /// A session is back with nothing loaded here: what the speaker plays is adopted if it is ours.
  /// Until it has said, commands wait: they must not load over someone else's media.
  private func adoptOrWait(_ receiver: ReceiverMedia?) async {
    if receiver?.status == nil, receiver?.hasNoMedia != true {
      waitForReceiver()
    } else {
      await adoptSpeakersStory(receiver)
    }
  }

  /// The item is of the queue this app sent last, also before a relaunch.
  private func isQueueSentLast(_ item: RemoteItem?) -> Bool {
    guard let tag = item?.nonce else { return false }
    return castPlayer.owns(item) || tag == resumeMarker?.loadQueueNonce()
      || tag == engine.sleepTimer.pendingRun?.queueNonce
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
    // a later command can't join a speaker the user has moved away from. A join the app asked
    // for, or the SDK resuming the session whose media was not ours, keeps what it says.
    if !isRejoining && !isDetached { clearLoss() }
    suspendGivenUp = false
    if !isDetached { notice = nil }
    state = .connecting
  }

  private func connected(
    _ name: String, receiver: ReceiverMedia?, resumed: Bool, deviceID: String?
  ) async {
    // A start the app asked for itself (or of a session it left connected to a speaker that
    // wasn't ours to touch) is a join: never a handover. A speaker the user chose meanwhile is
    // not that join.
    if isDetached, !rejoining, !joinPendingActive {
      // The SDK resumed the session we left (its media isn't ours): still left alone. The phone
      // is not paused, reattached or loaded onto it; Reconnect is the user's to tap.
      log.info("the SDK resumed the session we left: still not following it")
      isResuming = false
      speaker = (name, deviceID)
      state = .connected(deviceName: name)
      return
    }
    let joinFor = joinPendingActive ? joinPending?.id : nil
    let sameSpeaker = joinFor == nil || deviceID == nil || joinFor == deviceID
    let rejoined =
      ((rejoining || joinPendingActive) && sameSpeaker) || isDetached
      || (resumed && followOnResume)
    let wasDetached = isDetached
    let confirmed = joinConfirmed
    joinConfirmed = false
    speaker = (name, deviceID)
    log.info(
      "session connected: resumed \(resumed, privacy: .public), rejoined \(rejoined, privacy: .public), detached before \(wasDetached, privacy: .public), receiver status known \(receiver?.status != nil, privacy: .public)"
    )
    clearLoss()
    isResuming = false
    rejoining = false
    reconnecting = false
    followOnResume = false
    stopReconnectWait()
    joinPending = nil
    isDetached = false
    endAskedFor = false  // it was for an earlier session
    leftByChoice = false
    let stop = stopAfterStart
    stopAfterStart = nil
    if let stop, stop.covers(deviceID, resumed: resumed, now: now()) {
      // The user said stop while this join was under way: never adopt it. Stopping the receiver
      // is right only for our own queue (or nothing playing); another sender's playback keeps
      // going, so then the session is only left.
      state = .connected(deviceName: name)
      endAskedFor = true
      let media = receiver ?? hooks.receiverMedia()
      let ours = media?.hasNoMedia == true || (media != nil && castPlayer.owns(media?.item))
      log.info(
        "a join the user cancelled started: \(ours ? "stopping it" : "leaving it without stopping", privacy: .public)"
      )
      if ours { hooks.stopCasting() } else { hooks.disconnect() }
      return
    }
    suspendedSinceStart = false
    suspendGivenUp = false
    lastSuspendReason = nil
    markResumable()
    resumedSession = resumed || rejoined
    // Whatever session this is, a move asked for earlier is settled by it.
    let move = pendingMove
    forgetMove()
    // Resumed after a suspension: the story is still meant to be on the speaker.
    if engine.activePlayerKind == .remote {
      state = .connected(deviceName: name)
      if engine.isLoaded {
        await resumeOnSpeaker(receiver)
      } else if resumed {
        await adoptOrWait(receiver)
      }
      return
    }
    state = .connecting
    if rejoined, engine.isLoaded, confirmed, receiverHoldsNothing(receiver) {
      // The user agreed to replace what plays there, and nothing does: the story goes there.
      log.info("a confirmed join found nothing playing: handing the story over")
      await handOverStory(to: name)
      return
    }
    if rejoined, engine.isLoaded {
      confirmedJoinOpen = confirmed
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
    if resumed, engine.isLoaded, !receiverHoldsNothing(receiver ?? hooks.receiverMedia()) {
      // The SDK got an old session back after a story was started here (a relaunch): nobody
      // chose this speaker for it, and something plays there, or may. Both are left as they are.
      log.info("a resumed session has media while a story is here: leaving it alone")
      resumedSession = false
      state = .connected(deviceName: name)
      notice = "The story is here, not on \(name)."
      detach((name, deviceID), storyIsHere: true)
      return
    }
    if await engine.switchPlayer(to: castPlayer, kind: .remote) {
      state = .connected(deviceName: name)
      markResumable()  // the queue just sent has a new tag
      await hooks.deactivateLocalAudio()
      // A session the user just started has nothing of ours on the speaker; a resumed one may.
      if resumed {
        if engine.isLoaded {
          await adoptSpeakersStory(receiver)
        } else {
          await adoptOrWait(receiver)
        }
      }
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
    if isHandlingEvent { return true }
    if rejoining || reconnecting || awaitingReceiver || launchWaiting || checkingReceiver {
      return true
    }
    switch state {
    case .suspended: return !suspendGivenUp && !isDetached
    // Not for a session whose speaker we left: the story is here, whatever becomes of it.
    case .connecting: return !isDetached && stopAfterStart?.playsHere != true
    case .ending: return true
    case .connected, .idle: return false
    }
  }

  /// The loss can be acted on: no session, and a speaker to join again.
  private var canRejoin: Bool { lostSpeaker != nil && state == .idle && !rejoining }

  /// Holds a command that starts playback (`PlaybackEngine.beforeStartingPlayback`) until the
  /// session has settled, and says whether it may run (see the type's comment). A session that
  /// was lost is joined again first when our queue plays there, so the command lands on the
  /// speaker that still has it.
  private func awaitSettled() async -> StartAdmission {
    guard isSettling || lostSpeaker != nil || canPlayHere else { return .atOnce }
    holding += 1
    isHoldingCommand = true
    let heldSince = ContinuousClock.now
    var admission = StartAdmission.dropped
    CastDiag.note(
      "command held",
      [("model", state.diagName), ("sinceRemote", CastDiag.sinceRemoteCommand())])
    defer {
      holding -= 1
      isHoldingCommand = holding > 0
      CastDiag.note(
        "command released",
        [
          ("outcome", admission == .dropped ? "dropped" : "settled"),
          ("ms", CastDiag.milliseconds(ContinuousClock.now - heldSince)),
          ("model", state.diagName),
        ])
    }
    let outcomes = speakerOutcomes
    let choices = hereChoices
    let answers = answerCount
    let pauses = takenBack
    while true {
      lookAtOfferedSpeaker()
      await holdUntilSettled()
      let unknown =
        canPlayHere || followOnResume || (isResuming && !isDetached) || speakerOutcomes != outcomes
      guard engine.activePlayerKind == .local, hereChoices == choices, unknown else {
        admission = .held
        return admission
      }
      if hooks.isCarPlayConnected() {
        log.info("the speaker can't be followed: the command from the car plays here")
        await send(.playHereRequested(resume: false)).value
        admission = .held
        return admission
      }
      guard takenBack == pauses else { return admission }
      guard inFront else {
        log.error("the speaker can't be followed: a command was dropped")
        return admission
      }
      let answered = answerCount != answers ? lastAnswer : await ask()
      switch answered {
      case nil: continue  // the session changed meanwhile
      case .playHere:
        // Unless the speaker came back just before the answer: it plays on as it is.
        if engine.activePlayerKind == .local { admission = .held }
      case .cancel: break
      case .reconnect:
        await holdUntilSettled()
        if engine.activePlayerKind == .remote || hereChoices != choices { admission = .held }
      }
      return admission
    }
  }

  /// The choice is already offered: Play itself is a wish to reconnect once discovery can tell
  /// what runs on the speaker.
  private func lookAtOfferedSpeaker() {
    guard canPlayHere, lostSpeaker == nil, state == .idle, !isSettling,
      let target = reconnectTarget, let id = target.id
    else { return }
    switch wakeVerdict(id) {
    case .join, .idle: lostSpeaker = target
    case .wait, .unknown: break
    }
  }

  /// Waits, for at most `commandHold`, while the session is settling, joining a lost speaker
  /// again if our queue plays there (retried while the speaker isn't found).
  private func holdUntilSettled() async {
    let ticket = nextTicket
    nextTicket += 1
    let epoch = giveUpEpoch
    let clock = ContinuousClock()
    let deadline = clock.now + commandHold
    while giveUpEpoch == epoch {
      var retryAt: Duration?
      // Never the user's answer to "this replaces what's playing": anything but `.join` ends
      // with the choice. Before discovery has answered it waits, within the hold.
      if canRejoin, !reconnecting, let lost = lostSpeaker {
        guard let id = lost.id else {
          lostSpeaker = nil  // no id to join it by
          noteUnreachable(lost)
          continue
        }
        switch wakeVerdict(id) {
        case .idle:
          lostSpeaker = nil
          noteStopped(lost.name)
        case .unknown:
          lostSpeaker = nil
          offerReconnect(lost)
        case .wait:
          retryAt = rejoinRetry  // discovery may still see it
        case .join:
          cancelWakeRejoin()
          if hooks.startSession(id) {
            lostSpeaker = nil
            joinStarted(id)
          } else {
            retryAt = rejoinRetry  // not found (yet): discovery may find it again
          }
        }
      }
      guard isSettling || retryAt != nil else { return }
      let remaining = deadline - clock.now
      guard remaining > .zero else {
        // In vain: every other command waiting stops waiting too.
        log.error("a command gave up waiting for the Cast session")
        await send(.commandHoldElapsed).value
        giveUpEpoch += 1
        wakeHeldCommands()
        return
      }
      await waitForChange(ticket: ticket, upTo: min(remaining, retryAt ?? remaining))
    }
  }

  /// Asks the user where a held command should play. Every command waiting gets the answer (only
  /// the latest of them runs). Nil: the session changed, so the question no longer holds.
  private func ask() async -> Answer? {
    if question == nil {
      questionCount += 1
      question = Question(
        id: questionCount, text: notice ?? "The speaker can\u{2019}t be reached.",
        // Not for another sender's media: that is never replaced.
        reconnectTo: hooks.mayReconnect() && canPlayHere ? reconnectOffer : nil,
        reconnectReplaces: reconnectReplacesWhatPlays)
    }
    return await withCheckedContinuation { questionWaiters.append($0) }
  }

  /// The user's word on the speaker that couldn't be followed: the answer to `question`, or a tap
  /// on one of the buttons under the notice (no command waits then).
  public func answer(_ answer: Answer) {
    question = nil
    lastAnswer = answer
    answerCount += 1
    if answer == .playHere { leftByChoice = true }  // from the tap on, before the event is handled
    let waiters = questionWaiters
    questionWaiters = []
    Task {
      switch answer {
      case .reconnect: await send(.reconnectRequested).value
      case .playHere: await send(.playHereRequested(resume: waiters.isEmpty)).value
      case .cancel: break
      }
      for waiter in waiters { waiter.resume(returning: answer) }
    }
  }

  private func withdrawQuestion() {
    question = nil
    let waiters = questionWaiters
    questionWaiters = []
    for waiter in waiters { waiter.resume(returning: nil) }
  }

  /// The user chose this device: nothing brings the story back to the speaker by itself.
  private func letSpeakerGo() async {
    hereChoices += 1
    leftByChoice = true
    // A session that starts, or that the SDK resumes, after this is ended, never followed.
    if isRejoining || state == .connecting { stopAfterStart = pendingStop(playsHere: true) }
    rejoining = false
    cancelWakeRejoin()
    stopReconnectWait()
    joinConfirmed = false
    confirmedJoinOpen = false
    followOnResume = false
    clearLoss()
    if case .suspended = state {
      await moveBackHere()
      suspendGivenUp = true
      stopAfterStart = pendingStop(playsHere: true)
      endAskedFor = true
      resumeMarker?.save(nil)
      hooks.disconnect()
    }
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
      if let speaker { noteUnreachable(speaker) }
    } else if let lost = lostSpeaker {
      lostSpeaker = nil
      noteUnreachable(lost)
    } else if awaitingReceiver {
      // The receiver still hasn't said what it plays: the command can't wait for it any longer,
      // and nothing is sent to a speaker whose state is unknown.
      stopWaitingForReceiver()
      await leaveSpeaker(.silent, "it reported no status before a command gave up")
    } else if case .suspended(let name) = state, !suspendGivenUp {
      await giveUpSuspended(name)
    } else if case .connecting = state, followOnResume || isResuming, let speaker {
      noteUnreachable(speaker)  // the SDK's resume is taking too long
    }
  }

  /// The session is still suspended after the wait: the speaker can't be reached from here.
  /// Playing on regardless would send the story to a player whose connection is dead, so it
  /// comes back here, paused, as at the end of a session. The SDK still keeps the session
  /// suspended, so the state stays: Stop casting is still there, and a resume is followed.
  private func giveUpSuspended(_ name: String) async {
    log.error("session still suspended after the wait: treating the speaker as unreachable")
    stopReconnectWait()
    if engine.activePlayerKind == .remote { followOnResume = true }
    await moveBackHere()
    suspendGivenUp = true
    joinConfirmed = false
    noteUnreachable(speaker ?? (name, nil))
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

  /// The speaker is no longer playing our story (it was let go or stopped): the story is here,
  /// paused, and the app says so. Nothing to reconnect to.
  private func noteStopped(_ name: String) {
    speakerOutcomes += 1
    notice = "\(name) stopped. The story is paused here."
    withdrawOffer()
    expireLossLater()
  }

  /// The speaker finished what it played (idle, finished): nothing plays there.
  private func noteFinished(_ name: String) {
    speakerOutcomes += 1
    notice = "\(name) finished. The story is paused here."
    withdrawOffer()
    expireLossLater()
  }

  private func noteUnreachable(_ target: (name: String, id: String?)) {
    notice = Self.unreachableNotice(target.name)
    offerReconnect(target)
    expireLossLater()
  }

  static func unreachableNotice(_ name: String) -> String {
    "Couldn\u{2019}t reach \(name). It may still be playing."
  }

  /// The user can ask the app to join this speaker again (`Event.reconnectRequested`). Unless
  /// `storyIsHere` (another sender's media is known to play there), our queue may still be
  /// playing on it, so nothing plays here without the user's word.
  private func offerReconnect(_ target: (name: String, id: String?), storyIsHere: Bool = false) {
    canPlayHere = !storyIsHere
    guard target.id != nil else { return }
    reconnectTarget = target
    reconnectOffer = target.name
    expireLossLater()
  }

  private func withdrawOffer() {
    reconnectTarget = nil
    reconnectOffer = nil
    canPlayHere = false
  }

  private func expireLossLater() {
    lostExpiry?.cancel()
    lostExpiry = Task { [weak self, lostWindow] in
      try? await Task.sleep(for: lostWindow)
      guard !Task.isCancelled else { return }
      // Not while the app is away: nobody could act on it, and the wake looks at the speaker
      // again (and starts the window over).
      // Nor while the SDK may still bring the session back: the speaker is not forgotten then.
      guard let self, inFront, !followOnResume else { return }
      clearLoss()
    }
  }

  /// Forgets a loss: the speaker is not joined again, nothing is offered and the notice goes.
  private func clearLoss() {
    lostSpeaker = nil
    notice = nil
    withdrawOffer()
    lostExpiry?.cancel()
    lostExpiry = nil
  }

  /// Saves the place, then loads the story here paused at it. `speakerLost`: the speaker is not
  /// ours to touch (another sender's story, or the session is gone), so it is not told to pause.
  private func moveBackHere(speakerLost: Bool = false) async {
    guard engine.activePlayerKind == .remote else { return }
    // The session is already over, so nothing reaches the speaker. One engine command pauses,
    // saves the last place the speaker reported (frozen since a suspension, if any; the Cast
    // player never falls back to 0 on its own) and loads the story here, so a story that ended
    // meanwhile can't start the next one in between. The engine's local player is used: rebuilt
    // there if the media services were reset meanwhile.
    await engine.returnToLocalPlayer(speakerLost: speakerLost)
    hooks.savePoint()
  }

  /// Relaunch: the engine has nothing loaded but the speaker may be playing one of our stories.
  /// Adopts it for the current listeners at the speaker's place and state. Nothing else: with
  /// nobody selected nothing may play or be recorded, and a speaker that is buffering, ended or
  /// failed gives no place to adopt.
  private func adoptSpeakersStory(_ receiver: ReceiverMedia?) async {
    guard !engine.isLoaded, let receiver, let status = receiver.status else { return }
    // Only the queue this app sent last (its tag was kept with the resume marker, or with a saved
    // bedtime run): another sender's story of the same catalog is not ours to load over.
    guard isQueueSentLast(receiver.item) else {
      log.info("the speaker plays media that isn't the queue this app sent: leaving it alone")
      // A bedtime run saved by the last launch was on that queue: the run is over.
      engine.sleepTimer.discardPendingRun()
      // Nor may the next story played here be loaded over it.
      if !receiverHoldsNothing(receiver) {
        await leaveSpeaker(.elsewhere, "it plays media that isn't the queue this app sent")
      }
      return
    }
    // A story that ended here stays the current one: Play starts it again.
    guard engine.current == nil, let episode = episode(for: receiver) else { return }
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

  private func waitForReceiver() {
    awaitingReceiver = true
    receiverWaitTask?.cancel()
    receiverWaitTask = Task { [weak self, receiverWait] in
      try? await Task.sleep(for: receiverWait)
      guard !Task.isCancelled else { return }
      self?.send(.receiverWaitElapsed)
    }
  }

  private func stopWaitingForReceiver() {
    awaitingReceiver = false
    receiverWaitTask?.cancel()
    receiverWaitTask = nil
  }

  /// Adopts the receiver's item when it is the current story or a later one of the queue we
  /// loaded; anything else is not ours (`leaveSpeaker`): nothing is ever loaded over what a
  /// speaker has, and nothing is sent to it. With no receiver status yet it waits for one (the
  /// app adopts when it comes, or leaves the speaker alone after `receiverWait`): the engine's
  /// place is stale.
  private func resumeOnSpeaker(_ receiver: ReceiverMedia?) async {
    guard engine.isLoaded, let current = engine.current else { return }
    if confirmedJoinOpen, receiver?.status != nil || receiver?.hasNoMedia == true {
      confirmedJoinOpen = false
      if receiverHoldsNothing(receiver), let name = speaker?.name {
        log.info("a confirmed join found nothing playing: handing the story over")
        await handOverStory(to: name)
        return
      }
    }
    if receiver?.hasNoMedia == true {
      await leaveSpeaker(.stopped, "its receiver has nothing loaded")
      return
    }
    guard receiver?.status != nil else {
      log.info("resumed: no receiver status yet, waiting for it")
      waitForReceiver()
      return
    }
    // The speaker played the last story of a `.stories` run out and stopped, with nothing to say
    // which item that was: the run is over. Reloading the story held here would start it again.
    if case .stories = engine.sleepTimer.mode, let status = receiver?.status,
      status == .ended || status == .itemFinished,
      receiver?.item == nil || castPlayer.owns(receiver?.item)
    {
      log.info("resumed: the run's last story finished on the speaker")
      engine.sleepTimer.runFinished()
      return
    }
    // Only our own queue is followed: another sender's (even of the same stories) isn't ours.
    guard let receiver, let status = receiver.status else { return }
    guard castPlayer.owns(receiver.item) else {
      switch status {
      case .ended where receiver.queueContinues:
        await leaveSpeaker(.elsewhere, "its queue goes on")
      case .ended: await leaveSpeaker(.finished, "it finished something that isn't ours")
      case .failed: await leaveSpeaker(.stopped, "it has nothing playing")
      case .playing, .paused, .buffering, .itemFinished:
        await leaveSpeaker(.elsewhere, "it is not playing our queue")
      }
      return
    }
    guard let target = episode(for: receiver), let index = catalog.index,
      RemoteQueue.episodes(startingAt: current, index: index, list: engine.playList).contains(
        where: { $0.id == target.id })
    else {
      // Our own queue, on an item the phone no longer has in its list: ours to reload.
      log.info("resumed: our queue is on an item outside the list, reloading the story")
      await reloadOnSpeaker()
      return
    }
    log.info("resumed: following the speaker's own queue")
    castPlayer.adopt(
      status, item: RemoteItem(episodeId: target.id, itemId: receiver.item?.itemId))
    // The status taken may be the SDK's from before the session dropped; the receiver has
    // gone on since.
    castPlayer.resync()
  }

  /// The receiver has nothing of ours playing: no media at all, or something that ended or
  /// failed and whose queue doesn't go on.
  private func receiverHoldsNothing(_ receiver: ReceiverMedia?) -> Bool {
    guard let receiver else { return false }
    if receiver.hasNoMedia { return true }
    guard !castPlayer.owns(receiver.item), !receiver.queueContinues else { return false }
    switch receiver.status {
    case .ended, .failed: return true
    case .playing, .paused, .buffering, .itemFinished, nil: return false
    }
  }

  /// Loads the story on the speaker at the place it is here, paused or playing as it is: the
  /// handover a session the user chose does, after a join that found nothing to follow.
  private func handOverStory(to name: String) async {
    if engine.activePlayerKind == .remote { await engine.returnToLocalPlayer(speakerLost: true) }
    state = .connecting
    if await engine.switchPlayer(to: castPlayer, kind: .remote) {
      state = .connected(deviceName: name)
      markResumable()  // the queue just sent has a new tag
      await hooks.deactivateLocalAudio()
      return
    }
    log.error("handover to the speaker failed; ending the Cast session")
    if engine.activePlayerKind == .remote {
      await engine.switchPlayer(to: engine.localPlayer, kind: .local)
    }
    state = .idle
    hooks.endSession()
  }

  /// Why the speaker is not followed.
  private enum SpeakerOutcome {
    /// Nothing is loaded, or what plays there stopped.
    case stopped
    /// It finished what it played.
    case finished
    /// Another sender's media plays there.
    case elsewhere
    /// It said nothing within `receiverWait`.
    case silent

    /// Only a receiver with nothing playing has its session ended.
    var endsSession: Bool { self == .stopped || self == .finished }
  }

  /// The speaker is not playing our queue: the story comes back here paused and the app says
  /// so. The speaker is never told anything and nothing is loaded on it. The SDK session is
  /// ended only when nothing plays on the receiver (`.stopped`, `.finished`): the SDK stops the
  /// receiver when this phone is its last sender (`GCKSessionManager.h`), so a session whose
  /// media isn't ours (or whose state we can't read) stays connected (`isDetached`: "Connected
  /// to ..."), until the user stops casting or taps Reconnect.
  private func leaveSpeaker(_ outcome: SpeakerOutcome, _ reason: String) async {
    log.error(
      "speaker not followed: \(reason, privacy: .public); ending its session: \(outcome.endsSession, privacy: .public); the story comes back here"
    )
    let target = speaker
    castPlayer.freeze()
    resumedSession = false
    if outcome.endsSession {
      // The SDK's end of the session we end here is neither a loss nor a speaker let go.
      endAskedFor = true
    }
    await moveBackHere(speakerLost: true)
    switch outcome {
    case .stopped:
      if let name = target?.name { noteStopped(name) }
    case .finished:
      if let name = target?.name { noteFinished(name) }
    case .elsewhere:
      if let name = target?.name {
        speakerOutcomes += 1
        notice =
          "\(name) is playing something else."
          + (engine.isLoaded ? " The story is paused here." : "")
        expireLossLater()
      }
      detach(target, storyIsHere: true)
    case .silent:
      if let name = target?.name {
        notice =
          "Couldn\u{2019}t hear from \(name)."
          + (engine.isLoaded ? " The story is paused here." : "")
        expireLossLater()
      }
      detach(target, storyIsHere: false)
    }
    if outcome.endsSession {
      state = .ending
      hooks.endSession()
    }
  }

  /// The session stays open and untouched; the story is here.
  private func detach(_ target: (name: String, id: String?)?, storyIsHere: Bool) {
    isDetached = true
    hooks.speakerLeft()
    if let target { offerReconnect(target, storyIsHere: storyIsHere) }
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
    markResumable()
  }
}
