import Foundation
import Testing

@testable import MWPKit

/// #149: waking the phone after a long lock shows that the speaker is still casting and where it
/// is, like any media app does, but only when that is safe for whoever else uses the speaker:
/// - the SDK's own resume is always followed;
/// - a speaker the SDK gave up is joined again by the app on its own only when discovery has seen
///   it again since the wake, it is busy, and its status text is the one recorded while our session
///   was connected (our application is what runs there). Anything else (not seen yet, idle, busy
///   with something else, unknown) is not joined: the story is here, paused, with a notice and a
///   Reconnect offer, and a tap on it (or Play) is the consent to join;
/// - joining never loads anything; only our own queue (its nonce) is followed;
/// - a session whose media is not ours is never ended (the SDK stops the receiver when the last
///   sender ends: `GCKSessionManager.h`); it is left alone, and nothing is paused, loaded or
///   adopted on it.
@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct CastRejoinTests {
  typealias Rig = CastSessionModelTests.Rig
  let e01 = "legends-s1-e01"
  let living = "living-room-id"
  let recorded = "Casting"
  let lostNotice = "Lost connection to Living Room."
  let stoppedNotice = "Living Room stopped. The story is paused here."
  let finishedNotice = "Living Room finished. The story is paused here."
  let elsewhereNotice = "Living Room is playing something else. The story is paused here."
  let silentNotice = "Couldn\u{2019}t hear from Living Room. The story is paused here."
  let unreachableNotice = "Couldn\u{2019}t reach Living Room. It may still be playing."

  /// Casting e01, playing at 410; the speaker's status text while connected is `recorded`.
  func casting(
    commandHold: Duration = .seconds(60), lostWindow: Duration = .seconds(300),
    receiverWait: Duration = .seconds(60), now: @escaping @MainActor () -> Date = { Date() }
  ) async throws -> Rig {
    let rig = try await Rig(
      receiverWait: receiverWait, commandHold: commandHold, rejoinRetry: .milliseconds(10),
      lostWindow: lostWindow, now: now)
    await rig.playLocally(at: 300)
    await rig.send(.started(deviceName: "Living Room", deviceID: living))
    await rig.report(.playing(410), item: rig.own(e01, 1))
    rig.model.recordSpeakerStatusText(recorded)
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

  /// Discovery saw the speaker `after` this wake (a minute on, so it is after it).
  func seen(
    _ rig: Rig, idle: Bool = false, busy: Bool = true, text: String? = "Casting",
    secondsAfterWake: Double = 60
  ) {
    rig.sighting = SpeakerSighting(
      at: Date().addingTimeInterval(secondsAfterWake), isIdle: idle, isBusy: busy,
      statusText: text)
  }

  /// The speaker as our application leaves it: busy, with the status text we recorded.
  func seenAsOurs(_ rig: Rig) { seen(rig, text: recorded) }

  /// The SDK joined the speaker again; its (new) client holds `receiver`.
  func joined(_ rig: Rig, _ receiver: ReceiverMedia?, resumed: Bool = true) async {
    await rig.send(.starting)
    await rig.send(
      .started(deviceName: "Living Room", receiver: receiver, resumed: resumed, deviceID: living))
    await settle(rig)
  }

  func speakerPlaying(_ rig: Rig, at position: Double) -> ReceiverMedia {
    rig.remote.cache(.playing(position), item: rig.own(e01, 1))
    return rig.remote.snapshot
  }

  /// Another sender's media of the same story on the speaker.
  var theirs: RemoteItem { RemoteItem(episodeId: e01, itemId: 1, nonce: "another-senders-queue") }

  func wake(_ rig: Rig) { rig.model.noteAppForegrounded() }

  func waitForJoin(_ rig: Rig) async {
    await waitUntil("the speaker is joined again") { rig.sessionStarts.count >= 1 }
  }

  // MARK: Joined on its own: what we recorded is what runs there

  @Test func aLostSpeakerThatLooksLikeOursIsJoinedAgainAndShownPlaying() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    #expect(rig.model.notice == lostNotice)
    #expect(rig.sessionStarts.isEmpty)  // not while the app is away
    let loads = rig.remote.loads.count

    seenAsOurs(rig)
    wake(rig)
    await waitForJoin(rig)
    #expect(rig.sessionStarts == [living])
    #expect(rig.model.statusLine == "Reconnecting to Living Room…")
    #expect(!rig.h.engine.isPlaying)

    await joined(rig, speakerPlaying(rig, at: 900))

    #expect(rig.model.statusLine == "Playing on Living Room")
    #expect(rig.model.notice == nil)
    #expect(rig.model.reconnectOffer == nil)
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(rig.h.engine.isPlaying)
    #expect(rig.h.engine.position == 900)
    #expect(rig.remote.loads.count == loads)  // nothing loaded on the speaker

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
    seenAsOurs(rig)
    wake(rig)
    await waitForJoin(rig)
    rig.remote.cache(.paused(777), item: rig.own(e01, 1))
    await joined(rig, rig.remote.snapshot)

    #expect(rig.model.statusLine == "Playing on Living Room")
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.h.engine.position == 777)
    let plays = rig.remote.playCount
    await rig.h.engine.togglePlayPause()
    #expect(rig.h.engine.isPlaying)
    #expect(rig.remote.playCount == plays + 1)
  }

  @Test func theSpeakersFirstAnswerAfterTheJoinIsWhatIsShown() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    seenAsOurs(rig)
    wake(rig)
    await waitForJoin(rig)
    rig.remote.forgetStatus()
    await joined(rig, rig.remote.snapshot)
    #expect(rig.model.statusLine == "Reconnecting to Living Room…")  // waiting for it
    #expect(!rig.h.engine.isPlaying)

    rig.remote.cache(.playing(905), item: rig.own(e01, 1))
    await rig.send(
      .receiverReported(ReceiverMedia(url: nil, status: .playing(905), item: rig.own(e01, 1))))
    await settle(rig)
    #expect(rig.model.statusLine == "Playing on Living Room")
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
    rig.sighting = SpeakerSighting(
      at: clock.date + 10, isIdle: false, isBusy: true, statusText: recorded)
    wake(rig)
    await waitForJoin(rig)
    await joined(rig, speakerPlaying(rig, at: 1500))
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(rig.h.engine.isPlaying)
    #expect(rig.h.engine.position == 1500)
  }

  @Test func aLossFoundWhileTheAppIsInFrontJoinsTheSpeakerAtOnce() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    wake(rig)
    seenAsOurs(rig)
    await lose(rig)  // the SDK finds the connection dead a moment later
    await waitUntil("the speaker is joined again") { rig.sessionStarts == [living] }
    await joined(rig, speakerPlaying(rig, at: 600))
    #expect(rig.h.engine.isPlaying)
    #expect(rig.model.notice == nil)
  }

  /// A loss's window counts while the app is in front: a loss found while away is still there at
  /// the wake however late, and its notice expires from the wake on (re-armed on every wake).
  @Test func aLossFoundWhileAwayIsRememberedAndItsNoticeExpiresFromTheWake() async throws {
    let rig = try await casting(lostWindow: .milliseconds(60))
    rig.model.noteAppBackgrounded()
    await lose(rig)
    try? await Task.sleep(for: .milliseconds(250))
    #expect(rig.model.notice == lostNotice, "not while the app is away")

    seen(rig, text: nil)  // unknown, not joined: the notice only expires
    wake(rig)
    await waitUntil("the notice expires after the wake") { rig.model.notice == nil }
    #expect(rig.model.reconnectOffer == nil)
    #expect(rig.sessionStarts.isEmpty)
  }

  // MARK: Not joined on its own: the story is here, paused, and a tap is the consent

  /// Not seen since the wake (discovery has not re-scanned it, or what it holds is older): its
  /// status is not known to be current.
  @Test(arguments: [nil, -60.0])
  func aSpeakerNotSeenSinceTheWakeIsNotJoined(secondsAfterWake: Double?) async throws {
    let rig = try await casting(commandHold: .milliseconds(150))
    rig.model.noteAppBackgrounded()
    await lose(rig)
    if let secondsAfterWake {
      seen(rig, text: recorded, secondsAfterWake: secondsAfterWake)
    }
    wake(rig)
    try? await Task.sleep(for: .milliseconds(400))
    #expect(rig.sessionStarts.isEmpty)
    #expect(rig.model.notice == lostNotice)
    #expect(rig.model.reconnectOffer == "Living Room")
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(!rig.h.engine.isPlaying)
  }

  @Test func aSpeakerSeenLateEnoughIsJoinedWhenItAppears() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    wake(rig)
    try? await Task.sleep(for: .milliseconds(60))
    #expect(rig.sessionStarts.isEmpty)  // waiting for discovery
    seenAsOurs(rig)
    await waitForJoin(rig)
    #expect(rig.sessionStarts == [living])
  }

  /// Busy with a status text that differs from the one we recorded is not proof it is another
  /// application's: our own text may change with the story. Until that is known it is an unknown
  /// verdict like any other (offer, and Play asks), never "left alone" for good.
  @Test func aDifferentStatusTextIsOnlyUnknown() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    seen(rig, busy: true, text: "YouTube")
    wake(rig)
    await settle(rig)
    #expect(rig.sessionStarts.isEmpty, "joining would launch our receiver over theirs")
    #expect(rig.model.notice == lostNotice)
    #expect(rig.model.reconnectOffer == "Living Room")
    #expect(rig.h.engine.activePlayerKind == .local)

    let play = Task {
      await rig.h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    }
    await waitUntil("Play asks") { rig.model.question != nil }
    #expect(rig.sessionStarts.isEmpty, "Play is not consent to replace what runs there")
    #expect(rig.model.question?.reconnectReplaces == true)
    rig.model.answer(.cancel)
    #expect(await play.value == false)
    #expect(!rig.h.player.isPlaying)
    #expect(!rig.receiverStopped)
  }

  /// A status we can't read is not a verdict that ours runs there: a command that starts playback
  /// (Play, Next, the lock screen's) neither plays on the phone nor starts a session on its own:
  /// it asks, and only the user's answer does either.
  @Test(arguments: [(nil, true), ("Casting", false), ("YouTube", true)])
  func aCommandNeverJoinsASpeakerWeCantRead(text: String?, busy: Bool) async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    seen(rig, busy: busy, text: text)
    wake(rig)
    await settle(rig)
    let play = Task {
      await rig.h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    }
    await waitUntil("Play asks") { rig.model.question != nil }
    #expect(rig.sessionStarts.isEmpty, "Play is not the confirmed question")
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.model.reconnectOffer == "Living Room")
    #expect(!rig.receiverStopped)

    rig.model.answer(.reconnect)  // the answer is the consent
    await waitForJoin(rig)
    #expect(rig.sessionStarts == [living])
    await joined(rig, speakerPlaying(rig, at: 1200))
    #expect(await play.value)
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(!rig.h.player.isPlaying)
  }

  /// Discovery hasn't answered when the command comes (a lock-screen Next): it waits for the
  /// hold, then is dropped, with the offer for the next wake.
  @Test func aLockScreenCommandBeforeAnySightingWaitsThenIsDropped() async throws {
    let rig = try await casting(commandHold: .milliseconds(150))
    rig.model.noteAppBackgrounded()
    await lose(rig)
    await rig.h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    await settle(rig)
    #expect(rig.sessionStarts.isEmpty)
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(!rig.h.engine.isPlaying, "never on the phone by itself")
    #expect(rig.model.question == nil, "nobody is looking")
    #expect(rig.model.reconnectOffer == "Living Room")
  }

  /// Idle: nothing of ours runs there and the app has said the story is here, so Play plays here.
  @Test func playAfterAnIdleSpeakerPlaysHereWithoutAJoin() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    seen(rig, idle: true, busy: false, text: nil)
    wake(rig)
    await settle(rig)
    await rig.h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    await settle(rig)
    #expect(rig.sessionStarts.isEmpty)
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(rig.h.engine.isPlaying)
  }

  /// A status we can't read (busy without a text, or neither busy nor idle): unknown, so a join
  /// is offered, with the honest question, and nothing is started on its own.
  @Test(arguments: [(nil, true), ("Casting", false), ("YouTube", true)])
  func aSpeakerWeCantReadIsOfferedNotJoined(text: String?, busy: Bool) async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    seen(rig, busy: busy, text: text)
    wake(rig)
    await settle(rig)
    try? await Task.sleep(for: .milliseconds(80))
    #expect(rig.sessionStarts.isEmpty, "joining would launch our receiver over theirs")
    #expect(rig.model.notice == lostNotice)
    #expect(rig.model.reconnectOffer == "Living Room")
    #expect(rig.model.reconnectReplacesWhatPlays)
    #expect(rig.rescans == 1)
    #expect(rig.rescanDones == 1, "the active scan is over once the verdict is settled")
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(!rig.h.engine.isPlaying)
    #expect(!rig.receiverStopped)
  }

  /// Idle: nothing runs there, so nothing is joined (starting a session would launch the receiver
  /// application, a splash on a TV), and there is nothing to reconnect to.
  @Test func anIdleSpeakerIsNotJoinedAndNothingIsOffered() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    seen(rig, idle: true, busy: false, text: nil)
    wake(rig)
    await settle(rig)
    #expect(rig.sessionStarts.isEmpty)
    #expect(rig.model.notice == stoppedNotice)
    #expect(rig.model.reconnectOffer == nil)
    #expect(rig.h.engine.activePlayerKind == .local)
  }

  /// A tap on Reconnect is consent, as the Cast button is: the speaker is joined without
  /// loading anything and our queue followed.
  @Test func tappingReconnectJoinsAndFollowsOurQueue() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    seen(rig, text: nil)  // unknown: offered
    wake(rig)
    await settle(rig)
    #expect(rig.sessionStarts.isEmpty)
    #expect(rig.model.reconnectOffer == "Living Room")
    let loads = rig.remote.loads.count

    await rig.send(.reconnectRequested)
    await waitForJoin(rig)
    #expect(rig.sessionStarts == [living])
    await joined(rig, speakerPlaying(rig, at: 1200))

    #expect(rig.model.statusLine == "Playing on Living Room")
    #expect(rig.model.reconnectOffer == nil)
    #expect(rig.h.engine.isPlaying)
    #expect(rig.h.engine.position == 1200)
    #expect(rig.remote.loads.count == loads)
  }

  /// The tap finds someone else's media there: left connected and untouched, never ended.
  @Test func tappingReconnectOntoAnotherSendersMediaLeavesItAloneAndConnected() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    wake(rig)
    await settle(rig)
    let pauses = rig.remote.pauseCount
    let loads = rig.remote.loads.count

    await rig.send(.reconnectRequested)
    await waitForJoin(rig)
    rig.remote.cache(.playing(50), item: theirs)
    await joined(rig, rig.remote.snapshot)
    expectLeftAlone(rig, pauses: pauses, loads: loads, notice: elsewhereNotice)
  }

  // MARK: A session whose media is not ours is never ended, nothing is sent to it

  /// The phone has the story paused; the session is left open and untouched (ending it would
  /// stop the receiver when this phone is the last sender, whatever it plays).
  func expectLeftAlone(_ rig: Rig, pauses: Int, loads: Int, notice: String) {
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.h.engine.current?.id == e01)
    #expect(rig.h.engine.isLoaded)
    #expect(rig.model.notice == notice)
    #expect(rig.endSessionCalls == 0, "a session that isn't ours to stop is not ended")
    #expect(rig.stopCastingCalls == 0)
    #expect(!rig.receiverStopped, "the receiver keeps playing")
    #expect(rig.remote.pauseCount == pauses, "the speaker is not told to pause")
    #expect(rig.remote.loads.count == loads, "nothing is loaded on the speaker")
    #expect(rig.remote.adoptions.isEmpty, "their media is not adopted")
    #expect(rig.model.isDetached)
    #expect(rig.speakerLefts == 1, "the volume of a speaker we left is gone")
    #expect(!rig.model.canMoveStory, "Move is not offered for a speaker we left")
    #expect(rig.model.statusLine == "Connected to Living Room")
    #expect(!rig.h.player.isPlaying)
  }

  @Test func aJoinedSpeakerPlayingAnotherSendersMediaIsLeftAloneAndConnected() async throws {
    let rig = try await casting()
    rig.otherSenders = 0  // the worst case: this phone is the only sender
    rig.model.noteAppBackgrounded()
    await lose(rig)
    seenAsOurs(rig)
    wake(rig)
    await waitForJoin(rig)
    let pauses = rig.remote.pauseCount
    let loads = rig.remote.loads.count
    rig.remote.cache(.playing(50), item: theirs)
    await joined(rig, rig.remote.snapshot)
    expectLeftAlone(rig, pauses: pauses, loads: loads, notice: elsewhereNotice)

    // Later session events never load on it either: it was not started by the user.
    await rig.send(.suspended)
    await rig.send(.starting)
    await rig.send(
      .started(
        deviceName: "Living Room", receiver: rig.remote.snapshot, resumed: true, deviceID: living))
    await settle(rig)
    #expect(rig.remote.loads.count == loads)
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(!rig.receiverStopped)

    // Stop casting is the user's own word; it leaves the session, and asks nothing of the
    // receiver (the SDK may still stop it when this phone is its only sender).
    await rig.send(.stopRequested)
    #expect(rig.disconnectCalls == 1)
    #expect(rig.stopCastingCalls == 0)
  }

  /// Our application with nothing loaded: nothing plays, so ending the session stops nothing.
  @Test func anIdleReceiverWithNothingLoadedEndsTheSessionAndSaysSo() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    seenAsOurs(rig)
    wake(rig)
    await waitForJoin(rig)
    let pauses = rig.remote.pauseCount
    let loads = rig.remote.loads.count
    rig.remote.forgetStatus()
    rig.remote.receiverHasNoMedia = true
    await joined(rig, rig.remote.snapshot)

    #expect(rig.endSessionCalls == 1)
    #expect(rig.model.notice == stoppedNotice)
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.remote.pauseCount == pauses)
    #expect(rig.remote.loads.count == loads)
    await rig.send(.ending)
    await rig.send(.ended)
    #expect(rig.model.state == .idle)
    #expect(rig.model.notice == stoppedNotice)
    #expect(rig.sessionStarts.count == 1)
  }

  /// Idle FINISHED of something not ours: finished, nothing playing, so the session ends.
  @Test func aFinishedIdleReceiverIsSaidToHaveFinished() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    seenAsOurs(rig)
    wake(rig)
    await waitForJoin(rig)
    let loads = rig.remote.loads.count
    await joined(rig, ReceiverMedia(url: nil, status: .ended, item: RemoteItem(episodeId: nil)))
    #expect(rig.model.notice == finishedNotice)
    #expect(rig.endSessionCalls == 1)
    #expect(rig.remote.loads.count == loads)
    #expect(rig.h.engine.activePlayerKind == .local)
  }

  // MARK: A slow status after a resume

  /// The receiver is slow to answer after the SDK resumed the session (Wi-Fi coming back): the
  /// phone keeps saying "Reconnecting", then leaves the session and the speaker alone with a
  /// notice and a Reconnect offer; a tap asks again, and the answer is followed.
  @Test func aSlowStatusNeverEndsTheSessionAndAReconnectTapAsksAgain() async throws {
    let rig = try await casting()
    await rig.send(.suspended)
    rig.remote.forgetStatus()
    await rig.send(.starting)
    await rig.send(
      .started(
        deviceName: "Living Room", receiver: rig.remote.snapshot, resumed: true, deviceID: living))
    #expect(rig.model.statusLine == "Reconnecting to Living Room…")
    #expect(rig.h.engine.activePlayerKind == .remote)
    let pauses = rig.remote.pauseCount
    let loads = rig.remote.loads.count

    await rig.send(.receiverWaitElapsed)
    #expect(rig.model.notice == silentNotice)
    #expect(rig.model.reconnectOffer == "Living Room")
    #expect(rig.endSessionCalls == 0)
    #expect(!rig.receiverStopped)
    #expect(rig.remote.pauseCount == pauses)
    #expect(rig.remote.loads.count == loads)
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.model.isDetached)

    let refreshes = rig.refreshes
    await rig.send(.reconnectRequested)
    #expect(rig.refreshes == refreshes + 1)
    #expect(rig.model.statusLine == "Reconnecting to Living Room…")
    rig.remote.cache(.playing(1300), item: rig.own(e01, 1))
    await rig.send(
      .receiverReported(ReceiverMedia(url: nil, status: .playing(1300), item: rig.own(e01, 1))))
    await settle(rig)
    #expect(rig.model.statusLine == "Playing on Living Room")
    #expect(rig.model.notice == nil)
    #expect(rig.model.reconnectOffer == nil)
    #expect(rig.h.engine.isPlaying)
    #expect(rig.h.engine.position == 1300)
    #expect(rig.remote.loads.count == loads)
  }

  /// A command that starts playback can't wait for a receiver that says nothing: it gives up
  /// after the hold, and the speaker is left alone (never ended, never told anything).
  @Test func aCommandThatGivesUpWaitingForAStatusLeavesTheSpeakerAlone() async throws {
    let rig = try await casting(commandHold: .milliseconds(100))
    await rig.send(.suspended)
    rig.remote.forgetStatus()
    await rig.send(.starting)
    await rig.send(
      .started(
        deviceName: "Living Room", receiver: rig.remote.snapshot, resumed: true, deviceID: living))
    #expect(rig.model.statusLine == "Reconnecting to Living Room…")
    let pauses = rig.remote.pauseCount
    let loads = rig.remote.loads.count

    let play = Task {
      await rig.h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    }
    await waitUntil("Play asks") { rig.model.question != nil }
    rig.model.answer(.cancel)
    #expect(await play.value == false)
    #expect(!rig.h.player.isPlaying)
    #expect(rig.model.notice == silentNotice)
    #expect(rig.endSessionCalls == 0)
    #expect(!rig.receiverStopped)
    #expect(rig.remote.pauseCount == pauses)
    #expect(rig.remote.loads.count == loads)
    #expect(rig.h.engine.activePlayerKind == .local)
  }

  // MARK: Joins that never settle, or the user's stop

  /// The SDK's start takes longer than the app waits: the app says it couldn't reach the speaker,
  /// but the start is still a join, never a handover: when it lands nothing is loaded.
  @Test func aJoinThatLandsAfterTheAppGaveUpNeverLoadsTheStoryOnTheSpeaker() async throws {
    let rig = try await casting(commandHold: .milliseconds(100))
    rig.model.noteAppBackgrounded()
    await lose(rig)
    seenAsOurs(rig)
    wake(rig)
    await waitUntil("the app gave up waiting") { rig.model.notice == unreachableNotice }
    #expect(rig.model.isRejoining, "the next session is still a join")
    let loads = rig.remote.loads.count
    let pauses = rig.remote.pauseCount

    // The start lands late, on someone else's media: left alone, nothing loaded.
    rig.remote.cache(.playing(50), item: theirs)
    await joined(rig, rig.remote.snapshot, resumed: false)
    expectLeftAlone(rig, pauses: pauses, loads: loads, notice: elsewhereNotice)
    #expect(!rig.model.isRejoining)
  }

  @Test func aJoinThatLandsLateOnOurQueueIsFollowedWithoutALoad() async throws {
    let rig = try await casting(commandHold: .milliseconds(100))
    rig.model.noteAppBackgrounded()
    await lose(rig)
    seenAsOurs(rig)
    wake(rig)
    await waitUntil("the app gave up waiting") { rig.model.notice == unreachableNotice }
    let loads = rig.remote.loads.count

    await joined(rig, speakerPlaying(rig, at: 640), resumed: false)
    #expect(rig.model.statusLine == "Playing on Living Room")
    #expect(rig.model.notice == nil)
    #expect(rig.h.engine.isPlaying)
    #expect(rig.h.engine.position == 640)
    #expect(rig.remote.loads.count == loads)
  }

  @Test func aJoinTheSdkRefusesLeavesTheStoryHerePausedWithANotice() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    seenAsOurs(rig)
    wake(rig)
    await waitForJoin(rig)
    await rig.send(.starting)
    await rig.send(.startFailed)
    await settle(rig)

    #expect(rig.model.notice == unreachableNotice)
    #expect(rig.model.reconnectOffer == "Living Room")
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(rig.endSessionCalls == 0)
    #expect(rig.sessionStarts.count == 1, "no retry loop")
    #expect(!rig.model.isRejoining)
  }

  @Test func aSpeakerThatIsNotFoundInTimeIsGivenUpWithANotice() async throws {
    let rig = try await casting(commandHold: .milliseconds(120))
    rig.startSessionResult = false  // the SDK can't find it to start
    rig.model.noteAppBackgrounded()
    await lose(rig)
    seenAsOurs(rig)
    wake(rig)
    await waitUntil("it gave up") { rig.model.notice == unreachableNotice }
    #expect(rig.sessionStarts.count > 1, "retried while discovery looked")
    let starts = rig.sessionStarts.count
    try? await Task.sleep(for: .milliseconds(80))
    #expect(rig.sessionStarts.count == starts, "and stopped")
  }

  /// Stop casting while the app is joining the speaker again: the join is cancelled, and when
  /// the session starts anyway it is stopped, not adopted.
  @Test func stopCastingWhileJoiningNeverAdoptsTheSession() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    seenAsOurs(rig)
    wake(rig)
    await waitForJoin(rig)
    await rig.send(.stopRequested)
    #expect(!rig.model.isRejoining || rig.stopCastingCalls == 0)

    await joined(rig, speakerPlaying(rig, at: 500))
    #expect(rig.remote.adoptions.isEmpty)
    #expect(rig.stopCastingCalls == 1)
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(!rig.h.engine.isPlaying)
  }

  @Test func stopCastingWhileWaitingForDiscoveryCancelsTheWake() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    wake(rig)  // not seen yet: waiting
    await settle(rig)
    await rig.send(.stopRequested)
    seenAsOurs(rig)
    try? await Task.sleep(for: .milliseconds(100))
    #expect(rig.sessionStarts.isEmpty)
    #expect(rig.model.reconnectOffer == nil)
  }

  // MARK: Review 3: nothing sent to a speaker we left

  /// N2: Move to another speaker ends the session and STOPS the receiver (`stopCasting(YES)`);
  /// for a session we left (someone else's media plays) it is ignored.
  @Test func movingWhileLeftNeverStopsTheReceiver() async throws {
    let rig = try await casting()
    rig.otherSenders = 1
    rig.model.noteAppBackgrounded()
    await lose(rig)
    seenAsOurs(rig)
    wake(rig)
    await waitForJoin(rig)
    rig.remote.cache(.playing(50), item: theirs)
    await joined(rig, rig.remote.snapshot)
    #expect(rig.model.isDetached)

    await rig.send(.moveRequested(deviceID: "kitchen-id", name: "Kitchen"))
    #expect(rig.stopCastingCalls == 0)
    #expect(!rig.receiverStopped)
    #expect(rig.sessionStarts == [living])  // no start for the move
    #expect(rig.model.isDetached)
  }

  /// N3: Stop pressed while the app is joining the speaker: when the join lands on media that
  /// isn't ours, the session is left without asking the receiver to stop (another sender's
  /// playback keeps going); on our queue it is stopped.
  @Test func stopDuringAJoinThatLandsOnAnotherSendersMediaDoesNotStopIt() async throws {
    let rig = try await casting()
    rig.otherSenders = 1
    rig.model.noteAppBackgrounded()
    await lose(rig)
    seenAsOurs(rig)
    wake(rig)
    await waitForJoin(rig)
    await rig.send(.stopRequested)
    rig.remote.cache(.playing(50), item: theirs)
    await joined(rig, rig.remote.snapshot)

    #expect(rig.stopCastingCalls == 0, "stopping would stop their playback")
    #expect(rig.disconnectCalls == 1)
    #expect(!rig.receiverStopped)
    #expect(rig.remote.adoptions.isEmpty)
    #expect(rig.h.engine.activePlayerKind == .local)
  }

  /// N4: the SDK resumes a session we left while the phone plays the story itself: the phone is
  /// not paused, reattached or loaded onto the speaker.
  @Test func aLeftSessionTheSdkResumesNeverTouchesThePhonePlayingHere() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    seenAsOurs(rig)
    wake(rig)
    await waitForJoin(rig)
    rig.remote.cache(.playing(50), item: theirs)
    await joined(rig, rig.remote.snapshot)
    #expect(rig.model.isDetached)
    let loads = rig.remote.loads.count

    await rig.h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    await settle(rig)
    #expect(rig.h.player.isPlaying)
    await rig.send(.suspended)
    await rig.send(.starting)
    await rig.send(
      .started(
        deviceName: "Living Room", receiver: rig.remote.snapshot, resumed: true, deviceID: living))
    await settle(rig)

    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(rig.h.engine.isPlaying)
    #expect(rig.h.player.isPlaying, "the phone keeps playing")
    #expect(rig.remote.loads.count == loads)
    #expect(rig.remote.adoptions.isEmpty)
    #expect(rig.model.isDetached)
    #expect(rig.endSessionCalls == 0)
  }

  /// N8: a finished status whose queue goes on is not a finished receiver: it is playing
  /// something else (the next item), so the session is not ended.
  @Test func aFinishedItemWhoseQueueContinuesIsNotAFinishedSpeaker() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    seenAsOurs(rig)
    wake(rig)
    await waitForJoin(rig)
    let loads = rig.remote.loads.count
    await joined(
      rig,
      ReceiverMedia(
        url: nil, status: .ended, item: theirs, hasNoMedia: false, queueContinues: true))
    #expect(rig.model.notice == elsewhereNotice)
    #expect(rig.endSessionCalls == 0)
    #expect(!rig.receiverStopped)
    #expect(rig.remote.loads.count == loads)
    #expect(rig.model.isDetached)
  }

  // MARK: The queue tag follows every queue sent

  /// M1: the tag kept for a relaunch is the one of the queue last sent, whoever sent it (a
  /// lock-screen Next after the app went to the background).
  @Test func aQueueSentWhileInTheBackgroundIsTheOneARelaunchAdopts() async throws {
    let marker = FakeResumeMarker()
    let rig = try await Rig(resumeMarker: marker)
    await rig.playLocally(at: 300)
    await rig.send(.started(deviceName: "Living Room", deviceID: living))
    rig.model.noteAppBackgrounded()
    await rig.h.engine.next()  // the lock screen
    await settle(rig)
    let tag = try #require(rig.remote.nonces.last)
    #expect(rig.remote.nonces.count == 2)
    #expect(marker.nonce == tag)

    // The app is killed and relaunched onto the speaker as it is now.
    let relaunched = try await Rig(resumeMarker: marker)
    let receiver = ReceiverMedia(
      url: nil, status: .playing(30),
      item: RemoteItem(episodeId: "legends-s1-e02", itemId: 1, nonce: tag))
    await relaunched.send(
      .started(deviceName: "Living Room", receiver: receiver, resumed: true, deviceID: living))
    await relaunched.h.engine.flush()
    #expect(relaunched.h.engine.current?.id == "legends-s1-e02")
    #expect(relaunched.h.engine.activePlayerKind == .remote)
  }

  // MARK: A join the user confirmed

  /// M2: the user answered "Cast the story to X? This replaces what's playing there.": when
  /// the join finds nothing there (no media, or it ended or failed), the story is handed over
  /// and loaded on the speaker, paused where it is. An automatic join still only ends the
  /// session (`anIdleReceiverWithNothingLoadedEndsTheSessionAndSaysSo`).
  @Test(arguments: [true, false])
  func aConfirmedJoinOntoAnEmptyReceiverHandsTheStoryOver(noMedia: Bool) async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    seen(rig, text: nil)  // unknown: offered
    wake(rig)
    await settle(rig)
    #expect(rig.model.reconnectOffer == "Living Room")
    let loads = rig.remote.loads.count

    await rig.send(.reconnectRequested)
    await waitForJoin(rig)
    rig.remote.forgetStatus()
    let empty =
      noMedia
      ? ReceiverMedia(url: nil, status: nil, hasNoMedia: true)
      : ReceiverMedia(url: nil, status: .ended, item: RemoteItem(episodeId: nil))
    await joined(rig, empty)

    #expect(rig.endSessionCalls == 0)
    #expect(!rig.receiverStopped)
    #expect(rig.remote.loads.count == loads + 1, "the story is loaded on the speaker")
    #expect(rig.remote.loads.last?.startAt == rig.h.engine.position)
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(rig.model.state == .connected(deviceName: "Living Room"))
    #expect(rig.model.statusLine == "Playing on Living Room")
    #expect(rig.model.notice == nil)
    #expect(rig.model.reconnectOffer == nil)
    #expect(!rig.model.isDetached)
    #expect(!rig.h.engine.isPlaying)  // it was paused here: paused there
  }

  /// The status comes after the session does: the handover waits for it, then loads.
  @Test func aConfirmedJoinWhoseEmptyStatusComesLaterHandsTheStoryOverToo() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    seen(rig, text: nil)
    wake(rig)
    await settle(rig)
    await rig.send(.reconnectRequested)
    await waitForJoin(rig)
    rig.remote.forgetStatus()
    await joined(rig, rig.remote.snapshot)  // no status yet
    let loads = rig.remote.loads.count
    #expect(rig.model.statusLine == "Reconnecting to Living Room…")

    await rig.send(.receiverReported(ReceiverMedia(url: nil, status: nil, hasNoMedia: true)))
    await settle(rig)
    #expect(rig.endSessionCalls == 0)
    #expect(rig.remote.loads.count == loads + 1)
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(rig.model.statusLine == "Playing on Living Room")
  }

  /// A confirmed join onto someone else's playing media still leaves it alone (the user agreed
  /// to replace what is *not playing*, nothing more is promised than the dialog's text, but a
  /// playing story of another sender is not ended or loaded over by this app on its own).
  @Test func aConfirmedJoinOntoAnotherSendersPlayingMediaStillLeavesItAlone() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    seen(rig, text: nil)
    wake(rig)
    await settle(rig)
    let loads = rig.remote.loads.count
    let pauses = rig.remote.pauseCount
    await rig.send(.reconnectRequested)
    await waitForJoin(rig)
    rig.remote.cache(.playing(50), item: theirs)
    await joined(rig, rig.remote.snapshot)
    expectLeftAlone(rig, pauses: pauses, loads: loads, notice: elsewhereNotice)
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
    seenAsOurs(rig)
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
