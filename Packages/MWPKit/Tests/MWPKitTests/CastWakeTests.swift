import Foundation
import MWPCore
import Testing

@testable import MWPKit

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
  let living = "living-room-id"

  /// Casting e01 from 300, the speaker at 410.
  func casting(commandHold: Duration = .seconds(60)) async throws -> Rig {
    let rig = try await Rig(commandHold: commandHold)
    await rig.playLocally(at: 300)
    await rig.send(.started(deviceName: "Living Room", deviceID: living))
    await rig.report(.playing(410))
    return rig
  }

  /// The SDK gave the session up while the phone was away: the speaker is not told.
  func lose(_ rig: Rig) async {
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

  // MARK: The session was lost

  @Test func aLostSessionIsSaidSoAndTheStoryIsBackHerePaused() async throws {
    let rig = try await casting()
    await lose(rig)
    #expect(rig.model.state == .idle)
    #expect(rig.model.statusLine == nil)
    #expect(rig.model.notice == "Lost connection to Living Room.")
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.stopCastingCalls == 0)
  }

  @Test func nextAfterALostSessionJoinsTheSpeakerAgainAndPlaysThereNotHere() async throws {
    let rig = try await casting()
    await lose(rig)
    let loads = rig.remote.loads.count

    let next = await start { await rig.h.engine.next() }
    // Held: nothing plays on the phone while the speaker is being joined.
    #expect(rig.sessionStarts == [living])
    #expect(rig.h.engine.current?.id == e01)
    #expect(!rig.h.player.isPlaying)
    #expect(rig.remote.loads.count == loads)

    await rig.send(.starting)
    await rig.send(.started(deviceName: "Living Room", deviceID: living))
    await next.value
    #expect(rig.model.state == .connected(deviceName: "Living Room"))
    #expect(rig.model.notice == nil)
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(rig.h.engine.current?.id == e02)
    #expect(rig.remote.isPlaying)
    #expect(rig.remote.queues.last?.first?.episodeId == e02)
    #expect(!rig.h.player.isPlaying)
    #expect(rig.h.player.loads.count == 2)  // the story and its return here: never e02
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
      await rig.send(.started(deviceName: "Living Room", deviceID: living))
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
    await rig.send(.started(deviceName: "Living Room", deviceID: living))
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

  @Test func ifTheSpeakerCannotBeJoinedTheStoryPlaysHereAndSaysTheSpeakerMayStillPlay() async throws
  {
    let rig = try await casting()
    await lose(rig)
    rig.startSessionResult = false  // not discovered, or refused
    await rig.h.engine.next()
    #expect(rig.sessionStarts == [living])
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(rig.h.engine.current?.id == e02)
    #expect(rig.h.player.isPlaying)
    #expect(rig.model.notice == "Couldn\u{2019}t reach Living Room. It may still be playing.")
    // Asked once: the next one doesn't try again.
    await rig.h.engine.next()
    #expect(rig.sessionStarts == [living])
  }

  @Test func ifJoiningFailsTheStoryPlaysHere() async throws {
    let rig = try await casting()
    await lose(rig)
    let next = await start { await rig.h.engine.next() }
    #expect(rig.sessionStarts == [living])
    await rig.send(.starting)
    await rig.send(.startFailed)
    await next.value
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(rig.h.player.isPlaying)
    #expect(rig.model.notice == "Couldn\u{2019}t reach Living Room. It may still be playing.")
  }

  @Test func ifJoiningNeverAnswersTheStoryPlaysHereAfterTheHold() async throws {
    let rig = try await casting(commandHold: .milliseconds(100))
    await lose(rig)
    await rig.h.engine.next()
    #expect(rig.sessionStarts == [living])
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(rig.h.player.isPlaying)
    #expect(rig.model.notice == "Couldn\u{2019}t reach Living Room. It may still be playing.")
    // The late session then takes the story to the speaker, as any session started does.
    await rig.send(.started(deviceName: "Living Room", deviceID: living))
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(rig.model.notice == nil)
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

  @Test func aSessionThatStartsAgainClearsTheNotice() async throws {
    let rig = try await casting()
    await lose(rig)
    #expect(rig.model.notice != nil)
    await rig.send(.starting)  // the user picked the speaker in the chooser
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
    let rig = try await Rig()
    await rig.send(.starting)  // willResumeCastSession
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
          item: RemoteItem(episodeId: e01, itemId: 1, nonce: "someone's")),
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
    #expect(rig.model.notice == "Lost connection to Living Room.")
    #expect(!rig.h.engine.isPlaying)
  }

  @Test func commandsHeldWhileEndingRunInOrderOnceItsOver() async throws {
    let rig = try await casting()
    await rig.send(.stopRequested)
    await rig.send(.ending)
    let first = await start { await rig.h.engine.next() }
    let second = await start { await rig.h.engine.next() }
    #expect(rig.h.engine.current?.id == e01)
    await rig.send(.ended)
    await first.value
    await second.value
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(rig.h.engine.current?.id == "legends-s2-e01")  // e01 → e02 → s2e01, in order
    #expect(rig.h.player.isPlaying)
  }
}
