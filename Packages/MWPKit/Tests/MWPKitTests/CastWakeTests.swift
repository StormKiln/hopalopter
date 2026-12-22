import Foundation
import MWPCore
import Testing

@testable import MWPKit

/// A resume marker tests set by hand.
@MainActor final class FakeResumeMarker: CastResumeMarking {
  var date: Date?
  var nonce: String?
  init(_ date: Date? = nil) { self.date = date }
  func load() -> Date? { date }
  func save(_ date: Date?) {
    self.date = date
    if date == nil { nonce = nil }
  }
  func loadQueueNonce() -> String? { nonce }
  func saveQueueNonce(_ nonce: String?) { self.nonce = nonce }
}

/// #101: the phone is locked mid-cast and woken later; skipping then played on the phone while
/// the speaker kept the old story. The real `CastAudioPlayer` runs against `FakeRemoteMedia`.
///
/// Two ways in, both about the engine choosing a player (`activePlayerKind`) while the Cast
/// session is not settled: the session was lost (the SDK ended it, the speaker was not stopped
/// and keeps its queue), or it is being resumed (the SDK's callback is on its way).
@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct CastWakeTests {
  typealias Rig = CastSessionModelTests.Rig
  let e01 = "legends-s1-e01"
  let e02 = "legends-s1-e02"
  let s2e01 = "legends-s2-e01"
  let t01 = "tales-s1-e01"
  let living = "living-room-id"
  let lostNotice = "Lost connection to Living Room."
  let stoppedNotice = "Living Room stopped. The story is paused here."
  let unreachableNotice = "Couldn\u{2019}t reach Living Room. It may still be playing."

  /// Casting e01 from 300, the speaker at 410.
  func casting(
    commandHold: Duration = .seconds(60), lostWindow: Duration = .seconds(300)
  ) async throws -> Rig {
    let rig = try await Rig(commandHold: commandHold, lostWindow: lostWindow)
    await rig.playLocally(at: 300)
    await rig.send(.started(deviceName: "Living Room", deviceID: living))
    await rig.report(.playing(410))
    // Our application runs there as far as discovery can tell (seen after any loss below, with
    // the status text recorded while connected): a command may join it. Commands never join a
    // speaker that isn't known to be ours (`CastRejoinTests`).
    rig.model.recordSpeakerStatusText("Casting")
    rig.sighting = SpeakerSighting(
      at: Date().addingTimeInterval(3600), isIdle: false, isBusy: true, statusText: "Casting")
    return rig
  }

  /// The SDK gave the session up while the phone was away (the connection dropped): the
  /// speaker is not told. The app is not in front when it is found out, so nothing joins the
  /// speaker again until the app comes to the front or a command asks (`CastRejoinTests`).
  func lose(_ rig: Rig) async {
    rig.model.noteAppBackgrounded()
    await rig.send(.suspendReported(.appBackgrounded))
    await rig.send(.suspended)
    await rig.send(.ending)
    await rig.send(.ended)
  }

  /// Runs `command` as a task and lets it run until it is held (or done).
  func start(_ command: @escaping @MainActor () async -> Void) async -> Task<Void, Never> {
    let task = Task { @MainActor in await command() }
    for _ in 0..<50 { await Task.yield() }
    return task
  }

  /// The speaker joined again, on `id` at `status`, with the queue we loaded.
  func rejoined(_ rig: Rig, on id: String, _ status: RemoteStatus = .playing(500), itemId: Int = 1)
    async
  {
    await rig.send(.starting)
    await rig.send(
      .started(
        deviceName: "Living Room",
        receiver: ReceiverMedia(url: nil, status: status, item: rig.own(id, itemId)),
        resumed: true, deviceID: living))
  }

  // MARK: The session was lost

  @Test func aLostSessionIsSaidSoAndTheStoryIsBackHerePaused() async throws {
    let rig = try await casting()
    await lose(rig)
    #expect(rig.model.state == .idle)
    #expect(rig.model.statusLine == nil)
    #expect(rig.model.notice == lostNotice)
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.stopCastingCalls == 0)
  }

  @Test func nextAfterALostSessionJoinsTheSpeakerAgainAndPlaysThereNotHere() async throws {
    let rig = try await casting()
    await lose(rig)

    let next = await start { await rig.h.engine.next() }
    // Held: nothing plays on the phone while the speaker is being joined.
    #expect(rig.sessionStarts == [living])
    #expect(rig.model.isHoldingCommand)
    #expect(rig.model.statusLine == "Reconnecting to Living Room…")
    #expect(rig.h.engine.current?.id == e01)
    #expect(!rig.h.player.isPlaying)

    await rejoined(rig, on: e01)
    await next.value
    #expect(!rig.model.isHoldingCommand)
    #expect(rig.model.state == .connected(deviceName: "Living Room"))
    #expect(rig.model.notice == nil)
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(rig.h.engine.current?.id == e02)
    #expect(rig.remote.isPlaying)
    #expect(rig.remote.queues.last?.first?.episodeId == e02)
    #expect(!rig.h.player.isPlaying)
    #expect(rig.h.player.loads.count == 2)  // the story and its return here: never e02
  }

  /// #101 with a speaker whose status can't be read: Next from the lock screen is dropped. It
  /// never plays on the phone, and starts no session (it is not the answer to "this replaces
  /// what's playing there").
  @Test func nextAfterALostSessionOnASpeakerNotKnownToBeOursIsDroppedWithTheOffer() async throws {
    let rig = try await casting()
    rig.sighting = SpeakerSighting(
      at: Date().addingTimeInterval(3600), isIdle: false, isBusy: true, statusText: nil)
    await lose(rig)

    await rig.h.engine.next()
    #expect(rig.sessionStarts.isEmpty)
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(rig.h.engine.current?.id == e01)
    #expect(!rig.h.player.isPlaying)
    #expect(rig.model.reconnectOffer == "Living Room")
    #expect(rig.model.notice == lostNotice)
  }

  @Test func everyKindOfStartIsHeldAndFollowsTheSpeaker() async throws {
    let commands: [(String, @MainActor (Rig) async -> Void)] = [
      ("resume", { await $0.h.engine.resume() }),
      ("toggle", { await $0.h.engine.togglePlayPause() }),
      (
        "play",
        {
          await $0.h.engine.play(episodeId: "legends-s2-e01", listeners: [a], reason: .userSelected)
        }
      ),
      (
        "list",
        {
          await $0.h.engine.play(
            list: ["legends-s2-e01", "tales-s1-e01"], shuffled: false, listeners: [a])
        }
      ),
    ]
    for (name, command) in commands {
      let rig = try await casting()
      await lose(rig)
      let task = await start { await command(rig) }
      #expect(rig.sessionStarts == [living], "\(name) joins the speaker first")
      #expect(!rig.h.player.isPlaying, "\(name) held")
      await rejoined(rig, on: e01)
      await task.value
      #expect(rig.h.engine.activePlayerKind == .remote, "\(name) lands on the speaker")
      #expect(!rig.h.player.isPlaying, "\(name) not on the phone")
      #expect(rig.remote.isPlaying, "\(name) plays on the speaker")
    }
  }

  @Test func previousIsHeldToo() async throws {
    let rig = try await casting()
    await lose(rig)
    let task = await start { await rig.h.engine.previous() }
    #expect(rig.sessionStarts == [living])
    await rejoined(rig, on: e01)
    await task.value
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(rig.remote.seeks.last == 0)  // past the first seconds: previous restarts the story
    #expect(!rig.h.player.isPlaying)
  }

  @Test func pausingIsNeverHeld() async throws {
    let rig = try await casting()
    await rig.send(.suspended)
    await rig.h.engine.pause()  // returns at once although the session is suspended
    #expect(!rig.h.engine.isPlaying)
  }

  // MARK: Only a broken connection is a loss (F1)

  @Test func aSessionThatEndsWithoutEverBeingSuspendedIsNotALoss() async throws {
    let rig = try await casting()
    await rig.send(.ending)
    await rig.send(.ended)  // someone else cast, or "Hey Google, stop"
    #expect(rig.model.notice == stoppedNotice)  // never silent
    await rig.h.engine.next()
    #expect(rig.sessionStarts.isEmpty)
    #expect(rig.h.player.isPlaying)
  }

  @Test(arguments: [20, 21, 104, 105, 106, 107, 108])
  func aSessionEndedBecauseTheReceiverApplicationIsGoneIsNotALoss(code: Int) async throws {
    let rig = try await casting()
    await rig.send(.suspendReported(.networkError))
    await rig.send(.suspended)
    await rig.send(.endReported(CastSessionEndError(code: code, isCastError: true)))
    await rig.send(.ended)
    #expect(rig.model.notice == stoppedNotice)
    await rig.h.engine.next()
    #expect(rig.sessionStarts.isEmpty)
    #expect(rig.h.player.isPlaying)
  }

  @Test(arguments: [1, 2, 92])
  func aBrokenConnectionIsALossEvenWithoutASuspension(code: Int) async throws {
    let rig = try await casting()
    await rig.send(.endReported(CastSessionEndError(code: code, isCastError: true)))
    await rig.send(.ended)
    #expect(rig.model.notice == lostNotice)
  }

  @Test func anErrorOfAnotherDomainSaysNothingAboutTheReceiver() async throws {
    let rig = try await casting()
    // A code 21 that isn't the SDK's own is not "application not running"; without a
    // suspension it is no loss either.
    await rig.send(.endReported(CastSessionEndError(code: 21, isCastError: false)))
    await rig.send(.ended)
    #expect(rig.model.notice == stoppedNotice)  // not a loss: the speaker was let go
  }

  @Test func aStartToAnotherSpeakerThatFailsStillForgetsTheLostOne() async throws {
    let rig = try await casting()
    await lose(rig)
    await rig.send(.starting)  // the user picked the kitchen
    await rig.send(.startFailed)
    await rig.h.engine.next()
    #expect(rig.sessionStarts.isEmpty, "never back to the living room")
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(rig.h.player.isPlaying)
  }

  // MARK: Pause while joining again, and a run that finished on the speaker

  @Test func aPauseWhileTheSpeakerIsBeingJoinedKeepsItPausedOnceItIsAdopted() async throws {
    let rig = try await casting()
    await lose(rig)
    let next = await start { await rig.h.engine.next() }
    await rig.h.engine.pause()
    let pauses = rig.remote.pauseCount
    await rejoined(rig, on: e01, .playing(500))  // the speaker was playing all along
    await next.value
    await rig.h.engine.flush()
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.remote.pauseCount > pauses, "the speaker was told to pause")
    #expect(rig.h.engine.current?.id == e01)
  }

  @Test func aRunThatFinishedOnTheSpeakerIsOverNotReloaded() async throws {
    let rig = try await casting()
    rig.h.engine.sleepTimer.set(.stories(2))
    await rig.h.engine.flush()
    await lose(rig)
    let queues = rig.remote.queues.count
    let task = await start { await rig.h.engine.resume() }
    await rig.send(.starting)
    // The speaker played the last queue item out and went idle: no item to name.
    await rig.send(
      .started(
        deviceName: "Living Room",
        receiver: ReceiverMedia(url: nil, status: .ended, item: nil), resumed: true,
        deviceID: living))
    await task.value
    #expect(rig.h.engine.sleepTimer.mode == .off)
    #expect(rig.remote.queues.count == queues, "the stale story is not loaded again")
  }

  @Test func pickingAnotherSpeakerAfterALossForgetsTheLostOne() async throws {
    let rig = try await casting()
    await lose(rig)
    await rig.send(.starting)  // the user chose the kitchen in the chooser
    #expect(rig.model.notice == nil)
    await rig.send(.started(deviceName: "Kitchen", deviceID: "kitchen"))
    #expect(rig.model.state == .connected(deviceName: "Kitchen"))
    await rig.send(.stopRequested)
    await rig.send(.ending)
    await rig.send(.ended)
    await rig.h.engine.next()
    #expect(rig.sessionStarts.isEmpty, "never back to the living room")
    #expect(rig.h.player.isPlaying)
  }

  @Test func aSpeakerTheUserStoppedIsNotJoinedAgain() async throws {
    let rig = try await casting()
    await rig.send(.stopRequested)
    await rig.send(.ending)
    await rig.send(.ended)
    #expect(rig.model.notice == nil)
    await rig.h.engine.next()
    #expect(rig.sessionStarts.isEmpty)
    #expect(rig.h.player.isPlaying)
  }

  @Test func aMoveToAnotherSpeakerIsNotALoss() async throws {
    let rig = try await casting()
    await rig.send(.moveRequested(deviceID: "kitchen", name: "Kitchen"))
    await rig.send(.ended)
    #expect(rig.model.notice == nil)
    #expect(rig.sessionStarts == ["kitchen"])
    await rig.send(.started(deviceName: "Kitchen", deviceID: "kitchen"))
    await rig.h.engine.next()
    #expect(rig.sessionStarts == ["kitchen"])
    #expect(rig.h.engine.activePlayerKind == .remote)
  }

  @Test func aFailedHandoverIsNotALoss() async throws {
    let failing = FailingRemotePlayer()
    let rig = try await Rig(castPlayer: failing)
    await rig.playLocally(at: 120)
    await rig.send(.started(deviceName: "Living Room", deviceID: living))
    await rig.send(.ending)
    await rig.send(.ended)
    #expect(rig.model.notice == nil)
    await rig.h.engine.next()
    #expect(rig.sessionStarts.isEmpty)
    #expect(rig.h.player.isPlaying)
  }

  // MARK: Joining the speaker again (F2, F3)

  @Test func joiningAgainFollowsWhereTheSpeakerWentAndDoesNotReloadTheStaleStory() async throws {
    let rig = try await casting()
    rig.h.engine.sleepTimer.set(.stories(3))
    await rig.h.engine.flush()
    await lose(rig)  // the speaker goes on from e01 to s2e01 during the lock
    let loads = rig.remote.loads.count

    let resume = await start { await rig.h.engine.resume() }
    #expect(rig.sessionStarts == [living])
    await rejoined(rig, on: s2e01, .playing(30), itemId: 3)
    await resume.value
    await rig.h.engine.flush()

    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(rig.h.engine.current?.id == s2e01)
    #expect(rig.h.engine.position == 30)
    #expect(rig.remote.loads.count == loads, "the speaker's queue is followed, not replaced")
    #expect(rig.remote.adoptions.count == 1)
    #expect(try await rig.h.listens(a, e01) == 1)
    #expect(try await rig.h.listens(a, e02) == 1)
    #expect(try await rig.h.listens(a, s2e01) == 0)
    #expect(rig.h.engine.sleepTimer.mode == .stories(3))
    #expect(rig.h.engine.sleepTimer.storiesStarted == 3)
    #expect(!rig.h.player.isPlaying)
  }

  @Test func joiningAgainWaitsForTheReceiversStatusBeforeTheCommandRuns() async throws {
    let rig = try await casting()
    await lose(rig)
    let next = await start { await rig.h.engine.next() }
    await rig.send(.starting)
    await rig.send(
      .started(deviceName: "Living Room", receiver: nil, resumed: true, deviceID: living))
    for _ in 0..<50 { await Task.yield() }
    #expect(rig.model.isHoldingCommand, "the receiver hasn't said what it is on")
    #expect(rig.remote.queues.count == 1)

    await rig.send(
      .receiverReported(ReceiverMedia(url: nil, status: .playing(900), item: rig.own(e02, 2))))
    await next.value
    #expect(rig.h.engine.current?.id == s2e01)  // Next from where the speaker is
    #expect(rig.remote.queues.last?.first?.episodeId == s2e01)
    #expect(!rig.h.player.isPlaying)
  }

  /// A command that joined the speaker again finds another sender's queue on it: that is left
  /// alone (never loaded over), and the command is dropped (the phone is locked).
  @Test func joiningAgainNeverLoadsOverASpeakerThatIsNotOurs() async throws {
    let rig = try await casting()
    await lose(rig)
    let task = await start { await rig.h.engine.resume() }
    try await waitFor { rig.model.isHoldingCommand }
    let pauses = rig.remote.pauseCount
    await rig.send(.starting)
    await rig.send(
      .started(
        deviceName: "Living Room",
        receiver: ReceiverMedia(
          url: nil, status: .playing(5), item: RemoteItem(episodeId: e02, itemId: 1, nonce: "x")),
        resumed: true, deviceID: living))
    await rig.send(.ending)
    await rig.send(.ended)
    await task.value
    #expect(rig.remote.queues.count == 1, "nothing loaded over theirs")
    #expect(rig.remote.pauseCount == pauses, "theirs is not paused")
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(!rig.h.player.isPlaying, "never on the phone by itself")
  }

  @Test func ifTheSpeakerIsNotFoundYetItIsTriedAgainWithinTheHold() async throws {
    let rig = try await casting()
    await lose(rig)
    rig.startSessionResult = false  // discovery hasn't found it again
    let next = await start { await rig.h.engine.next() }
    try await waitFor { rig.sessionStarts.count > 2 }
    #expect(rig.sessionStarts.count > 2, "tried again")
    #expect(!rig.h.player.isPlaying)
    let failedTries = rig.sessionStarts.count
    rig.startSessionResult = true  // found
    try await waitFor { rig.sessionStarts.count > failedTries }
    let tries = rig.sessionStarts.count
    #expect(rig.model.isRejoining)
    await rejoined(rig, on: e01)
    await next.value
    #expect(rig.sessionStarts.count == tries, "no more tries once a session is on its way")
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(rig.h.engine.current?.id == e02)
  }

  @Test func ifTheSpeakerIsNeverFoundTheCommandIsDroppedAndSaysSo() async throws {
    let rig = try await casting(commandHold: .milliseconds(150))
    await lose(rig)
    rig.startSessionResult = false
    await rig.h.engine.next()
    #expect(rig.sessionStarts.count > 1)
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(rig.h.engine.current?.id == e01)
    #expect(!rig.h.player.isPlaying)
    #expect(rig.model.notice == unreachableNotice)
    let tries = rig.sessionStarts.count
    await rig.h.engine.next()  // the next tap tries again: our queue still shows there
    #expect(rig.sessionStarts.count > tries)
    #expect(!rig.h.player.isPlaying)
  }

  @Test func ifJoiningFailsTheCommandIsDropped() async throws {
    let rig = try await casting()
    await lose(rig)
    let next = await start { await rig.h.engine.next() }
    #expect(rig.sessionStarts == [living])
    await rig.send(.starting)
    await rig.send(.startFailed)
    await next.value
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(!rig.h.player.isPlaying)
    #expect(rig.model.notice == unreachableNotice)
  }

  @Test func ifJoiningNeverAnswersTheCommandIsDroppedAfterTheHold() async throws {
    let rig = try await casting(commandHold: .milliseconds(100))
    await lose(rig)
    await rig.h.engine.next()
    #expect(rig.sessionStarts == [living])
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(!rig.h.player.isPlaying)
    #expect(rig.model.notice == unreachableNotice)
    // The late session is still the join: the speaker is followed.
    await rig.send(.started(deviceName: "Living Room", deviceID: living))
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(rig.model.notice == nil)
  }

  // MARK: The session is being resumed

  @Test func theChipSaysReconnectingWhileTheSdkResumesTheSession() async throws {
    let rig = try await casting()
    await rig.send(.suspended)
    await rig.send(.starting)  // willResumeCastSession
    #expect(rig.model.state == .suspended(deviceName: "Living Room"))
    #expect(rig.model.statusLine == "Reconnecting to Living Room…")
    // The SDK may resume a session whose end it never reported as a suspension.
    let other = try await casting()
    await other.send(.starting)
    #expect(other.model.statusLine == "Reconnecting to Living Room…")
    #expect(other.h.engine.activePlayerKind == .remote)
  }

  @Test func nextWhileTheSessionResumesWaitsAndThenFollowsTheSpeaker() async throws {
    let rig = try await casting()
    await rig.send(.suspended)
    await rig.send(.starting)
    let loads = rig.remote.loads.count
    let next = await start { await rig.h.engine.next() }
    #expect(rig.remote.loads.count == loads, "nothing is sent to a speaker that is reconnecting")
    #expect(rig.h.engine.current?.id == e01)

    // The speaker is still on e01 (the queue's item 1).
    await rig.send(
      .started(
        deviceName: "Living Room",
        receiver: ReceiverMedia(url: nil, status: .playing(500), item: rig.own(e01, 1)),
        resumed: true, deviceID: living))
    await next.value
    #expect(rig.model.state == .connected(deviceName: "Living Room"))
    #expect(rig.h.engine.current?.id == e02)
    #expect(rig.remote.isPlaying)
    #expect(rig.remote.queues.last?.first?.episodeId == e02)
    #expect(!rig.h.player.isPlaying)
    #expect(rig.h.engine.activePlayerKind == .remote)
  }

  @Test func relaunchedAStoryChosenBeforeTheResumeWaitsForItAndPlaysOnTheSpeaker() async throws {
    // The app was killed while casting: nothing is loaded, the SDK resumes the session a moment
    // after the user is in the app.
    let marker = FakeResumeMarker(Date().addingTimeInterval(-600))
    marker.nonce = "ours"
    let rig = try await Rig(resumeMarker: marker)
    await rig.send(.resuming(deviceName: "Living Room", deviceID: living))  // willResumeCastSession
    let play = await start {
      await rig.h.engine.play(episodeId: "legends-s2-e01", listeners: [a], reason: .userSelected)
    }
    #expect(rig.h.player.loads.isEmpty, "nothing starts on the phone before the resume lands")
    #expect(!rig.h.engine.isLoaded)

    await rig.send(
      .started(
        deviceName: "Living Room",
        receiver: ReceiverMedia(
          url: nil, status: .playing(500),
          item: RemoteItem(episodeId: e01, itemId: 1, nonce: "ours")),
        resumed: true, deviceID: living))
    await play.value
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(rig.h.engine.current?.id == "legends-s2-e01")
    #expect(rig.remote.queues.last?.first?.episodeId == "legends-s2-e01")
    #expect(rig.h.player.loads.isEmpty)
  }

  @Test func aResumeThatNeverComesLetsTheCommandGoAheadAfterTheHold() async throws {
    let rig = try await Rig(commandHold: .milliseconds(100))
    await rig.send(.starting)
    await rig.h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(rig.h.player.isPlaying)
  }

  @Test func aResumeThatFailsBringsTheStoryBackHereAndSaysSo() async throws {
    let rig = try await casting()
    await rig.send(.suspended)
    await rig.send(.starting)
    await rig.send(.startFailed)
    #expect(rig.model.state == .idle)
    #expect(rig.h.engine.activePlayerKind == .local)  // not left on a speaker that is out of reach
    #expect(rig.model.notice == lostNotice)
    #expect(!rig.h.engine.isPlaying)
  }

  @Test func aSuspendedSessionThatDoesNotComeBackIsGivenUpAsUnreachable() async throws {
    let rig = try await casting(commandHold: .milliseconds(100))
    await rig.send(.suspendReported(.networkNotReachable))
    await rig.send(.suspended)
    let next = await start { await rig.h.engine.next() }
    try await waitFor { rig.model.question != nil }
    rig.model.answer(.cancel)
    await next.value
    // The command asks; the SDK still keeps the session suspended, so the state stays and Stop
    // casting is still there.
    #expect(rig.model.state == .suspended(deviceName: "Living Room"))
    #expect(rig.model.statusLine == "Reconnecting to Living Room…")
    #expect(rig.model.notice == unreachableNotice)
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(!rig.h.player.isPlaying)
    #expect(rig.h.engine.current?.id == e01)
    await rig.send(.stopRequested)
    #expect(rig.stopCastingCalls == 1)
  }

  /// Suspended past the hold, and the user chose this phone: the command plays here.
  func playedHereAfterGivingUp(_ rig: Rig) async throws {
    await rig.send(.suspendReported(.networkError))
    await rig.send(.suspended)
    let next = await start { await rig.h.engine.next() }
    try await waitFor { rig.model.question != nil }
    #expect(!rig.h.player.isPlaying, "nothing on the phone before the answer")
    rig.model.answer(.playHere)
    await next.value
  }

  @Test func choosingThisPhonePlaysTheCommandHereAndLeavesTheSession() async throws {
    let rig = try await casting(commandHold: .milliseconds(100))
    try await playedHereAfterGivingUp(rig)
    #expect(rig.h.engine.current?.id == e02, "the story asked for, not the old one")
    #expect(rig.h.player.isPlaying)
    #expect(rig.model.notice == nil)
    #expect(rig.disconnectCalls == 1, "a resume must not take the story off the phone")
    let clock = ContinuousClock()
    let took = await clock.measure { await rig.h.engine.next() }
    #expect(took < .milliseconds(90), "later commands are not held")
    #expect(rig.h.engine.current?.id == s2e01)
  }

  @Test func theSdkEndingTheGivenUpSessionLeavesTheStoryWhereItIs() async throws {
    let rig = try await casting(commandHold: .milliseconds(100))
    try await playedHereAfterGivingUp(rig)
    await rig.send(.ending)
    await rig.send(.ended)
    #expect(rig.model.state == .idle)
    #expect(rig.model.notice == nil)
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(rig.h.engine.current?.id == e02)
    #expect(rig.h.player.isPlaying, "the story playing here is not paused by the end")
    #expect(rig.sessionStarts.isEmpty)
  }

  /// The speaker went on with our queue while it was out of reach: when the SDK gets it back it
  /// is followed, never loaded over with the story this phone last heard.
  @Test func aResumeAfterTheGiveUpFollowsTheSpeaker() async throws {
    let rig = try await casting(commandHold: .milliseconds(100))
    await rig.send(.suspendReported(.networkError))
    await rig.send(.suspended)
    rig.model.noteAppBackgrounded()
    await rig.h.engine.next()  // dropped
    #expect(rig.h.engine.activePlayerKind == .local)
    let loads = rig.remote.loads.count
    await rejoined(rig, on: e02, .playing(70), itemId: 2)
    await rig.h.engine.flush()
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(rig.model.notice == nil)
    #expect(rig.h.engine.current?.id == e02)
    #expect(rig.remote.loads.count == loads)
  }

  @Test func aCommandIsDroppedWhateverTheSuspensionsReason() async throws {
    let rig = try await casting(commandHold: .milliseconds(100))
    await rig.send(.suspendReported(.other))
    await rig.send(.suspended)
    rig.model.noteAppBackgrounded()
    await rig.h.engine.next()
    #expect(rig.model.notice == unreachableNotice)
    #expect(rig.h.engine.current?.id == e01)
    #expect(!rig.h.player.isPlaying)
  }

  @Test func commandsHeldWhileEndingRunOnceItsOver() async throws {
    let rig = try await casting()
    await rig.send(.stopRequested)
    await rig.send(.ending)
    let first = await start { await rig.h.engine.next() }
    #expect(rig.h.engine.current?.id == e01)
    await rig.send(.ended)
    await first.value
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(rig.h.engine.current?.id == e02)
    #expect(rig.h.player.isPlaying)
  }

  // MARK: A launch with a session to resume (F4)

  @Test func aTapBeforeTheSdkSaysAnythingWaitsWhenASessionWasLive() async throws {
    let marker = FakeResumeMarker(Date().addingTimeInterval(-60))
    marker.nonce = "ours"
    let rig = try await Rig(launchHold: .seconds(60), resumeMarker: marker)
    let play = await start {
      await rig.h.engine.play(episodeId: "legends-s2-e01", listeners: [a], reason: .userSelected)
    }
    #expect(rig.h.player.loads.isEmpty, "before willResume: still nothing on the phone")
    #expect(rig.model.isHoldingCommand)
    await rig.send(.resuming(deviceName: "Living Room", deviceID: living))
    await rig.send(
      .started(
        deviceName: "Living Room",
        receiver: ReceiverMedia(
          url: nil, status: .playing(500),
          item: RemoteItem(episodeId: e01, itemId: 1, nonce: "ours")),
        resumed: true, deviceID: living))
    await play.value
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(rig.h.engine.current?.id == s2e01)
    #expect(rig.h.player.loads.isEmpty)
  }

  @Test func aTapBeforeTheSdkSaysAnythingWaitsWhenABedtimeRunIsSaved() async throws {
    let store = FakeBedtimeStore()
    let clock = HandClock()
    _ = try await CastBedtimeTests().firstLaunch(2, store: store, clock: clock)
    let rig = try await Rig(
      launchHold: .seconds(60), bedtimeStore: store, bedtimeNow: { clock.date })
    #expect(rig.h.engine.sleepTimer.pendingRun != nil)
    let play = await start {
      await rig.h.engine.play(episodeId: "legends-s2-e01", listeners: [a], reason: .userSelected)
    }
    #expect(rig.h.player.loads.isEmpty)
    #expect(rig.h.engine.sleepTimer.pendingRun != nil, "a local start would have dropped the run")
    await rig.send(.startFailed)  // the SDK found nothing to resume
    await play.value
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(rig.h.player.isPlaying)
  }

  @Test func withNoSessionToResumeATapIsNeverHeld() async throws {
    let rig = try await Rig(launchHold: .seconds(60), resumeMarker: FakeResumeMarker(nil))
    await rig.h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    #expect(rig.h.player.isPlaying)
    let old = try await Rig(
      launchHold: .seconds(60), resumeMarker: FakeResumeMarker(Date().addingTimeInterval(-86400)))
    await old.h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    #expect(old.h.player.isPlaying)
  }

  @Test func theLaunchWaitEndsOnItsOwnWhenTheSdkSaysNothing() async throws {
    let marker = FakeResumeMarker(Date())
    let rig = try await Rig(launchHold: .milliseconds(100), resumeMarker: marker)
    await rig.h.engine.play(episodeId: e01, listeners: [a], reason: .userSelected)
    #expect(rig.h.player.isPlaying)
    await rig.h.engine.next()  // the wait is over: no more holding
    #expect(rig.h.engine.current?.id == e02)
  }

  @Test func theMarkerFollowsTheSession() async throws {
    let marker = FakeResumeMarker()
    let rig = try await Rig(resumeMarker: marker)
    await rig.playLocally(at: 100)
    await rig.send(.started(deviceName: "Living Room", deviceID: living))
    #expect(marker.date != nil)
    marker.date = nil
    rig.model.noteAppBackgrounded()
    #expect(marker.date != nil)
    await rig.send(.stopRequested)
    #expect(marker.date == nil)
    await rig.send(.ended)

    await rig.send(.started(deviceName: "Living Room", deviceID: living))
    #expect(marker.date != nil)
    await rig.send(.suspended)
    await rig.send(.ended)
    #expect(marker.date == nil, "the SDK has let go of it: nothing to resume")
  }

  // MARK: Intent while a command is held (F5, F6, F8)

  @Test func mashingNextWhileHeldSkipsOnce() async throws {
    let rig = try await casting()
    await lose(rig)
    var tasks: [Task<Void, Never>] = []
    for _ in 0..<5 { tasks.append(await start { await rig.h.engine.next() }) }
    await rejoined(rig, on: e01)
    for task in tasks { await task.value }
    #expect(rig.h.engine.current?.id == e02, "one skip, not five")
    #expect(rig.remote.queues.count == 2)
  }

  @Test func theLatestHeldStartWins() async throws {
    let rig = try await casting()
    await lose(rig)
    let next = await start { await rig.h.engine.next() }
    let pick = await start {
      await rig.h.engine.play(episodeId: "tales-s1-e01", listeners: [a], reason: .userSelected)
    }
    await rejoined(rig, on: e01)
    await next.value
    await pick.value
    #expect(rig.h.engine.current?.id == t01)
    #expect(rig.remote.queues.count == 2)
  }

  /// Home's "Start bedtime" for listener `a`, whose Continue story is the one the rig casts.
  func bedtimeHome(_ rig: Rig) throws -> HomeModel {
    let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
    let selection = ListenerSelection(defaults: defaults)
    selection.toggle(a)
    return HomeModel(
      catalog: rig.h.catalog, engine: rig.h.engine, store: rig.h.store,
      profiles: ProfileService(
        store: rig.h.store, outbox: rig.h.outbox, deviceId: "dev", clock: TickingClock()),
      favourites: FavouritesService(
        store: rig.h.store, outbox: rig.h.outbox, deviceId: "dev", clock: TickingClock()),
      selection: selection, defaults: defaults)
  }

  /// Start bedtime while the lost session is being joined again: the tap is held, and once the
  /// speaker is back the story plays there and the timer is set.
  @Test func startBedtimeHeldForTheSessionPlaysOnTheSpeakerAndThenSetsTheTimer() async throws {
    let rig = try await casting()
    await lose(rig)
    let home = try bedtimeHome(rig)
    let tap = Task { @MainActor in
      await home.startBedtime(
        play: { await rig.h.engine.play(episodeId: $0, listeners: [a], reason: .userSelected) },
        setTimer: { rig.h.engine.sleepTimer.set($0) })
    }
    for _ in 0..<50 { await Task.yield() }
    #expect(rig.model.isHoldingCommand)
    #expect(rig.h.engine.sleepTimer.mode == .off, "nothing is armed while the tap waits")
    #expect(!rig.h.player.isPlaying, "nothing plays on the phone while it waits")

    await rejoined(rig, on: e01)
    #expect(await tap.value == .started)
    await rig.h.engine.flush()
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(!rig.h.player.isPlaying)
    #expect(rig.h.engine.sleepTimer.mode == .stories(2))
    #expect(rig.h.engine.sleepTimer.storiesStarted == 1)
  }

  /// Pause cancels the held start, and e01 is still the loaded story: the timer stays off.
  @Test func startBedtimeCancelledWhileHeldForTheSessionLeavesTheTimerOff() async throws {
    let rig = try await casting()
    await lose(rig)
    let home = try bedtimeHome(rig)
    let tap = Task { @MainActor in
      await home.startBedtime(
        play: { await rig.h.engine.play(episodeId: $0, listeners: [a], reason: .userSelected) },
        setTimer: { rig.h.engine.sleepTimer.set($0) })
    }
    for _ in 0..<50 { await Task.yield() }
    #expect(rig.model.isHoldingCommand)
    await rig.h.engine.pause()
    await rejoined(rig, on: e01)
    #expect(await tap.value == .notStarted)
    await rig.h.engine.flush()
    #expect(rig.h.engine.current?.id == e01)
    #expect(rig.h.engine.sleepTimer.mode == .off)
    #expect(!rig.remote.isPlaying)
  }

  @Test func pausingWhileHeldCancelsTheHeldStarts() async throws {
    let rig = try await casting()
    await lose(rig)
    let next = await start { await rig.h.engine.next() }
    await rig.h.engine.pause()
    await rejoined(rig, on: e01)
    await next.value
    #expect(rig.h.engine.current?.id == e01, "the held Next was cancelled")
    #expect(!rig.remote.isPlaying)
  }

  @Test func stoppingWhileHeldCancelsTheHeldStarts() async throws {
    let rig = try await casting()
    await lose(rig)
    let next = await start { await rig.h.engine.next() }
    await rig.h.engine.stop()
    await rejoined(rig, on: e01)
    await next.value
    // The held Next did not run (the speaker's own story is adopted, as at any relaunch).
    #expect(rig.remote.queues.allSatisfy { $0.first?.episodeId == e01 })
    #expect(rig.h.engine.current?.id == e01)
  }

  @Test func aSecondTapOnPlayWhileHeldIsAPause() async throws {
    let rig = try await casting()
    await lose(rig)
    let play = await start { await rig.h.engine.togglePlayPause() }
    #expect(rig.sessionStarts == [living])
    let again = await start { await rig.h.engine.togglePlayPause() }  // "never mind"
    await again.value
    await rejoined(rig, on: e01)
    await play.value
    #expect(!rig.remote.isPlaying)
    #expect(!rig.h.player.isPlaying)
  }

  @Test func aHeldToggleMeansPlayEvenIfThePlayingStateChangedMeanwhile() async throws {
    let rig = try await casting()
    await lose(rig)
    let play = await start { await rig.h.engine.togglePlayPause() }
    await rejoined(rig, on: e01, .playing(500))  // the speaker is playing when we are back
    await play.value
    #expect(rig.h.engine.isPlaying, "play, not a pause of what the speaker was playing")
  }

  @Test func everyCommandWaitingGoesAheadWhenOneGivesUp() async throws {
    let rig = try await Rig(commandHold: .milliseconds(150))
    await rig.send(.starting)  // the resume never comes
    let first = await start { await rig.h.engine.next() }
    let second = await start {
      await rig.h.engine.play(episodeId: "legends-s2-e01", listeners: [a], reason: .userSelected)
    }
    await first.value
    await second.value
    #expect(!rig.model.isHoldingCommand)
    #expect(rig.h.engine.current?.id == s2e01)
    #expect(rig.h.player.isPlaying)
  }

  @Test func aSessionThatStartsAgainClearsTheNotice() async throws {
    let rig = try await casting()
    await lose(rig)
    #expect(rig.model.notice != nil)
    await rig.send(.starting)  // the user picked the speaker in the chooser
    #expect(rig.model.notice == nil)
  }
}

/// Polls `condition` on the real clock until it holds, for timers the model runs in real time
/// (retries, expiry). Generous on purpose: a loaded CI runner can delay a 10 ms timer a lot.
@MainActor private func waitFor(
  within limit: Duration = .seconds(10), _ condition: @MainActor () -> Bool
) async throws {
  let deadline = ContinuousClock.now + limit
  while !condition(), ContinuousClock.now < deadline {
    try await Task.sleep(for: .milliseconds(10))
  }
}
