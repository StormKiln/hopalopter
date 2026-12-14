import Foundation
import Testing

@testable import MWPKit

/// #149: the phone is locked while casting and woken later; the speaker is still playing but the
/// app showed only Play, in every view. The play state every view shows is the engine's
/// (`PlaybackEngine.isPlaying`), and while casting it only follows what the receiver reports. These
/// pin that after a wake or a resume it is read from the receiver again, whatever the statuses
/// pushed to the app before it were. The real `CastAudioPlayer` runs against `FakeRemoteMedia`,
/// which holds the SDK client's cached status as the SDK does (the app is told of a change only
/// when a status is pushed) and answers a request for the status by pushing it later.
@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct CastResumeStateTests {
  typealias Rig = CastSessionModelTests.Rig
  let e01 = "legends-s1-e01"
  let e02 = "legends-s1-e02"
  let living = "living-room-id"

  /// Casting e01, playing at 410.
  func casting() async throws -> Rig {
    let rig = try await Rig()
    await rig.playLocally(at: 300)
    await rig.send(.started(deviceName: "Living Room", deviceID: living))
    await rig.report(.playing(410), item: rig.own(e01, 1))
    #expect(rig.h.engine.isPlaying)
    return rig
  }

  /// Lets what the SDK pushes later (the answer to a request) and the engine's queue run.
  func settle(_ rig: Rig) async {
    for _ in 0..<3 {
      for _ in 0..<5 { await Task.yield() }
      await rig.h.engine.flush()
    }
  }

  /// The speaker is paused from its own controls: the app hears it.
  func pausedOnTheSpeaker(_ rig: Rig) async {
    await rig.report(.paused(420), item: rig.own(e01, 1))
    #expect(!rig.h.engine.isPlaying)
  }

  /// The SDK drops the session and resumes it with a new client that knows nothing yet.
  func suspendAndResume(
    _ rig: Rig, receiver: ReceiverMedia?, resumed: Bool = true
  ) async {
    await rig.send(.suspended)
    await rig.send(.starting)
    await rig.send(
      .started(deviceName: "Living Room", receiver: receiver, resumed: resumed, deviceID: living))
    await settle(rig)
  }

  // MARK: The session resumes

  /// The new client has no status yet; the receiver's answer is the first the app hears, and it
  /// is playing (nothing reloaded, the place is the receiver's).
  @Test func aResumeWithNoStatusYetFollowsTheSpeakerWhenItAnswers() async throws {
    let rig = try await casting()
    await pausedOnTheSpeaker(rig)
    await rig.send(.suspended)
    rig.remote.forgetStatus()
    await rig.send(.starting)
    await rig.send(
      .started(deviceName: "Living Room", receiver: rig.remote.snapshot, resumed: true))
    #expect(rig.model.state == .connected(deviceName: "Living Room"))
    #expect(rig.remote.loads.count == 1)  // waits for the receiver rather than reload

    rig.remote.cache(.playing(500), item: rig.own(e01, 1))
    await rig.send(
      .receiverReported(
        ReceiverMedia(url: nil, status: .playing(500), item: rig.own(e01, 1))))
    await settle(rig)

    #expect(rig.h.engine.isPlaying)
    #expect(rig.h.engine.position == 500)
    #expect(rig.remote.loads.count == 1)
    #expect(rig.model.notice == nil)
  }

  /// The client resumed holding the status from before the drop (paused); the speaker has been
  /// playing again since, and no status was pushed. The snapshot is what the client holds, and
  /// the receiver is asked again.
  @Test func aResumeWithAnOutOfDateStatusFollowsWhatTheSpeakerSaysWhenAsked() async throws {
    let rig = try await casting()
    await pausedOnTheSpeaker(rig)
    await rig.send(.suspended)
    let stale = rig.remote.snapshot  // what the client holds when the session resumes
    #expect(stale.status == .paused(420))
    // The receiver plays again; the client learns it only from the answer it is asked for.
    rig.remote.cache(.playing(500), item: rig.own(e01, 1))
    rig.remote.answersStatusRequests = true
    await rig.send(.starting)
    await rig.send(
      .started(deviceName: "Living Room", receiver: stale, resumed: true), clientHoldsIt: false)
    await settle(rig)

    #expect(rig.remote.statusRequests >= 1)
    #expect(rig.h.engine.isPlaying)
    #expect(rig.h.engine.position == 500)
    #expect(rig.remote.loads.count == 1)  // adopted, never reloaded
  }

  @Test func aResumeWithAnOutOfDatePlayingStatusFollowsAPausedSpeaker() async throws {
    let rig = try await casting()
    await rig.send(.suspended)
    let stale = rig.remote.snapshot
    #expect(stale.status == .playing(410))
    rig.remote.cache(.paused(450), item: rig.own(e01, 1))
    await rig.send(.starting)
    await rig.send(
      .started(deviceName: "Living Room", receiver: stale, resumed: true), clientHoldsIt: false)
    await settle(rig)

    #expect(!rig.h.engine.isPlaying)
    #expect(rig.h.engine.position == 450)  // told once: a paused speaker ticks no more
  }

  /// Ordinary resume: the snapshot is right, nothing changes and nothing flickers.
  @Test func aResumeWithACurrentStatusKeepsPlaying() async throws {
    let rig = try await casting()
    await suspendAndResume(rig, receiver: rig.remote.snapshot)
    #expect(rig.h.engine.isPlaying)
    #expect(rig.remote.loads.count == 1)
    let pauses = rig.remote.pauseCount
    await rig.h.engine.togglePlayPause()  // Pause pauses the speaker
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.remote.pauseCount == pauses + 1)
  }

  // MARK: The app comes to the front on a live session

  /// Whatever the receiver did while the app was away unheard, the phone shows it after the
  /// wake, for each combination of what the phone thinks and what the speaker does.
  @Test(arguments: [true, false], [true, false])
  func afterAWakeThePhoneShowsWhatTheSpeakerDoes(phonePlays: Bool, speakerPlays: Bool)
    async throws
  {
    let rig = try await casting()
    if !phonePlays { await pausedOnTheSpeaker(rig) }
    rig.model.noteAppBackgrounded()
    rig.remote.cache(speakerPlays ? .playing(700) : .paused(700), item: rig.own(e01, 1))

    rig.model.noteAppForegrounded()
    await settle(rig)

    #expect(rig.remote.statusRequests == 1)
    #expect(rig.h.engine.isPlaying == speakerPlays)
    #expect(rig.h.engine.position == 700)
    #expect(rig.remote.loads.count == 1)
  }

  @Test func pauseAfterAWakePausesThePlayingSpeaker() async throws {
    let rig = try await casting()
    await pausedOnTheSpeaker(rig)
    rig.remote.cache(.playing(900), item: rig.own(e01, 1))
    rig.model.noteAppForegrounded()
    await settle(rig)
    #expect(rig.h.engine.isPlaying)

    let pauses = rig.remote.pauseCount
    await rig.h.engine.togglePlayPause()
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.remote.pauseCount == pauses + 1)
  }

  @Test func playAfterAWakePlaysThePausedSpeakerWithoutLoading() async throws {
    let rig = try await casting()
    rig.remote.cache(.paused(600), item: rig.own(e01, 1))
    rig.model.noteAppForegrounded()
    await settle(rig)
    #expect(!rig.h.engine.isPlaying)

    let plays = rig.remote.playCount
    await rig.h.engine.togglePlayPause()
    #expect(rig.h.engine.isPlaying)
    #expect(rig.remote.playCount == plays + 1)
    #expect(rig.remote.loads.count == 1)
  }

  /// The reviewer's race: Pause was tapped, queued in the engine, and the app came to the front
  /// before it ran, while the SDK still held the playing status. The receiver then reports the
  /// pause. The phone ends paused, never flipped back to playing by the wake's read.
  @Test func aPauseQueuedAsTheAppComesToTheFrontIsNotUndone() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    let pause = Task { @MainActor in await rig.h.engine.pause() }
    rig.model.noteAppForegrounded()
    await pause.value
    await settle(rig)
    await rig.report(.paused(412), item: rig.own(e01, 1))
    await settle(rig)
    #expect(!rig.h.engine.isPlaying)

    // The same with Play queued over a paused speaker.
    let other = try await casting()
    await pausedOnTheSpeaker(other)
    other.model.noteAppBackgrounded()
    let play = Task { @MainActor in await other.h.engine.resume() }
    other.model.noteAppForegrounded()
    await play.value
    await settle(other)
    await other.report(.playing(430), item: other.own(e01, 1))
    await settle(other)
    #expect(other.h.engine.isPlaying)
  }

  /// A reconnecting session says nothing yet: the SDK's resume reads the receiver.
  @Test func comingToTheFrontWhileReconnectingAsksNothing() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await rig.send(.suspended)
    rig.remote.cache(.paused(600), item: rig.own(e01, 1))

    rig.model.noteAppForegrounded()
    await settle(rig)

    #expect(rig.remote.statusRequests == 0)
    #expect(rig.h.engine.isPlaying)  // unchanged until the session resumes
    #expect(rig.model.statusLine == "Reconnecting to Living Room…")

    // It resumes: the receiver's state is what the phone shows.
    await rig.send(.starting)
    await rig.send(
      .started(
        deviceName: "Living Room", receiver: rig.remote.snapshot, resumed: true, deviceID: living))
    await settle(rig)
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.model.statusLine == "Playing on Living Room")
  }

  @Test func comingToTheFrontWithNothingCastingAsksNothing() async throws {
    let rig = try await Rig()
    await rig.playLocally(at: 300)
    rig.model.noteAppForegrounded()
    await settle(rig)
    #expect(rig.remote.statusRequests == 0)
    #expect(rig.h.engine.isPlaying)
  }

  /// The SDK holds no status (a new client): the phone stays as it was and the receiver is asked.
  @Test func comingToTheFrontWithNoStatusLeavesTheStateAlone() async throws {
    let rig = try await casting()
    rig.remote.forgetStatus()
    rig.model.noteAppForegrounded()
    await settle(rig)
    #expect(rig.remote.statusRequests == 1)
    #expect(rig.h.engine.isPlaying)
  }

  /// A status of another queue (another sender's) is not ours to follow.
  @Test func aStatusOfAnotherQueueIsNotFollowedAtAWake() async throws {
    let rig = try await casting()
    // The bridge gives no live status for a queue that isn't ours: nil, as on a fresh client.
    rig.remote.forgetStatus()
    rig.model.noteAppForegrounded()
    await settle(rig)
    #expect(rig.h.engine.isPlaying)
    #expect(rig.h.engine.current?.id == e01)
  }

  /// The receiver is on a later story of our queue than the phone knows.
  @Test func comingToTheFrontFollowsTheSpeakerOntoTheNextStory() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    rig.remote.cache(.playing(30), item: rig.own(e02, 2))

    rig.model.noteAppForegrounded()
    await settle(rig)

    #expect(rig.h.engine.current?.id == e02)
    #expect(rig.h.engine.isPlaying)
    #expect(rig.remote.loads.count == 1)
  }

  /// The SDK's status can be the one from before a command of ours reached the receiver.
  @Test func aStatusFromBeforeOurOwnPauseDoesNotUndoIt() async throws {
    let rig = try await casting()
    await rig.h.engine.pause()
    #expect(!rig.h.engine.isPlaying)
    rig.remote.cache(.playing(411), item: rig.own(e01, 1))  // the SDK has not heard the result

    rig.model.noteAppForegrounded()
    await settle(rig)
    #expect(!rig.h.engine.isPlaying)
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

  @Test func followsTheReceiversChangesAndTellsOnlyChanges() async throws {
    let (player, remote, log) = try await loaded()
    player.play()
    remote.report(.playing(5))
    log.events = []  // the engine was told; it has since lost the state

    remote.cache(.playing(60), item: remote.ours())
    player.resync()
    #expect(remote.statusRequests == 1)
    #expect(log.events.contains(.time(60)))
    // The player already told the engine it plays: only a change is passed on (a Pause queued
    // in the engine behind this call must not be undone by it).
    #expect(!log.events.contains(.playState(true)))

    log.events = []
    remote.cache(.paused(61), item: remote.ours())
    player.resync()
    #expect(log.events.contains(.playState(false)))
    #expect(log.events.contains(.time(61)))
  }

  @Test func doesNothingWhileFrozenOrBeforeALoad() async throws {
    let remote = FakeRemoteMedia()
    let player = CastAudioPlayer(remote: remote, ticker: ManualTicker())
    remote.cache(.playing(60))
    player.resync()
    #expect(remote.statusRequests == 0)

    let (frozen, frozenRemote, log) = try await loaded()
    frozen.freeze()
    frozenRemote.cache(.playing(60))
    frozen.resync()
    #expect(frozenRemote.statusRequests == 0)
    #expect(log.events.isEmpty)
  }

  /// The SDK's status can be the one from before a command of ours reached the receiver.
  @Test func aCommandWaitingForItsAnswerStillWins() async throws {
    let (player, remote, log) = try await loaded()
    player.play()
    log.events = []
    remote.cache(.paused(0))  // from before the play
    player.resync()
    #expect(!log.events.contains(.playState(false)))

    remote.report(.playing(1))  // the receiver confirms
    log.events = []
    player.pause()
    remote.cache(.playing(2))  // from before the pause
    player.resync()
    #expect(!log.events.contains(.playState(true)))
  }

  /// Only a playing or a paused receiver is followed: an ended or failed snapshot is for the
  /// statuses pushed to act on (it would end a story from a status the SDK merely held).
  @Test func anEndedOrFailedOrBufferingSnapshotIsLeftToThePushedStatuses() async throws {
    let (player, remote, log) = try await loaded()
    for status in [RemoteStatus.ended, .failed("boom"), .buffering, .itemFinished] {
      remote.cache(status)
      player.resync()
    }
    #expect(remote.statusRequests == 4)  // it still asked: the answer is pushed
    #expect(log.events.isEmpty)
  }

  @Test func noStatusFromTheSDKStillAsksTheReceiver() async throws {
    let (player, remote, log) = try await loaded()
    remote.forgetStatus()
    player.resync()
    #expect(remote.statusRequests == 1)
    #expect(log.events.isEmpty)
  }
}
