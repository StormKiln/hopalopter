import Foundation
import Testing

@testable import MWPKit

/// #149: the phone is locked while casting and woken later; the speaker is still playing but the
/// app showed only Play, in every view. The play state every view shows is the engine's
/// (`PlaybackEngine.isPlaying`), and while casting it only follows what the receiver reports. These
/// pin that after a wake it is read from the receiver's own media status again, whatever the
/// statuses pushed to the app before it were. The real `CastAudioPlayer` runs against
/// `FakeRemoteMedia`, as the SDK bridge would drive it.
@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct CastResumeStateTests {
  typealias Rig = CastSessionModelTests.Rig
  let e01 = "legends-s1-e01"

  /// Casting e01, playing at 410.
  func casting() async throws -> Rig {
    let rig = try await Rig()
    await rig.playLocally(at: 300)
    await rig.send(.started(deviceName: "Living Room"))
    await rig.report(.playing(410), item: rig.own(e01, 1))
    #expect(rig.h.engine.isPlaying)
    return rig
  }

  /// The app is in front again; waits until the model and the engine have handled whatever that
  /// asked for (events run in the order they were sent, so a no-op sent after it is behind it).
  func comeToTheFront(_ rig: Rig) async {
    rig.model.noteAppForegrounded()
    await rig.send(.receiverWaitElapsed)
    await rig.h.engine.flush()
  }

  /// The speaker is paused from its own controls: the app hears it.
  func pausedOnTheSpeaker(_ rig: Rig) async {
    await rig.report(.paused(420), item: rig.own(e01, 1))
    #expect(!rig.h.engine.isPlaying)
  }

  // MARK: The session resumes with a status that is out of date

  /// What the SDK's client held when the session resumed was the paused state from before the
  /// lock; the speaker has been playing again since (someone used its own controls). No status
  /// follows, since the receiver only reports changes.
  @Test func aResumeWithAnOutOfDateStatusFollowsWhatTheSpeakerReportsNow() async throws {
    let rig = try await casting()
    await pausedOnTheSpeaker(rig)
    await rig.send(.suspended)
    rig.remote.liveStatus = .playing(500)
    rig.remote.currentItem = rig.own(e01, 1)

    let stale = ReceiverMedia(url: nil, status: .paused(420), item: rig.own(e01, 1))
    await rig.send(.started(deviceName: "Living Room", receiver: stale, resumed: true))
    await rig.h.engine.flush()

    #expect(rig.h.engine.isPlaying)
    #expect(rig.h.engine.position == 500)
    #expect(rig.remote.loads.count == 1)  // adopted, never reloaded
  }

  /// The other way round: the app thinks it plays, the speaker was paused during the lock.
  @Test func aResumeWithAnOutOfDatePlayingStatusFollowsAPausedSpeaker() async throws {
    let rig = try await casting()
    await rig.send(.suspended)
    rig.remote.liveStatus = .paused(450)
    rig.remote.currentItem = rig.own(e01, 1)

    let stale = ReceiverMedia(url: nil, status: .playing(410), item: rig.own(e01, 1))
    await rig.send(.started(deviceName: "Living Room", receiver: stale, resumed: true))
    await rig.h.engine.flush()

    #expect(!rig.h.engine.isPlaying)
  }

  // MARK: The app comes to the front

  /// The statuses pushed while the app was away never reached it (the SDK's client held them, or
  /// they were dropped as from before the wake): Play showed over a speaker that plays. Coming to
  /// the front asks the receiver and follows its answer, and Pause then pauses it.
  @Test func comingToTheFrontShowsPauseOverAPlayingSpeaker() async throws {
    let rig = try await casting()
    await pausedOnTheSpeaker(rig)
    rig.model.noteAppBackgrounded()
    rig.remote.liveStatus = .playing(900)  // played again on the speaker meanwhile
    rig.remote.currentItem = rig.own(e01, 1)

    await comeToTheFront(rig)

    #expect(rig.remote.statusRequests == 1)
    #expect(rig.h.engine.isPlaying)
    #expect(rig.h.engine.position == 900)

    let pauses = rig.remote.pauseCount
    await rig.h.engine.togglePlayPause()
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.remote.pauseCount == pauses + 1)
  }

  @Test func comingToTheFrontShowsPlayOverAPausedSpeaker() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    rig.remote.liveStatus = .paused(600)
    rig.remote.currentItem = rig.own(e01, 1)

    await comeToTheFront(rig)

    #expect(!rig.h.engine.isPlaying)
    let plays = rig.remote.playCount
    await rig.h.engine.togglePlayPause()  // Play plays it on the speaker, no new load
    #expect(rig.h.engine.isPlaying)
    #expect(rig.remote.playCount == plays + 1)
    #expect(rig.remote.loads.count == 1)
  }

  /// A reconnecting session says nothing about the speaker yet: the resume adopts its status.
  @Test func comingToTheFrontWhileReconnectingAsksNothing() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await rig.send(.suspended)
    rig.remote.liveStatus = .paused(600)

    await comeToTheFront(rig)

    #expect(rig.remote.statusRequests == 0)
    #expect(rig.h.engine.isPlaying)  // unchanged until the session resumes
  }

  @Test func comingToTheFrontWithNothingCastingAsksNothing() async throws {
    let rig = try await Rig()
    await rig.playLocally(at: 300)
    await comeToTheFront(rig)
    #expect(rig.remote.statusRequests == 0)
    #expect(rig.h.engine.isPlaying)
  }

  /// A receiver with nothing to say (no status yet, idle) leaves the phone as it was.
  @Test func comingToTheFrontWithNoStatusLeavesTheStateAlone() async throws {
    let rig = try await casting()
    rig.remote.liveStatus = nil
    await comeToTheFront(rig)
    #expect(rig.remote.statusRequests == 1)
    #expect(rig.h.engine.isPlaying)
  }

  /// The receiver is on a later story of our queue than the phone knows: the same catch-up as a
  /// pushed status does (the story it finished is credited once).
  @Test func comingToTheFrontFollowsTheSpeakerOntoTheNextStory() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    rig.remote.liveStatus = .playing(30)
    rig.remote.currentItem = rig.own("legends-s1-e02", 2)

    await comeToTheFront(rig)

    #expect(rig.h.engine.current?.id == "legends-s1-e02")
    #expect(rig.h.engine.isPlaying)
  }

  // MARK: A command's own answer still wins

  /// Pause was just pressed on the phone and the SDK's status is still the playing one from before
  /// it: that is not the speaker playing again.
  @Test func aStatusFromBeforeOurOwnPauseDoesNotUndoIt() async throws {
    let rig = try await casting()
    await rig.h.engine.pause()
    #expect(!rig.h.engine.isPlaying)
    rig.remote.liveStatus = .playing(411)  // the SDK has not heard the pause's result yet
    rig.remote.currentItem = rig.own(e01, 1)

    await comeToTheFront(rig)
    #expect(!rig.h.engine.isPlaying)
  }

  // MARK: Every state the phone and the speaker can disagree in

  @Test(arguments: [true, false], [true, false])
  func afterAWakeThePhoneShowsWhatTheSpeakerDoes(phonePlays: Bool, speakerPlays: Bool)
    async throws
  {
    let rig = try await casting()
    if !phonePlays { await pausedOnTheSpeaker(rig) }
    rig.model.noteAppBackgrounded()
    rig.remote.liveStatus = speakerPlays ? .playing(700) : .paused(700)
    rig.remote.currentItem = rig.own(e01, 1)

    await comeToTheFront(rig)

    #expect(rig.h.engine.isPlaying == speakerPlays)
  }
}

