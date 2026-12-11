import Foundation
import Testing

@testable import MWPKit

/// Moving the story from one speaker to another while casting. The Cast SDK has one session at a
/// time and `startSessionWithDevice:` refuses while one exists, so its own dialog can't switch
/// (picking another speaker there does nothing): the app ends the session, stopping the old
/// speaker, and starts one with the new speaker once the old session is gone. These drive
/// `CastSessionModel` with the SDK's events in the order the SDK sends them.
@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct CastSpeakerSwitchTests {
  typealias Rig = CastSessionModelTests.Rig
  let e01 = "legends-s1-e01"
  let e01CDN = audioCDN.url(for: "legends/s1/e01.m4a")

  /// Casting e01 to the living room, last heard at 400, playing or paused.
  func castingToTheLivingRoom(playing: Bool = true) async throws -> Rig {
    let rig = try await Rig()
    await rig.playLocally(at: 300)
    await rig.send(.started(deviceName: "Living Room"))
    await rig.report(.playing(400), item: rig.own(e01, 1))
    if !playing {
      await rig.h.engine.pause()
      await rig.report(.paused(400), item: rig.own(e01, 1))
    }
    return rig
  }

  /// The SDK's events for the switch: the old session ends, then the new one starts.
  func sdkSwitches(_ rig: Rig, to name: String) async {
    await rig.send(.ending)
    await rig.send(.ended)
    await rig.send(.starting)
    await rig.send(.started(deviceName: name))
  }

  @Test func movingToAnotherSpeakerCarriesTheStoryOnThereStillPlaying() async throws {
    let rig = try await castingToTheLivingRoom()
    await rig.send(.moveRequested(deviceID: "kitchen", name: "Kitchen"))
    // The old session is ended, stopping the old speaker; nothing is started while it exists
    // (the SDK would refuse).
    #expect(rig.stopCastingCalls == 1)
    #expect(rig.sessionStarts.isEmpty)

    await rig.send(.ending)
    await rig.send(.ended)
    #expect(rig.sessionStarts == ["kitchen"])
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(!rig.h.player.isPlaying)  // nothing plays on the phone in between
    #expect(try await rig.h.saved(a, e01) == 400)

    await rig.send(.starting)
    await rig.send(.started(deviceName: "Kitchen"))
    #expect(rig.model.state == .connected(deviceName: "Kitchen"))
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(rig.remote.loads.last?.url == e01CDN)
    #expect(rig.remote.loads.last?.startAt == 400)
    #expect(rig.h.engine.isPlaying)
    #expect(rig.remote.isPlaying)
    #expect(!rig.h.player.isPlaying)
    #expect(try await rig.h.listens(a, e01) == 0)
  }

  @Test func movingWhilePausedLeavesItPausedOnTheNewSpeaker() async throws {
    let rig = try await castingToTheLivingRoom(playing: false)
    let plays = rig.remote.playCount
    await rig.send(.moveRequested(deviceID: "kitchen", name: "Kitchen"))
    await sdkSwitches(rig, to: "Kitchen")
    #expect(rig.model.state == .connected(deviceName: "Kitchen"))
    #expect(rig.remote.loads.last?.startAt == 400)
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.remote.playCount == plays)
  }

  static let kitchenFailed = "Couldn't start Kitchen; the story is paused here."

  @Test func aSpeakerThatCannotBeStartedLeavesTheStoryPausedHereAndSaysSo() async throws {
    let rig = try await castingToTheLivingRoom()
    rig.startSessionResult = false  // e.g. the speaker went off the network meanwhile
    await rig.send(.moveRequested(deviceID: "kitchen", name: "Kitchen"))
    await rig.send(.ending)
    await rig.send(.ended)
    #expect(rig.sessionStarts == ["kitchen"])
    #expect(rig.h.engine.lastError == nil)  // it is tried once more first
    await rig.send(.moveRetryElapsed)
    #expect(rig.sessionStarts == ["kitchen", "kitchen"])
    #expect(rig.h.engine.lastError == Self.kitchenFailed)
    #expect(rig.model.state == .idle)
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.h.engine.current?.id == e01)
    #expect(try await rig.h.saved(a, e01) == 400)
    // Nothing more is tried.
    await rig.send(.moveRetryElapsed)
    #expect(rig.sessionStarts.count == 2)
  }

  /// Just after the old session ended the SDK may still refuse a new one: one retry, a moment
  /// later, carries the move on.
  @Test func aStartRefusedRightAfterTheEndIsTriedOnceMore() async throws {
    let rig = try await castingToTheLivingRoom()
    rig.startSessionResult = false
    await rig.send(.moveRequested(deviceID: "kitchen", name: "Kitchen"))
    await rig.send(.ending)
    await rig.send(.ended)
    rig.startSessionResult = true
    await rig.send(.moveRetryElapsed)
    #expect(rig.sessionStarts == ["kitchen", "kitchen"])
    await rig.send(.starting)
    await rig.send(.started(deviceName: "Kitchen"))
    #expect(rig.model.state == .connected(deviceName: "Kitchen"))
    #expect(rig.h.engine.isPlaying)
    #expect(rig.h.engine.lastError == nil)
  }

  @Test func stoppingWhileTheRetryIsDueForgetsTheMove() async throws {
    let rig = try await castingToTheLivingRoom()
    rig.startSessionResult = false
    await rig.send(.moveRequested(deviceID: "kitchen", name: "Kitchen"))
    await rig.send(.ending)
    await rig.send(.ended)
    await rig.send(.stopRequested)
    await rig.send(.moveRetryElapsed)
    #expect(rig.sessionStarts == ["kitchen"])
    #expect(rig.h.engine.lastError == nil)
  }

  @Test func aFailedStartForgetsTheMoveSoALaterSessionStartsPaused() async throws {
    let rig = try await castingToTheLivingRoom()
    await rig.send(.moveRequested(deviceID: "kitchen", name: "Kitchen"))
    await rig.send(.ending)
    await rig.send(.ended)
    await rig.send(.starting)
    await rig.send(.startFailed)
    #expect(rig.model.state == .idle)
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.h.engine.lastError == Self.kitchenFailed)

    // Later the parent casts to a speaker themselves, with the story paused: it stays paused.
    await rig.send(.starting)
    await rig.send(.started(deviceName: "Kitchen"))
    #expect(rig.model.state == .connected(deviceName: "Kitchen"))
    #expect(!rig.h.engine.isPlaying)
  }

  @Test func stoppingInsteadOfMovingForgetsTheMove() async throws {
    let rig = try await castingToTheLivingRoom()
    await rig.send(.moveRequested(deviceID: "kitchen", name: "Kitchen"))
    await rig.send(.stopRequested)
    await rig.send(.ending)
    await rig.send(.ended)
    #expect(rig.sessionStarts.isEmpty)
    #expect(rig.model.state == .idle)
  }

  @Test func aMoveIsOnlyAskedForWhileConnected() async throws {
    let rig = try await Rig()
    await rig.playLocally(at: 300)
    await rig.send(.moveRequested(deviceID: "kitchen", name: "Kitchen"))
    #expect(rig.stopCastingCalls == 0)
    await rig.send(.ending)
    await rig.send(.ended)
    #expect(rig.sessionStarts.isEmpty)
    #expect(rig.h.player.isPlaying)  // still playing here, untouched
  }

  /// A session the SDK resumed (not the one asked for) doesn't take the move's play state.
  @Test func theMoveAppliesOnlyToTheNextStartedSession() async throws {
    let rig = try await castingToTheLivingRoom()
    await rig.send(.moveRequested(deviceID: "kitchen", name: "Kitchen"))
    await sdkSwitches(rig, to: "Kitchen")
    #expect(rig.h.engine.isPlaying)
    await rig.h.engine.pause()
    await rig.send(.ending)
    await rig.send(.ended)
    await rig.send(.started(deviceName: "Living Room"))
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.sessionStarts == ["kitchen"])
  }
}
