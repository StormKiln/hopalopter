import Foundation
import Testing

@testable import MWPKit

/// #149: waking the phone after a long lock shows that the speaker is still casting and where it
/// is, like any media app does. A speaker the SDK gave up (the connection broke while the app was
/// away, however long) is joined again when the app is in front, with nothing loaded, and followed
/// only while it still plays our queue. Otherwise the story is here, paused, and the app says why:
/// never silent, never Play over a speaker that still plays our story, never a load over (or a
/// pause of) another sender's media.
@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct CastRejoinTests {
  typealias Rig = CastSessionModelTests.Rig
  let e01 = "legends-s1-e01"
  let living = "living-room-id"
  let lostNotice = "Lost connection to Living Room."
  let stoppedNotice = "Living Room stopped. The story is paused here."
  let unreachableNotice = "Couldn\u{2019}t reach Living Room. It may still be playing."

  /// Casting e01, playing at 410.
  func casting(
    commandHold: Duration = .seconds(60), lostWindow: Duration = .seconds(300),
    now: @escaping @MainActor () -> Date = { Date() }
  ) async throws -> Rig {
    let rig = try await Rig(
      commandHold: commandHold, rejoinRetry: .milliseconds(10), lostWindow: lostWindow, now: now)
    await rig.playLocally(at: 300)
    await rig.send(.started(deviceName: "Living Room", deviceID: living))
    await rig.report(.playing(410), item: rig.own(e01, 1))
    return rig
  }

  /// The SDK gave the session up (the connection broke): the speaker is not told.
  func lose(_ rig: Rig) async {
    await rig.send(.suspendReported(.networkError))
    await rig.send(.suspended)
    await rig.send(.ending)
    await rig.send(.ended)
  }

  func settle(_ rig: Rig) async {
    for _ in 0..<3 {
      for _ in 0..<5 { await Task.yield() }
      await rig.h.engine.flush()
    }
  }

  func waitUntil(_ what: String, _ condition: @MainActor () -> Bool) async {
    for _ in 0..<600 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    #expect(condition(), "\(what)")
  }

  /// The SDK joined the speaker again; its (new) client holds `receiver`.
  func joined(_ rig: Rig, _ receiver: ReceiverMedia?) async {
    await rig.send(.starting)
    await rig.send(
      .started(deviceName: "Living Room", receiver: receiver, resumed: true, deviceID: living))
    await settle(rig)
  }

  /// The speaker plays on, in our queue, at `position` (what its client holds after the join).
  func speakerPlaying(_ rig: Rig, at position: Double) -> ReceiverMedia {
    rig.remote.cache(.playing(position), item: rig.own(e01, 1))
    return rig.remote.snapshot
  }

  /// Wakes the app and waits for it to ask the SDK to join the speaker.
  func wake(_ rig: Rig, starts: Int = 1) async {
    rig.model.noteAppForegrounded()
    await waitUntil("the speaker is joined again") { rig.sessionStarts.count >= starts }
  }

  // MARK: Still ours

  @Test func aLostSpeakerStillPlayingOurQueueIsJoinedAgainAndShownPlaying() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    #expect(rig.model.notice == lostNotice)
    #expect(rig.sessionStarts.isEmpty)  // not while the app is away
    let loads = rig.remote.loads.count

    await wake(rig)
    #expect(rig.sessionStarts == [living])
    #expect(rig.model.statusLine == "Reconnecting to Living Room…")
    #expect(!rig.h.engine.isPlaying)  // nothing is shown as playing until the speaker says so

    await joined(rig, speakerPlaying(rig, at: 900))

    #expect(rig.model.state == .connected(deviceName: "Living Room"))
    #expect(rig.model.statusLine == "Playing on Living Room")
    #expect(rig.model.notice == nil)
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(rig.h.engine.isPlaying)
    #expect(rig.h.engine.position == 900)
    #expect(rig.remote.loads.count == loads)  // nothing loaded on the speaker

    // Pause and Play control the speaker.
    let pauses = rig.remote.pauseCount
    await rig.h.engine.togglePlayPause()
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.remote.pauseCount == pauses + 1)
    let plays = rig.remote.playCount
    await rig.h.engine.togglePlayPause()
    #expect(rig.h.engine.isPlaying)
    #expect(rig.remote.playCount == plays + 1)
    #expect(rig.remote.loads.count == loads)
  }

  @Test func aSpeakerThatWasPausedWhileAwayIsShownPausedAtItsPlace() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    await wake(rig)
    rig.remote.cache(.paused(777), item: rig.own(e01, 1))
    await joined(rig, rig.remote.snapshot)

    #expect(rig.model.statusLine == "Playing on Living Room")
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.h.engine.position == 777)
    let plays = rig.remote.playCount
    await rig.h.engine.togglePlayPause()
    #expect(rig.h.engine.isPlaying)
    #expect(rig.remote.playCount == plays + 1)
  }

  /// The new client has no status yet: the speaker's answer is what is shown.
  @Test func theSpeakersFirstAnswerAfterTheJoinIsWhatIsShown() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    await wake(rig)
    rig.remote.forgetStatus()
    await joined(rig, rig.remote.snapshot)
    #expect(rig.model.statusLine == "Playing on Living Room")
    #expect(!rig.h.engine.isPlaying)

    rig.remote.cache(.playing(905), item: rig.own(e01, 1))
    await rig.send(
      .receiverReported(ReceiverMedia(url: nil, status: .playing(905), item: rig.own(e01, 1))))
    await settle(rig)
    #expect(rig.h.engine.isPlaying)
    #expect(rig.h.engine.position == 905)
  }

  @Test func theTimeAwayDoesNotMatter() async throws {
    let clock = HandClock()
    let rig = try await casting(now: { clock.date })
    rig.model.noteAppBackgrounded()
    clock.date += 25 * 60
    await lose(rig)  // found out at the wake, 25 minutes on
    clock.date += 5
    await wake(rig)
    await joined(rig, speakerPlaying(rig, at: 1500))
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(rig.h.engine.isPlaying)
    #expect(rig.h.engine.position == 1500)
  }

  /// With the app already in front when the loss is found out (the wake came first), the speaker
  /// is joined at once.
  @Test func aLossFoundWhileTheAppIsInFrontJoinsTheSpeakerAtOnce() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    rig.model.noteAppForegrounded()  // the wake
    await lose(rig)  // the SDK finds the connection dead a moment later
    await waitUntil("the speaker is joined again") { rig.sessionStarts == [living] }
    await joined(rig, speakerPlaying(rig, at: 600))
    #expect(rig.h.engine.isPlaying)
    #expect(rig.model.notice == nil)
  }

  /// A loss's window counts while the app is in front: a loss found while away is still joined
  /// at the wake however late.
  @Test func aLossFoundWhileAwayIsRememberedUntilTheAppIsInFront() async throws {
    let rig = try await casting(lostWindow: .milliseconds(40))
    rig.model.noteAppBackgrounded()
    await lose(rig)
    try? await Task.sleep(for: .milliseconds(200))
    #expect(rig.model.notice == lostNotice)

    await wake(rig)
    await joined(rig, speakerPlaying(rig, at: 700))
    #expect(rig.h.engine.isPlaying)
  }

  // MARK: No longer ours: the story is here, paused, and the app says so

  /// What the phone does when the speaker can't be followed: paused here, the speaker left alone,
  /// the session ended without stopping it, and a notice.
  func expectBackHerePaused(_ rig: Rig, pauses: Int, loads: Int, notice: String? = nil) async {
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.h.engine.current?.id == e01)
    #expect(rig.h.engine.isLoaded)
    #expect(rig.model.notice == (notice ?? stoppedNotice))
    #expect(rig.endSessionCalls == 1)
    #expect(rig.stopCastingCalls == 0)
    #expect(rig.remote.pauseCount == pauses, "the speaker is not told to pause")
    #expect(rig.remote.loads.count == loads, "nothing is loaded on the speaker")
    #expect(!rig.h.player.isPlaying)
    // The SDK reports the end we asked for: neither a loss nor a second notice.
    await rig.send(.ending)
    await rig.send(.ended)
    #expect(rig.model.state == .idle)
    #expect(rig.model.notice == (notice ?? stoppedNotice))
    #expect(rig.sessionStarts.count == 1)
  }

  @Test func aSpeakerPlayingAnotherSendersMediaIsLeftAloneAndTheStoryIsHerePaused() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    await wake(rig)
    let pauses = rig.remote.pauseCount
    let loads = rig.remote.loads.count
    // The same story, loaded by someone else (another nonce).
    let theirs = RemoteItem(episodeId: e01, itemId: 1, nonce: "another-senders-queue")
    await joined(
      rig, ReceiverMedia(url: nil, status: .playing(50), item: theirs))

    await expectBackHerePaused(rig, pauses: pauses, loads: loads)
    #expect(rig.remote.adoptions.isEmpty, "their media is not adopted")
    #expect(rig.model.statusLine == nil)
  }

  @Test func aSpeakerWithNothingToSayIsGivenUpAfterTheWait() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    await wake(rig)
    let pauses = rig.remote.pauseCount
    let loads = rig.remote.loads.count
    rig.remote.forgetStatus()
    await joined(rig, rig.remote.snapshot)
    #expect(rig.model.state == .connected(deviceName: "Living Room"))  // still waiting for it
    await rig.send(.receiverWaitElapsed)
    await settle(rig)

    await expectBackHerePaused(rig, pauses: pauses, loads: loads)
  }

  /// The receiver reports the end of something that isn't carried by our queue (it went idle
  /// after another app's media, or reset): not ours either.
  @Test func anIdleReceiverThatFinishedSomethingElseIsNotOurs() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    await wake(rig)
    let pauses = rig.remote.pauseCount
    let loads = rig.remote.loads.count
    await joined(
      rig, ReceiverMedia(url: nil, status: .ended, item: RemoteItem(episodeId: nil)))
    await expectBackHerePaused(rig, pauses: pauses, loads: loads)
  }

  @Test func aJoinTheSdkRefusesLeavesTheStoryHerePausedWithANotice() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    await wake(rig)
    await rig.send(.starting)
    await rig.send(.startFailed)
    await settle(rig)

    #expect(rig.model.notice == unreachableNotice)
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.endSessionCalls == 0)
    #expect(rig.sessionStarts.count == 1, "no retry loop")
    #expect(!rig.model.isRejoining)
  }

  @Test func aSpeakerThatIsNotFoundInTimeIsGivenUpWithANotice() async throws {
    let rig = try await casting(commandHold: .milliseconds(120))
    rig.startSessionResult = false  // discovery doesn't find it
    rig.model.noteAppBackgrounded()
    await lose(rig)
    rig.model.noteAppForegrounded()
    await waitUntil("it gave up") { rig.model.notice == unreachableNotice }
    #expect(rig.sessionStarts.count > 1, "retried while discovery looked")
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(!rig.h.engine.isPlaying)
    let starts = rig.sessionStarts.count
    try? await Task.sleep(for: .milliseconds(80))
    #expect(rig.sessionStarts.count == starts, "and stopped")
  }

  /// A speaker the SDK last saw idle has nothing of ours running: joining would launch its
  /// receiver application (a splash on a TV), so it is not joined.
  @Test func anIdleSpeakerIsNotJoined() async throws {
    let rig = try await casting()
    rig.speakerIdle = true
    rig.model.noteAppBackgrounded()
    await lose(rig)
    rig.model.noteAppForegrounded()
    await settle(rig)
    #expect(rig.sessionStarts.isEmpty)
    #expect(rig.model.notice == stoppedNotice)
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(!rig.h.engine.isPlaying)
  }

  // MARK: A speaker let go is said so too

  @Test(arguments: [20, 21, 104, 105, 106, 107, 108])
  func aSpeakerWhoseReceiverApplicationIsGoneIsSaidToHaveStopped(code: Int) async throws {
    let rig = try await casting()
    await rig.send(.suspendReported(.networkError))
    await rig.send(.suspended)
    await rig.send(.endReported(CastSessionEndError(code: code, isCastError: true)))
    await rig.send(.ended)
    #expect(rig.model.notice == stoppedNotice)
    rig.model.noteAppForegrounded()
    await settle(rig)
    #expect(rig.sessionStarts.isEmpty, "someone else cast, or it was told to stop: not joined")
    #expect(!rig.h.engine.isPlaying)
  }

  @Test func aSessionThatEndsWithoutAnErrorWhileCastingIsSaidToo() async throws {
    let rig = try await casting()
    await rig.send(.ending)
    await rig.send(.ended)
    #expect(rig.model.notice == stoppedNotice)
    #expect(rig.sessionStarts.isEmpty)
  }

  @Test func stoppingCastingYourselfSaysNothing() async throws {
    let rig = try await casting()
    await rig.send(.stopRequested)
    await rig.send(.ending)
    await rig.send(.ended)
    #expect(rig.model.notice == nil)
  }
}