/// `CastAudioPlayer.resync()` on its own: what it asks the receiver and what it tells the engine.
@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct CastResyncPlayerTests {
  let story = audioCDN.url(for: "legends/s1/e01.m4a")
  let meta = AudioItemMetadata(
    title: "Pumpkin", subtitle: "Legends, season 1", artworkURL: nil, episodeId: "e1")

  func loaded() async throws -> (CastAudioPlayer, FakeRemoteMedia, EventLog) {
    let remote = FakeRemoteMedia()
    let player = CastAudioPlayer(remote: remote, ticker: ManualTicker())
    let log = EventLog()
    try await player.load(story, startAt: 0, metadata: meta, onEvent: log.sink)
    remote.report(.paused(0))  // the load's own status
    log.events = []
    return (player, remote, log)
  }

  @Test func tellsTheEngineTheReceiversStateEvenWhenThePlayerThoughtItAlreadyHadIt() async throws {
    let (player, remote, log) = try await loaded()
    player.play()
    remote.report(.playing(5))
    log.events = []  // the engine was told; it has since lost the state

    remote.liveStatus = .playing(60)
    player.resync()
    #expect(remote.statusRequests == 1)
    #expect(log.events.contains(.playState(true)))
    #expect(log.events.contains(.time(60)))

    log.events = []
    remote.liveStatus = .paused(61)
    player.resync()
    #expect(log.events.contains(.playState(false)))
  }

  @Test func doesNothingWhileFrozenOrBeforeALoad() async throws {
    let remote = FakeRemoteMedia()
    let player = CastAudioPlayer(remote: remote, ticker: ManualTicker())
    remote.liveStatus = .playing(60)
    player.resync()
    #expect(remote.statusRequests == 0)

    let (frozen, frozenRemote, log) = try await loaded()
    frozen.freeze()
    frozenRemote.liveStatus = .playing(60)
    frozen.resync()
    #expect(frozenRemote.statusRequests == 0)
    #expect(log.events.isEmpty)
  }

  /// The SDK's status can be the one from before a command of ours reached the receiver.
  @Test func aCommandWaitingForItsAnswerStillWins() async throws {
    let (player, remote, log) = try await loaded()
    player.play()
    log.events = []
    remote.liveStatus = .paused(0)  // from before the play
    player.resync()
    #expect(!log.events.contains(.playState(false)))

    remote.report(.playing(1))  // the receiver confirms
    log.events = []
    player.pause()
    remote.liveStatus = .playing(2)  // from before the pause
    player.resync()
    #expect(!log.events.contains(.playState(true)))
  }

  /// Only a playing or a paused receiver is followed: an ended or failed snapshot is for the
  /// statuses pushed to act on (it would end a story from a status the SDK merely held).
  @Test func anEndedOrFailedOrBufferingSnapshotIsLeftToThePushedStatuses() async throws {
    let (player, remote, log) = try await loaded()
    for status in [RemoteStatus.ended, .failed("boom"), .buffering, .itemFinished] {
      remote.liveStatus = status
      player.resync()
    }
    #expect(remote.statusRequests == 4)  // it still asked: the answer is pushed
    #expect(log.events.isEmpty)
  }

  @Test func noStatusFromTheSDKStillAsksTheReceiver() async throws {
    let (player, remote, log) = try await loaded()
    remote.liveStatus = nil
    player.resync()
    #expect(remote.statusRequests == 1)
    #expect(log.events.isEmpty)
  }
}
