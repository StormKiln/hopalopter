import Foundation
import Testing

@testable import MWPKit

/// #149, phase 1 (resume first): unlocking the phone reconnects to the speaker and follows it. When
/// that fails the app says so and asks; it never starts playing on the phone by itself.
@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct CastReconnectTests {
  typealias Rig = CastSessionModelTests.Rig
  let e01 = "legends-s1-e01"
  let e02 = "legends-s1-e02"
  let living = "living-room-id"
  let lostNotice = "Lost connection to Living Room."
  let unreachableNotice = "Couldn\u{2019}t reach Living Room. It may still be playing."

  func casting(
    commandHold: Duration = .milliseconds(150), reconnectWait: Duration = .seconds(60),
    now: @escaping @MainActor () -> Date = { Date() }
  ) async throws -> Rig {
    let rig = try await Rig(commandHold: commandHold, reconnectWait: reconnectWait, now: now)
    await rig.playLocally(at: 300)
    await rig.send(.started(deviceName: "Living Room", deviceID: living))
    await rig.report(.playing(410), item: rig.own(e01, 1))
    rig.model.recordSpeakerStatusText("Casting: \(try title(rig, e01))")
    return rig
  }

  func lose(_ rig: Rig) async {
    await rig.send(.suspendReported(.networkError))
    await rig.send(.suspended)
    await rig.send(.ending)
    await rig.send(.ended)
  }

  func waitUntil(_ what: String, _ condition: @MainActor () -> Bool) async {
    for _ in 0..<600 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    #expect(condition(), "\(what)")
  }

  func title(_ rig: Rig, _ id: String) throws -> String {
    try #require(rig.h.catalog.index?.episode(id)).title
  }

  func see(_ rig: Rig, _ text: String?, at: Date = Date().addingTimeInterval(60)) {
    rig.sighting = SpeakerSighting(at: at, isIdle: false, isBusy: true, statusText: text)
  }

  func joined(_ rig: Rig, on id: String, at position: Double, itemId: Int = 1) async {
    await rig.send(.starting)
    await rig.send(
      .started(
        deviceName: "Living Room",
        receiver: ReceiverMedia(url: nil, status: .playing(position), item: rig.own(id, itemId)),
        resumed: true, deviceID: living))
    await rig.h.engine.flush()  // behind what the adopted status told the engine
  }

  // MARK: Recognising our own queue

  /// The speaker moved on to the next story of our queue while the phone was locked, so its
  /// Status text names that one: still ours, joined on its own and followed.
  @Test func aSpeakerNamingALaterStoryOfOurQueueIsJoinedAndFollowed() async throws {
    let rig = try await casting(commandHold: .seconds(60))
    rig.model.noteAppBackgrounded()
    await lose(rig)
    see(rig, "Casting: \(try title(rig, e02))")
    rig.model.noteAppForegrounded()
    await waitUntil("joined") { rig.sessionStarts == [living] }
    await joined(rig, on: e02, at: 30, itemId: 2)
    #expect(rig.h.engine.current?.id == e02)
    #expect(rig.h.engine.isPlaying)
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(!rig.h.player.isPlaying)
  }

  /// Discovery sees the speaker right after the wake and the SDK gives the session up a few
  /// Seconds later: what was seen since the wake still counts.
  @Test func aSightingFromBeforeTheLossButAfterTheWakeCounts() async throws {
    let clock = HandClock()
    let rig = try await casting(commandHold: .seconds(60), now: { clock.date })
    rig.model.noteAppBackgrounded()
    clock.date += 900
    rig.model.noteAppForegrounded()
    clock.date += 1
    see(rig, "Casting: \(try title(rig, e01))", at: clock.date)
    clock.date += 5
    await lose(rig)
    await waitUntil("joined") { rig.sessionStarts == [living] }
  }

  // MARK: Play asks, and does what the answer says

  @Test func playAfterTheOfferAsksInsteadOfPlayingHere() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    see(rig, nil)
    rig.model.noteAppForegrounded()
    await waitUntil("offered") { rig.model.canPlayHere }
    let play = Task { await rig.h.engine.togglePlayPause() }
    await waitUntil("asks") { rig.model.question != nil }
    #expect(rig.model.question?.text == lostNotice)
    #expect(rig.model.question?.reconnectTo == "Living Room")
    #expect(!rig.h.player.isPlaying)
    rig.model.answer(.playHere)
    await play.value
    #expect(rig.h.player.isPlaying)
    #expect(rig.model.question == nil)
    #expect(rig.model.notice == nil)
    #expect(!rig.model.canPlayHere)
  }

  /// Discovery finds our queue only after the offer was made: Play then reconnects by itself.
  @Test func playAfterTheOfferReconnectsOnceTheSpeakerIsRecognised() async throws {
    let rig = try await casting(commandHold: .seconds(5))
    rig.model.noteAppBackgrounded()
    await lose(rig)
    see(rig, nil)
    rig.model.noteAppForegrounded()
    await waitUntil("offered") { rig.model.canPlayHere }
    see(rig, "Casting: \(try title(rig, e02))")
    let play = Task { await rig.h.engine.togglePlayPause() }
    await waitUntil("joined") { rig.sessionStarts == [living] }
    await joined(rig, on: e02, at: 30, itemId: 2)
    await play.value
    #expect(rig.h.engine.current?.id == e02)
    #expect(rig.h.engine.isPlaying)
    #expect(!rig.h.player.isPlaying)
  }

  @Test func aReconnectThatFailsDropsTheCommand() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    see(rig, nil)
    rig.model.noteAppForegrounded()
    await waitUntil("offered") { rig.model.canPlayHere }
    let play = Task { await rig.h.engine.togglePlayPause() }
    await waitUntil("asks") { rig.model.question != nil }
    rig.model.answer(.reconnect)
    await waitUntil("joining") { rig.sessionStarts == [living] }
    await rig.send(.starting)
    await rig.send(.startFailed)
    await play.value
    #expect(!rig.h.player.isPlaying)
    #expect(rig.model.question == nil, "asked once per tap")
    #expect(rig.model.notice == unreachableNotice)
    #expect(rig.model.canPlayHere)
  }

  /// Locking the phone with the question open is no answer: the command is gone.
  @Test func goingAwayDropsAnOpenQuestion() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    see(rig, nil)
    rig.model.noteAppForegrounded()
    await waitUntil("offered") { rig.model.canPlayHere }
    let play = Task { await rig.h.engine.togglePlayPause() }
    await waitUntil("asks") { rig.model.question != nil }
    rig.model.noteAppBackgrounded()
    await play.value
    #expect(rig.model.question == nil)
    #expect(!rig.h.player.isPlaying)
  }

  @Test func thePlayHereButtonPlaysTheStoryOnThePhone() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    see(rig, nil)
    rig.model.noteAppForegrounded()
    await waitUntil("offered") { rig.model.canPlayHere }
    rig.model.answer(.playHere)  // the button under the notice: no command waits
    await waitUntil("plays here") { rig.h.player.isPlaying }
    #expect(rig.h.engine.position == 410)
    #expect(rig.model.notice == nil)
    #expect(rig.sessionStarts.isEmpty)
  }

  /// In the car the speaker at home is out of reach and nobody can answer on the phone: a tap on
  /// The car's screen is the user's word to play there.
  @Test func aCarPlayCommandPlaysWhenTheSpeakerIsOutOfReach() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    rig.carPlay = true
    await rig.send(.suspendReported(.networkNotReachable))
    await rig.send(.suspended)
    await rig.h.engine.togglePlayPause()  // the engine still shows it playing: a pause
    await rig.h.engine.togglePlayPause()
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(rig.h.player.isPlaying)
    #expect(rig.model.notice == nil)
  }

  // MARK: Deadlines

  /// The SDK says connected but the receiver doesn't answer: the socket is dead.
  @Test func aConnectedSpeakerThatDoesNotAnswerAfterAWakeIsReconnected() async throws {
    let rig = try await casting(reconnectWait: .milliseconds(100))
    rig.receiverAnswers = false
    rig.model.noteAppBackgrounded()
    rig.model.noteAppForegrounded()
    await waitUntil("asked the SDK to reconnect") { rig.reconnects == 1 }
    #expect(rig.model.state == .suspended(deviceName: "Living Room"))
    #expect(rig.model.statusLine == "Reconnecting to Living Room…")
    // It never comes back: the app says so, with the choice.
    await waitUntil("says so") { rig.model.notice == unreachableNotice }
    #expect(rig.model.canPlayHere)
    #expect(rig.model.reconnectOffer == "Living Room")
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(!rig.h.engine.isPlaying)
    #expect(!rig.receiverStopped)
  }

  @Test func aConnectedSpeakerThatAnswersIsLeftConnected() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    rig.model.noteAppForegrounded()
    try await Task.sleep(for: .milliseconds(50))
    #expect(rig.reconnects == 0)
    #expect(rig.model.state == .connected(deviceName: "Living Room"))
    #expect(rig.h.engine.isPlaying)
  }

  /// The time to reconnect counts from the wake, not from a suspension while locked.
  @Test func theReconnectDeadlineCountsOnlyInFront() async throws {
    let rig = try await casting(reconnectWait: .milliseconds(80))
    rig.model.noteAppBackgrounded()
    await rig.send(.suspendReported(.networkError))
    await rig.send(.suspended)
    try await Task.sleep(for: .milliseconds(250))
    #expect(rig.model.notice == nil)
    #expect(rig.model.statusLine == "Reconnecting to Living Room…")
    rig.model.noteAppForegrounded()
    await waitUntil("given up") { rig.model.notice == unreachableNotice }
  }

  /// Reconnect while the SDK still holds the suspended session: it is waited for again, and
  /// Its resume is followed.
  @Test func reconnectOnASuspendedSessionWaitsForTheSdkAgain() async throws {
    let rig = try await casting(reconnectWait: .milliseconds(200))
    await rig.send(.suspendReported(.networkError))
    await rig.send(.suspended)
    await waitUntil("given up") { rig.model.canPlayHere }
    let loads = rig.remote.loads.count
    await rig.send(.reconnectRequested)
    #expect(rig.model.notice == nil)
    #expect(rig.model.statusLine == "Reconnecting to Living Room…")
    await joined(rig, on: e02, at: 30, itemId: 2)
    #expect(rig.h.engine.current?.id == e02)
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(rig.remote.loads.count == loads)
  }

  /// The SDK gives up after the app did: a speaker that shows our queue is joined.
  @Test func theSdkEndingAfterTheGiveUpJoinsASpeakerThatIsOurs() async throws {
    let rig = try await casting(commandHold: .seconds(60), reconnectWait: .milliseconds(50))
    await rig.send(.suspendReported(.networkError))
    await rig.send(.suspended)
    await waitUntil("given up") { rig.model.canPlayHere }
    see(rig, "Casting: \(try title(rig, e01))")
    await rig.send(.ending)
    await rig.send(.ended)
    await waitUntil("joined") { rig.sessionStarts == [living] }
  }

  /// The app was killed during a long lock: the SDK's resume is still waited for.
  @Test func aRelaunchAfterALongLockWaitsForTheSdksResume() async throws {
    let rig = try await Rig(
      launchHold: .seconds(60), resumeMarker: FakeResumeMarker(Date().addingTimeInterval(-7200)))
    let play = Task {
      await rig.h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    }
    await waitUntil("held") { rig.model.isHoldingCommand }
    #expect(!rig.h.player.isPlaying)
    await rig.send(.startFailed)
    #expect(await play.value)
  }

  // MARK: Transitions while the user is asked, or after they chose

  func foreign(_ id: String) -> ReceiverMedia {
    ReceiverMedia(
      url: nil, status: .playing(50), item: RemoteItem(episodeId: id, itemId: 9, nonce: "other"))
  }

  /// Suspended, given up, Play asked.
  func asked(_ rig: Rig) async -> Task<Void, Never> {
    await rig.send(.suspendReported(.networkError))
    await rig.send(.suspended)
    await waitUntil("given up") { rig.model.canPlayHere }
    let play = Task { await rig.h.engine.togglePlayPause() }
    await waitUntil("asks") { rig.model.question != nil }
    return play
  }

  /// Play here during a join; the join then fails.
  @Test func aJoinThatFailsAfterPlayHereSaysNothing() async throws {
    let rig = try await casting(commandHold: .milliseconds(150))
    rig.model.noteAppBackgrounded()
    await lose(rig)
    see(rig, "Casting: \(try title(rig, e01))")
    rig.model.noteAppForegrounded()
    await waitUntil("joining") { rig.sessionStarts == [living] }
    await rig.send(.starting)
    let play = Task { await rig.h.engine.togglePlayPause() }
    await waitUntil("asks") { rig.model.question != nil }
    rig.model.answer(.playHere)
    await play.value
    #expect(rig.h.player.isPlaying)
    #expect(rig.model.notice == nil)
    await rig.send(.startFailed)
    #expect(rig.model.notice == nil)
    #expect(!rig.model.canPlayHere)
    rig.model.noteAppBackgrounded()
    // lock-screen Next while the story plays here
    await rig.h.engine.next()
    #expect(rig.h.engine.current?.id == e02)
  }

  /// SDK resume begins while the question is up; Play here; then it resumes on foreign media.
  @Test(arguments: [true, false]) func aResumeAfterPlayHereNeverLoadsOverTheSpeaker(other: Bool)
    async throws
  {
    let rig = try await casting(reconnectWait: .milliseconds(50))
    let play = await asked(rig)
    let loads = rig.remote.loads.count
    await rig.send(.starting)
    #expect(rig.model.question == nil)
    rig.model.answer(.playHere)
    await play.value
    #expect(rig.h.player.isPlaying)
    await rig.send(
      .started(
        deviceName: "Living Room",
        receiver: other
          ? foreign(e01)
          : ReceiverMedia(url: nil, status: .playing(30), item: rig.own(e02, 2)),
        resumed: true, deviceID: living))
    await rig.h.engine.flush()
    #expect(rig.remote.loads.count == loads)
    #expect(rig.h.player.isPlaying)
  }

  /// Speaker back and followed while the question is up; Play here plays on the speaker.
  @Test func aSpeakerThatComesBackSettlesTheQuestion() async throws {
    let rig = try await casting(reconnectWait: .milliseconds(50))
    let play = await asked(rig)
    await joined(rig, on: e02, at: 30, itemId: 2)
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(rig.model.question == nil)
    await play.value
    rig.model.answer(.playHere)  // a tap on the alert as it goes
    await rig.model.send(.audioKeyChanged).value
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(!rig.h.player.isPlaying)
  }

  /// The SDK is resuming for longer than the hold: Play plays here unasked.
  @Test func aResumeSlowerThanTheHoldAsks() async throws {
    let rig = try await casting(reconnectWait: .milliseconds(50))
    await rig.send(.suspendReported(.networkError))
    await rig.send(.suspended)
    await waitUntil("given up") { rig.model.canPlayHere }
    await rig.send(.starting)
    let play = Task { await rig.h.engine.togglePlayPause() }
    await waitUntil("done or asked") { rig.model.question != nil || rig.h.player.isPlaying }
    #expect(!rig.h.player.isPlaying)
    #expect(rig.model.question != nil)
    rig.model.answer(.cancel)
    await play.value
  }
  @Test func aResumeSlowerThanTheHoldDropsALockScreenCommand() async throws {
    let rig = try await casting(reconnectWait: .milliseconds(50))
    await rig.send(.suspendReported(.networkError))
    await rig.send(.suspended)
    await waitUntil("given up") { rig.model.canPlayHere }
    rig.model.noteAppBackgrounded()
    await rig.send(.starting)
    await rig.h.engine.next()
    #expect(!rig.h.player.isPlaying)
  }

  /// Window passes, the user plays another story here, the SDK resumes.
  @Test(arguments: ["legends-s1-e02", "legends-s1-e01"])
  func aSpeakerTheSdkStillTriesIsNotForgottenAndIsFollowed(
    speakerOn: String
  ) async throws {
    let rig = try await Rig(
      commandHold: .milliseconds(150), lostWindow: .milliseconds(100),
      reconnectWait: .milliseconds(50))
    await rig.playLocally(at: 300)
    await rig.send(.started(deviceName: "Living Room", deviceID: living))
    await rig.report(.playing(410), item: rig.own(e01, 1))
    await rig.send(.suspendReported(.networkError))
    await rig.send(.suspended)
    await waitUntil("given up") { rig.model.canPlayHere }
    try await Task.sleep(for: .milliseconds(200))
    #expect(rig.model.canPlayHere)
    let loads = rig.remote.loads.count
    await joined(rig, on: speakerOn, at: 30, itemId: 2)
    #expect(rig.h.engine.current?.id == speakerOn)
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(rig.remote.loads.count == loads)
  }

  /// Status text of another app that contains a title.
  @Test func aTitleInsideAnotherAppsTextIsNotOurs() async throws {
    let rig = try await casting()
    rig.model.noteAppBackgrounded()
    await lose(rig)
    see(rig, "YouTube: \(try title(rig, e02)) - full film")
    rig.model.noteAppForegrounded()
    try await Task.sleep(for: .milliseconds(100))
    #expect(rig.sessionStarts.isEmpty)
  }

  /// A Play here whose join never reports, then a speaker the user picks.
  @Test func aSpeakerPickedAfterPlayHereIsCastTo() async throws {
    let rig = try await casting(commandHold: .milliseconds(150))
    rig.model.noteAppBackgrounded()
    await lose(rig)
    see(rig, "Casting: \(try title(rig, e01))")
    rig.model.noteAppForegrounded()
    await waitUntil("joining") { rig.sessionStarts == [living] }
    let play = Task { await rig.h.engine.togglePlayPause() }
    await waitUntil("asks") { rig.model.question != nil }
    rig.model.answer(.playHere)
    await play.value
    await rig.send(.starting)
    await rig.send(.started(deviceName: "Kitchen", deviceID: "kitchen"))
    #expect(rig.stopCastingCalls + rig.disconnectCalls == 0)
    #expect(rig.h.engine.activePlayerKind == .remote)
  }

  /// Relaunch: the SDK's resume lands after the launch hold.
  @Test func aLateResumeAfterARelaunchNeverLoadsOverAnotherSender() async throws {
    let rig = try await Rig(
      launchHold: .milliseconds(20),
      resumeMarker: FakeResumeMarker(Date().addingTimeInterval(-7200)))
    await rig.h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    let loads = rig.remote.loads.count
    await rig.send(.starting)
    await rig.send(
      .started(
        deviceName: "Living Room", receiver: foreign(e02), resumed: true, deviceID: living))
    #expect(rig.remote.loads.count == loads)
  }

  /// A headset toggle while the question is up cancels the command the user then answers.
  @Test func pausingTakesBackTheQuestion() async throws {
    let rig = try await casting(reconnectWait: .milliseconds(50))
    let play = await asked(rig)
    await rig.h.engine.togglePlayPause()
    #expect(rig.model.question == nil)
    await play.value
    #expect(!rig.h.player.isPlaying)
    #expect(rig.model.canPlayHere)
    rig.model.answer(.playHere)
    await waitUntil("plays here") { rig.h.player.isPlaying }
  }

  /// Two commands giving up together.
  @Test func commandsGivingUpTogetherNeverRunOnTheDeadSpeaker() async throws {
    for _ in 0..<15 {
      let rig = try await casting(commandHold: .milliseconds(60))
      await rig.send(.suspendReported(.networkError))
      await rig.send(.suspended)
      let loads = rig.remote.loads.count
      let x = Task { await rig.h.engine.next() }
      let y = Task { await rig.h.engine.next() }
      await waitUntil("asks") { rig.model.question != nil }
      #expect(rig.remote.loads.count == loads)
      rig.model.answer(.cancel)
      await x.value
      await y.value
    }
  }

  /// EndAskedFor left by Play here on a suspended session the SDK resumes elsewhere.
  @Test func aNewCastAfterPlayHereIsNotEnded() async throws {
    let rig = try await casting(reconnectWait: .milliseconds(50))
    let play = await asked(rig)
    rig.model.answer(.playHere)
    await play.value
    #expect(rig.disconnectCalls == 1)
    // The SDK never says it ended (nothing to end); later the user casts again.
    await rig.send(.starting)
    await rig.send(.started(deviceName: "Living Room", deviceID: living))
    #expect(rig.disconnectCalls + rig.stopCastingCalls == 1)
  }

  /// Play here during a join of our own queue stops the speaker.
  @Test func aJoinThatLandsAfterPlayHereIsEnded() async throws {
    let rig = try await casting(commandHold: .milliseconds(150))
    rig.model.noteAppBackgrounded()
    await lose(rig)
    see(rig, "Casting: \(try title(rig, e01))")
    rig.model.noteAppForegrounded()
    await waitUntil("joining") { rig.sessionStarts == [living] }
    await waitUntil("offer") { rig.model.canPlayHere }
    rig.model.answer(.playHere)
    await waitUntil("plays") { rig.h.player.isPlaying }
    await joined(rig, on: e02, at: 30, itemId: 2)
    #expect(rig.stopCastingCalls + rig.disconnectCalls == 1)
    #expect(rig.h.player.isPlaying)
  }

  /// A child is asked without the speaker: it is the grown-ups' to take over.
  @Test func inKidModeReconnectIsNotOffered() async throws {
    let rig = try await casting(reconnectWait: .milliseconds(50))
    rig.mayReconnect = false
    let play = await asked(rig)
    #expect(rig.model.question?.reconnectTo == nil)
    rig.model.answer(.playHere)
    await play.value
    #expect(rig.h.player.isPlaying)
  }

  @Test func aSilentSpeakerWithoutAnSdkSessionIsLost() async throws {
    let rig = try await casting()
    rig.receiverAnswers = false
    rig.holdsSession = false
    rig.model.noteAppBackgrounded()
    rig.model.noteAppForegrounded()
    await waitUntil("lost") { rig.model.notice == lostNotice }
    #expect(rig.model.state == .idle)
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(!rig.h.engine.isPlaying)
  }

  /// Tapped again while it waits: there is nothing to ask about when the wait ends.
  @Test func aCommandTakenBackBeforeTheQuestionIsNotAskedAbout() async throws {
    let rig = try await casting(
      commandHold: .milliseconds(200), reconnectWait: .milliseconds(5000))
    await rig.h.engine.pause()
    await rig.send(.suspendReported(.networkError))
    await rig.send(.suspended)
    let play = Task { await rig.h.engine.togglePlayPause() }
    await waitUntil("held") { rig.model.isHoldingCommand }
    #expect(rig.model.question == nil)
    await rig.h.engine.togglePlayPause()  // takes it back
    try await Task.sleep(for: .milliseconds(500))
    #expect(rig.model.question == nil)
    await play.value
    #expect(!rig.h.player.isPlaying)
  }

  /// The SDK had no session to reconnect, then resumes one after all.
  @Test func aResumeAfterTheAppGaveTheSessionUpLoadsNothing() async throws {
    let rig = try await casting()
    rig.receiverAnswers = false
    rig.holdsSession = false
    rig.startSessionResult = false
    rig.model.noteAppBackgrounded()
    rig.model.noteAppForegrounded()
    await waitUntil("lost") { rig.model.notice != nil }
    let loads = rig.remote.loads.count
    await joined(rig, on: e02, at: 30, itemId: 2)
    #expect(rig.remote.loads.count == loads)
  }

  /// The SDK said after a relaunch that it is resuming: until it has, the speaker may be playing.
  @Test func aRelaunchWhoseResumeIsSlowerThanTheHoldAsks() async throws {
    let rig = try await Rig(
      commandHold: .milliseconds(100), launchHold: .seconds(60),
      resumeMarker: FakeResumeMarker(Date().addingTimeInterval(-7200)))
    await rig.send(.resuming(deviceName: "Living Room", deviceID: living))
    let t = Task { await rig.h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected) }
    await waitUntil("plays or asks") { rig.model.question != nil || rig.h.player.isPlaying }
    #expect(!rig.h.player.isPlaying)
    #expect(rig.model.question?.reconnectTo == "Living Room")
    rig.model.answer(.cancel)
    _ = await t.value
  }

  /// Stop casting with the resume already on its way.
  @Test func aResumeAlreadyUnderWayAtAStopIsNotALoss() async throws {
    let rig = try await casting()
    await rig.send(.suspendReported(.networkError))
    await rig.send(.suspended)
    rig.model.send(.stopRequested)
    rig.model.send(
      .started(
        deviceName: "Living Room",
        receiver: ReceiverMedia(url: nil, status: .playing(30), item: rig.own(e02, 2)),
        resumed: true, deviceID: living))
    rig.model.send(.ending)
    await rig.send(.ended)
    #expect(rig.model.notice == nil)
  }

  /// Held at a relaunch, and the speaker turns out to play another sender's queue.
  @Test func aTapHeldAtARelaunchNeverLoadsOverAnotherSender() async throws {
    let rig = try await Rig(
      launchHold: .seconds(60), resumeMarker: FakeResumeMarker(Date().addingTimeInterval(-7200)))
    let t = Task { await rig.h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected) }
    await waitUntil("held") { rig.model.isHoldingCommand }
    await rig.send(.starting)
    await rig.send(
      .started(
        deviceName: "Living Room", receiver: foreign(e02), resumed: true, deviceID: living))
    await waitUntil("asks") { rig.model.question != nil }
    #expect(rig.model.question?.text == "Living Room is playing something else.")
    #expect(rig.model.question?.reconnectTo == nil, "it is not ours to take over")
    rig.model.answer(.playHere)
    _ = await t.value
    #expect(rig.h.player.isPlaying)
    #expect(rig.remote.loads.isEmpty)
  }

  /// The same with a status that comes later: the tap waits for it.
  @Test func aTapHeldAtARelaunchWaitsForTheReceiversStatus() async throws {
    let rig = try await Rig(
      launchHold: .seconds(60), resumeMarker: FakeResumeMarker(Date().addingTimeInterval(-7200)))
    let t = Task { await rig.h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected) }
    await waitUntil("held") { rig.model.isHoldingCommand }
    await rig.send(.starting)
    await rig.send(
      .started(
        deviceName: "Living Room", receiver: nil, resumed: true, deviceID: living))
    for _ in 0..<50 { await Task.yield() }
    #expect(rig.model.isHoldingCommand)
    #expect(rig.remote.loads.isEmpty)
    await rig.send(.receiverReported(foreign(e02)))
    await waitUntil("asks") { rig.model.question != nil }
    #expect(rig.model.question?.text == "Living Room is playing something else.")
    #expect(rig.model.question?.reconnectTo == nil, "it is not ours to take over")
    rig.model.answer(.playHere)
    _ = await t.value
    #expect(rig.h.player.isPlaying)
    #expect(rig.remote.loads.isEmpty)
  }

  /// Relaunch, a story started here, then the SDK finds our own queue further on.
  @Test(arguments: [true, false]) func aResumeUnderAStoryStartedHereLeavesBothPlaying(late: Bool)
    async throws
  {
    let marker = FakeResumeMarker(Date().addingTimeInterval(-7200))
    marker.nonce = "ours"
    let rig = try await Rig(launchHold: .milliseconds(10), resumeMarker: marker)
    try await Task.sleep(for: .milliseconds(40))
    await rig.h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    let media = ReceiverMedia(
      url: nil, status: .playing(50), item: RemoteItem(episodeId: e02, itemId: 9, nonce: "ours"))
    await rig.send(.starting)
    await rig.send(
      .started(
        deviceName: "Living Room", receiver: late ? nil : media, resumed: true, deviceID: living))
    if late { await rig.send(.receiverReported(media)) }
    #expect(rig.remote.loads.isEmpty)
    #expect(rig.h.player.isPlaying)
    #expect(rig.model.notice != nil)
    #expect(rig.model.reconnectOffer == "Living Room")
  }

  /// The button showed Pause: the tap is a pause, wherever the story is by the time it runs.
  @Test func aPauseTappedAsTheStoryComesBackNeverStartsThePhone() async throws {
    var hits: [Int] = []
    for yields in 0..<40 {
      let rig = try await casting()
      await rig.send(.suspendReported(.networkError))
      await rig.send(.suspended)
      rig.model.send(.ended)
      for _ in 0..<yields { await Task.yield() }
      guard rig.h.engine.isPlaying else { continue }  // the button shows Pause
      await rig.h.engine.togglePlayPause()
      await rig.model.send(.audioKeyChanged).value
      if rig.h.player.isPlaying { hits.append(yields) }
    }
    #expect(hits.isEmpty)
  }

  // MARK: Relaunched, and a session that was left

  func relaunched(
    hold: Duration = .milliseconds(100), wait: Duration = .seconds(60),
    launch: Duration = .seconds(60)
  ) async throws -> Rig {
    let marker = FakeResumeMarker(Date().addingTimeInterval(-7200))
    marker.nonce = "ours"
    return try await Rig(
      receiverWait: wait, commandHold: hold, launchHold: launch, resumeMarker: marker)
  }
  func media(_ nonce: String) -> ReceiverMedia {
    ReceiverMedia(
      url: nil, status: .playing(50), item: RemoteItem(episodeId: e02, itemId: 9, nonce: nonce))
  }
  func resumed(_ rig: Rig, _ m: ReceiverMedia?) async {
    await rig.send(.resuming(deviceName: "Living Room", deviceID: living))
    await rig.send(
      .started(deviceName: "Living Room", receiver: m, resumed: true, deviceID: living))
  }

  /// The speaker said nothing after a relaunch: Reconnect asks it again, and the tap waits.
  @Test func reconnectAfterASilentRelaunchAsksTheSpeakerAgain() async throws {
    let rig = try await relaunched(hold: .milliseconds(300))
    await resumed(rig, nil)
    let t = Task { await rig.h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected) }
    await waitUntil("asks") { rig.model.question != nil }
    let refreshes = rig.refreshes
    rig.model.answer(.reconnect)
    await waitUntil("asked the speaker") { rig.refreshes == refreshes + 1 }
    await rig.send(.receiverReported(media("ours")))
    _ = await t.value
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(rig.h.engine.current?.id == e01, "the story tapped, on our own queue's speaker")
    #expect(!rig.h.player.isPlaying)
  }

  /// Its status comes only after the app stopped waiting.
  @Test func ourOwnQueueReportedLateIsStillAdopted() async throws {
    let rig = try await relaunched(wait: .milliseconds(50))
    await resumed(rig, nil)
    await waitUntil("silent") { rig.model.isDetached }
    await rig.send(.receiverReported(media("ours")))
    #expect(rig.h.engine.current?.id == e02)
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(rig.model.notice == nil)
  }

  /// The story plays here and the speaker is someone else's: its connection is of no concern.
  @Test(arguments: [true, false]) func aSlowResumeOfASpeakerWeLeftNeverStopsThePhonesCommands(
    slowOnly: Bool
  ) async throws {
    let rig = try await relaunched(launch: .milliseconds(5))
    try await Task.sleep(for: .milliseconds(30))
    await rig.h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    await resumed(rig, foreign(e02))
    #expect(rig.model.isDetached)
    #expect(rig.h.player.isPlaying)
    rig.model.noteAppBackgrounded()
    await rig.send(.suspendReported(.networkError))
    await rig.send(.suspended)
    await rig.send(.resuming(deviceName: "Living Room", deviceID: living))
    await rig.h.engine.next()  // lock screen, the story plays here
    #expect(rig.h.engine.current?.id == e02)
    if !slowOnly {
      await rig.send(
        .started(deviceName: "Living Room", receiver: foreign(e02), resumed: true, deviceID: living)
      )
      let was = rig.h.engine.current?.id
      await rig.h.engine.next()
      #expect(rig.h.engine.current?.id != was)
      print("P2b canPlayHere \(rig.model.canPlayHere) notice \(rig.model.notice ?? "-")")
    }
  }

  /// The same after Play on this phone on a speaker that said nothing.
  @Test func aSlowResumeAfterPlayHereNeverStopsThePhonesCommands() async throws {
    let rig = try await relaunched()
    await resumed(rig, nil)
    let t = Task { await rig.h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected) }
    await waitUntil("asks") { rig.model.question != nil }
    rig.model.answer(.playHere)
    _ = await t.value
    #expect(rig.h.player.isPlaying)
    rig.model.noteAppBackgrounded()
    await rig.send(.suspended)
    await rig.send(.resuming(deviceName: "Living Room", deviceID: living))
    await rig.h.engine.next()
    #expect(rig.h.engine.current?.id == e02)
  }

  /// A story started here after a relaunch, then Reconnect to the speaker with our queue.
  @Test func reconnectAfterARelaunchFollowsOurOwnQueue() async throws {
    let rig = try await relaunched(launch: .milliseconds(5))
    try await Task.sleep(for: .milliseconds(30))
    await rig.h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    await resumed(rig, media("ours"))
    #expect(rig.model.reconnectOffer == "Living Room")
    await rig.send(.reconnectRequested)
    await rig.h.engine.flush()
    #expect(rig.h.engine.current?.id == e02)
    #expect(rig.h.engine.isPlaying)
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(!rig.h.player.isPlaying)
  }

  /// Nothing loaded, and the session drops and resumes onto another sender's media.
  @Test func aSessionThatDropsWhileWaitingNeverLoadsOverAnotherSender() async throws {
    let rig = try await relaunched(hold: .seconds(5))
    await resumed(rig, nil)
    await rig.send(.suspendReported(.networkError))
    await rig.send(.suspended)
    let t = Task { await rig.h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected) }
    await waitUntil("held") { rig.model.isHoldingCommand }
    await resumed(rig, foreign(e02))
    await waitUntil("asks or loads") { rig.model.question != nil || !rig.remote.loads.isEmpty }
    #expect(rig.remote.loads.isEmpty)
    rig.model.answer(.cancel)
    _ = await t.value
  }

  /// An idle speaker may answer without a status: the tap waiting after a relaunch goes there.
  @Test func aRelaunchOntoAnIdleSpeakerCastsTheTap() async throws {
    let rig = try await relaunched(hold: .seconds(5))
    await resumed(rig, nil)
    let t = Task {
      await rig.h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    }
    await waitUntil("held") { rig.model.isHoldingCommand }
    await rig.send(.receiverHadNoStatus)
    #expect(await t.value)
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(rig.remote.loads.count == 1)
  }

  /// With a story on the speaker that answer is no reason to end anything.
  @Test func anAnswerWithoutAStatusNeverEndsAStorysSession() async throws {
    let rig = try await casting(commandHold: .seconds(5))
    await rig.send(.suspended)
    await rig.send(.resuming(deviceName: "Living Room", deviceID: living))
    await rig.send(
      .started(deviceName: "Living Room", receiver: nil, resumed: true, deviceID: living))
    await rig.send(.receiverHadNoStatus)
    #expect(rig.endSessionCalls + rig.stopCastingCalls + rig.disconnectCalls == 0)
    #expect(rig.h.engine.activePlayerKind == .remote)
  }

  /// Play on this phone was chosen, and only then does the silent speaker report our old queue.
  @Test func aLateStatusNeverOverridesPlayHere() async throws {
    for yields in 0..<20 {
      let rig = try await relaunched()
      await resumed(rig, nil)
      let t = Task {
        await rig.h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
      }
      await waitUntil("asks") { rig.model.question != nil }
      rig.model.answer(.playHere)
      for _ in 0..<yields { await Task.yield() }
      await rig.send(.receiverReported(media("ours")))
      _ = await t.value
      await rig.h.engine.flush()
      #expect(rig.h.player.isPlaying, "after \(yields) yields")
      #expect(rig.remote.loads.isEmpty)
    }
  }

  /// Reconnect to our old queue when there is nothing on it to follow: the phone's story stays.
  @Test(arguments: ["ended", "buffering", "nobody"])
  func reconnectNeverTradesThePhonesStoryForNothing(kind: String) async throws {
    let rig = try await relaunched(launch: .milliseconds(5))
    try await Task.sleep(for: .milliseconds(30))
    await rig.h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    let ours = media("ours")
    await resumed(rig, ours)
    let status: RemoteStatus =
      kind == "ended" ? .ended : kind == "buffering" ? .buffering : .playing(50)
    rig.remote.cache(status, item: ours.item)
    if kind == "nobody" { rig.listeners = [] }
    await rig.send(.reconnectRequested)
    await rig.h.engine.flush()
    #expect(rig.h.engine.current?.id == e01)
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(rig.h.player.isPlaying)
    #expect(rig.model.notice?.contains("Living Room") == true)
    #expect(rig.model.reconnectOffer == "Living Room")
    #expect(rig.remote.loads.isEmpty)
  }

  /// The last story ended on the speaker, and someone else plays there when the session is back.
  @Test(arguments: [true, false])
  func playAfterAFinishedStoryNeverLoadsOverAnotherSender(late: Bool) async throws {
    let rig = try await Rig(commandHold: .milliseconds(300))
    await rig.h.engine.play(list: [e01], shuffled: false, listeners: [a])
    await rig.send(.started(deviceName: "Living Room", deviceID: living))
    await rig.report(.playing(410), item: rig.own(e01, 1))
    await rig.report(.ended, item: rig.own(e01, 1))
    #expect(!rig.h.engine.isLoaded)
    await rig.send(.suspended)
    let loads = rig.remote.loads.count
    await resumed(rig, late ? nil : foreign(e02))
    if late { await rig.send(.receiverReported(foreign(e02))) }
    let t = Task { await rig.h.engine.togglePlayPause() }
    await waitUntil("asks, loads or plays") {
      rig.model.question != nil || rig.remote.loads.count > loads || rig.h.player.isPlaying
    }
    #expect(rig.remote.loads.count == loads)
    rig.model.answer(.cancel)
    _ = await t.value
  }

  /// The same, but the speaker still shows our own finished queue: it is still ours.
  @Test func aFinishedQueueOfOursIsNotSomeoneElses() async throws {
    let rig = try await Rig(commandHold: .milliseconds(300))
    await rig.h.engine.play(list: [e01], shuffled: false, listeners: [a])
    await rig.send(.started(deviceName: "Living Room", deviceID: living))
    await rig.report(.playing(410), item: rig.own(e01, 1))
    await rig.report(.ended, item: rig.own(e01, 1))
    await rig.send(.suspended)
    await resumed(rig, ReceiverMedia(url: nil, status: .ended, item: rig.own(e01, 1)))
    #expect(!rig.model.isDetached)
    #expect(rig.h.engine.activePlayerKind == .remote)
  }

  /// Reconnect tapped while a story is starting here never hands it over another sender's media.
  @Test func reconnectWhileAStoryStartsNeverLoadsOverAnotherSender() async throws {
    for yields in 0..<30 {
      let rig = try await relaunched(hold: .milliseconds(200))
      await resumed(rig, foreign(e02))
      let t = Task {
        await rig.h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
      }
      for _ in 0..<yields { await Task.yield() }
      await rig.send(.reconnectRequested)
      _ = await t.value
      await rig.h.engine.flush()
      #expect(rig.remote.loads.isEmpty, "after \(yields) yields")
    }
  }
}
