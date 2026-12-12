import Foundation
import MWPCore
import Testing

@testable import MWPKit

#if os(iOS)
  import AVFoundation
  import UIKit
#endif

@MainActor final class FakeNotificationSource: NotificationSource {
  private var handlers: [(Notification.Name, @MainActor @Sendable (NotificationInts) -> Void)] = []
  private(set) var cancelled = 0

  func observe(
    _ name: Notification.Name, handler: @escaping @MainActor @Sendable (NotificationInts) -> Void
  ) -> NotificationSubscription {
    handlers.append((name, handler))
    return NotificationSubscription { [weak self] in self?.cancelled += 1 }
  }

  func post(_ name: Notification.Name, _ ints: NotificationInts = [:]) {
    for (n, h) in handlers where n == name { h(ints) }
  }

  func interruptionBegan() {
    post(SystemNotifications.interruption, [SystemNotifications.interruptionTypeKey: 1])
  }

  func interruptionEnded(shouldResume: Bool) {
    post(
      SystemNotifications.interruption,
      [
        SystemNotifications.interruptionTypeKey: 0,
        SystemNotifications.interruptionOptionKey: shouldResume ? 1 : 0,
      ])
  }

  func mediaServicesReset() { post(SystemNotifications.mediaServicesReset) }

  func routeChange(reason: UInt) {
    post(SystemNotifications.routeChange, [SystemNotifications.routeChangeReasonKey: reason])
  }
}

@MainActor final class FakeAudioSession: AudioSessionConfiguring {
  private(set) var calls: [String] = []
  var failure: (any Error)?
  var activeResult = true
  /// Only deactivating fails.
  var deactivationFailure: (any Error)?
  func setCategory() throws {
    if let failure { throw failure }
    calls.append("category")
  }
  func setListeningCategory() throws {
    if let failure { throw failure }
    calls.append("listening")
  }
  func setVolumeWatchCategory() throws {
    if let failure { throw failure }
    calls.append("watch")
  }
  func releaseVolumeWatch() throws {
    if let deactivationFailure { throw deactivationFailure }
    calls.append("release")
  }
  func setActive(_ active: Bool) async throws -> Bool {
    if let failure { throw failure }
    if !active, let deactivationFailure { throw deactivationFailure }
    await Task.yield()
    calls.append("active:\(active)")
    return active ? activeResult : true
  }
}

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct AudioSessionControllerTests {
  @MainActor struct Rig {
    let h: Harness
    let notes = FakeNotificationSource()
    let session = FakeAudioSession()
    let controller: AudioSessionController

    init() async throws {
      h = try await Harness()
      controller = AudioSessionController(
        engine: h.engine, session: session, notifications: notes)
      controller.start()
      await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
      await h.send(.time(42))
    }

    func settle() async { await controller.settled() }
  }

  @Test func activateConfiguresOnceAndReportsFailure() async throws {
    let rig = try await Rig()
    #expect(await rig.controller.activate())
    #expect(await rig.controller.activate())
    #expect(rig.session.calls == ["category", "active:true"])

    let failing = try await Rig()
    failing.session.failure = NSError(domain: "x", code: 1)
    #expect(await failing.controller.activate() == false)
    #expect(failing.session.calls.isEmpty)
  }

  @Test func activationUsesTheReturnedResult() async throws {
    let rig = try await Rig()
    rig.session.activeResult = false
    #expect(await rig.controller.activate() == false)
    rig.session.activeResult = true
    #expect(await rig.controller.activate())
  }

  @Test func concurrentActivationsShareOne() async throws {
    let rig = try await Rig()
    async let x = rig.controller.activate()
    async let y = rig.controller.activate()
    let (first, second) = await (x, y)
    #expect(first && second)
    #expect(rig.session.calls == ["category", "active:true"])
  }

  @Test func deactivatesOnlyWhenIdle() async throws {
    let rig = try await Rig()
    await rig.controller.activate()
    await rig.controller.deactivateIfIdle()  // still playing
    #expect(rig.session.calls == ["category", "active:true"])
    await rig.h.engine.pause()
    await rig.controller.deactivateIfIdle()
    #expect(rig.session.calls.last == "active:false")
    await rig.controller.activate()  // re-activates afterwards
    #expect(rig.session.calls.suffix(2) == ["category", "active:true"])
  }

  @Test func activationIsSkippedWhileCasting() async throws {
    let rig = try await Rig()
    await rig.h.engine.switchPlayer(to: FakeAudioPlayer(), kind: .remote)
    #expect(await rig.controller.activate())
    #expect(rig.session.calls.isEmpty)
    await rig.h.engine.switchPlayer(to: rig.h.player, kind: .local)
    #expect(await rig.controller.activate())
    #expect(rig.session.calls == ["category", "active:true"])
  }

  @Test func castingGivesTheSessionBackWhilePlaying() async throws {
    let rig = try await Rig()
    await rig.controller.activate()
    await rig.h.engine.switchPlayer(to: FakeAudioPlayer(), kind: .remote)
    #expect(rig.h.engine.isPlaying)
    await rig.controller.deactivateIfIdle()
    #expect(rig.session.calls == ["category", "active:true", "active:false"])
  }

  // MARK: Watching the phone's volume (for the popup) while casting

  @Test func volumeWatchIsQuietAndLetGoOfWithoutTellingOthers() async throws {
    let rig = try await Rig()
    await rig.h.engine.switchPlayer(to: FakeAudioPlayer(), kind: .remote)
    await rig.controller.setVolumeWatch(true)
    #expect(rig.session.calls == ["watch", "active:true"])  // ambient: no ducking, no stopping
    #expect(rig.controller.isWatchingVolume)
    await rig.controller.setVolumeWatch(true)  // already watching
    #expect(rig.session.calls == ["watch", "active:true"])

    await rig.controller.setVolumeWatch(false)
    // Released without "others may resume" (nothing of theirs was stopped), and the category
    // goes back to playback.
    #expect(rig.session.calls == ["watch", "active:true", "release", "category"])
    #expect(!rig.controller.isWatchingVolume)
    await rig.controller.setVolumeWatch(false)
    #expect(rig.session.calls.count == 4)
  }

  @Test func aReleaseThatFailsLeavesTheCategoryAlone() async throws {
    let rig = try await Rig()
    await rig.h.engine.switchPlayer(to: FakeAudioPlayer(), kind: .remote)
    await rig.controller.setVolumeWatch(true)
    rig.session.deactivationFailure = NSError(domain: "x", code: 1)
    await rig.controller.setVolumeWatch(false)
    #expect(!rig.controller.isWatchingVolume)
    #expect(rig.session.calls == ["watch", "active:true"])  // no release, no category
  }

  @Test func volumeWatchLeavesAnActivePlaybackSessionAlone() async throws {
    let rig = try await Rig()
    await rig.controller.activate()  // playing here
    await rig.controller.setVolumeWatch(true)
    #expect(rig.session.calls == ["category", "active:true"])
    #expect(!rig.controller.isWatchingVolume)
    await rig.controller.setVolumeWatch(false)
    #expect(rig.session.calls == ["category", "active:true"])
  }

  /// The Cast session reports before the handover to the speaker has finished: the watch is
  /// asked for while the engine still plays here, and must hold once it has moved.
  @Test func volumeWatchAskedForBeforeTheHandoverStillHoldsAfterIt() async throws {
    let rig = try await Rig()
    #expect(rig.h.engine.activePlayerKind == .local && rig.h.engine.isLoaded)
    await rig.controller.setVolumeWatch(true)
    #expect(rig.controller.isWatchingVolume)
    await rig.h.engine.switchPlayer(to: FakeAudioPlayer(), kind: .remote)
    await rig.controller.deactivateIfIdle()  // the handover's hook
    #expect(rig.controller.isWatchingVolume)
    #expect(rig.session.calls == ["watch", "active:true"])
  }

  /// Cast, stop casting, cast again: the second session starts with the engine still local.
  @Test func volumeWatchWorksForASecondCast() async throws {
    let rig = try await Rig()
    let speaker = FakeAudioPlayer()
    await rig.h.engine.switchPlayer(to: speaker, kind: .remote)
    await rig.controller.setVolumeWatch(true)
    await rig.controller.deactivateIfIdle()
    #expect(rig.controller.isWatchingVolume)
    // Stop casting.
    await rig.controller.setVolumeWatch(false)
    await rig.h.engine.switchPlayer(to: rig.h.player, kind: .local)
    #expect(!rig.controller.isWatchingVolume)
    // Cast again: the session reports first, the handover comes after.
    await rig.controller.setVolumeWatch(true)
    #expect(rig.controller.isWatchingVolume)
    await rig.h.engine.switchPlayer(to: speaker, kind: .remote)
    await rig.controller.deactivateIfIdle()
    #expect(rig.controller.isWatchingVolume)
    #expect(
      rig.session.calls == [
        "watch", "active:true", "release", "category", "watch", "active:true",
      ])
  }

  @Test func handingPlaybackToASpeakerMovesToTheQuietSessionWhenButtonsAreWanted() async throws {
    let rig = try await Rig()
    await rig.controller.activate()
    await rig.h.engine.switchPlayer(to: FakeAudioPlayer(), kind: .remote)
    await rig.controller.setVolumeWatch(true)  // the playback session is still active
    #expect(!rig.controller.isWatchingVolume)
    await rig.controller.deactivateIfIdle()
    #expect(
      rig.session.calls == ["category", "active:true", "active:false", "watch", "active:true"])
    #expect(rig.controller.isWatchingVolume)
  }

  @Test func playingHereAgainTakesTheSessionFromTheWatch() async throws {
    let rig = try await Rig()
    await rig.h.engine.switchPlayer(to: FakeAudioPlayer(), kind: .remote)
    await rig.controller.setVolumeWatch(true)
    await rig.h.engine.switchPlayer(to: rig.h.player, kind: .local)
    #expect(await rig.controller.activate())
    #expect(!rig.controller.isWatchingVolume)
    await rig.controller.setVolumeWatch(false)  // must not deactivate the playback session
    #expect(rig.session.calls == ["watch", "active:true", "category", "active:true"])
  }

  @Test func volumeWatchIsTakenAgainAfterAnInterruption() async throws {
    let rig = try await Rig()
    await rig.h.engine.switchPlayer(to: FakeAudioPlayer(), kind: .remote)
    await rig.controller.setVolumeWatch(true)
    rig.notes.interruptionBegan()
    await rig.settle()
    #expect(!rig.controller.isWatchingVolume)
    rig.notes.interruptionEnded(shouldResume: false)
    await rig.settle()
    #expect(rig.controller.isWatchingVolume)
    #expect(rig.session.calls.filter { $0 == "watch" }.count == 2)
  }

  @Test func theAppIsToldEachTimeTheWatchBecomesActive() async throws {
    let rig = try await Rig()
    var activations = 0
    rig.controller.onVolumeWatchActivated = { activations += 1 }
    await rig.h.engine.switchPlayer(to: FakeAudioPlayer(), kind: .remote)
    await rig.controller.setVolumeWatch(true)
    #expect(activations == 1)
    await rig.controller.setVolumeWatch(true)  // already watching: nothing new
    #expect(activations == 1)
    // A call takes the session and gives it back: active again.
    rig.notes.interruptionBegan()
    await rig.settle()
    rig.notes.interruptionEnded(shouldResume: false)
    await rig.settle()
    #expect(activations == 2)
    // So does voice search.
    #expect(await rig.controller.beginListening())
    await rig.controller.endListening()
    #expect(activations == 3)
    await rig.controller.setVolumeWatch(false)
    #expect(activations == 3)
  }

  @Test func theAppIsNotToldOfAWatchThatFailed() async throws {
    let rig = try await Rig()
    var activations = 0
    rig.controller.onVolumeWatchActivated = { activations += 1 }
    await rig.h.engine.switchPlayer(to: FakeAudioPlayer(), kind: .remote)
    rig.session.failure = NSError(domain: "x", code: 1)
    await rig.controller.setVolumeWatch(true)
    #expect(activations == 0)
  }

  @Test func volumeWatchWaitsOutVoiceSearch() async throws {
    let rig = try await Rig()
    await rig.h.engine.switchPlayer(to: FakeAudioPlayer(), kind: .remote)
    #expect(await rig.controller.beginListening())
    await rig.controller.setVolumeWatch(true)
    #expect(!rig.controller.isWatchingVolume)  // the microphone session is not ours to change
    await rig.controller.endListening()
    #expect(rig.controller.isWatchingVolume)
  }

  @Test func volumeWatchFailureLeavesTheSessionAlone() async throws {
    let rig = try await Rig()
    await rig.h.engine.switchPlayer(to: FakeAudioPlayer(), kind: .remote)
    rig.session.failure = NSError(domain: "x", code: 1)
    await rig.controller.setVolumeWatch(true)
    #expect(!rig.controller.isWatchingVolume)
    #expect(rig.session.calls.isEmpty)
  }

  @Test func resumeAfterInterruptionReactivatesTheSession() async throws {
    let rig = try await Rig()
    await rig.controller.activate()
    rig.notes.interruptionBegan()
    rig.notes.interruptionEnded(shouldResume: true)
    await rig.settle()
    #expect(rig.h.engine.isPlaying)
    #expect(rig.session.calls.filter { $0 == "active:true" }.count == 2)
  }

  @Test func routeLossMarksTheSessionInactive() async throws {
    let rig = try await Rig()
    await rig.controller.activate()
    rig.notes.routeChange(reason: 2)
    await rig.settle()
    await rig.controller.activate()
    #expect(rig.session.calls.filter { $0 == "active:true" }.count == 2)
  }

  @Test func interruptionBeganSavesPlaceAndPauses() async throws {
    let rig = try await Rig()
    rig.notes.interruptionBegan()
    await rig.settle()
    #expect(!rig.h.engine.isPlaying)
    #expect(try await rig.h.saved(a, "legends-s1-e01") == 42)
  }

  @Test func interruptionEndedWithShouldResumeResumes() async throws {
    let rig = try await Rig()
    rig.notes.interruptionBegan()
    rig.notes.interruptionEnded(shouldResume: true)
    await rig.settle()
    #expect(rig.h.engine.isPlaying)
  }

  @Test func interruptionEndedWithoutShouldResumeStaysPaused() async throws {
    let rig = try await Rig()
    rig.notes.interruptionBegan()
    rig.notes.interruptionEnded(shouldResume: false)
    await rig.settle()
    #expect(!rig.h.engine.isPlaying)
  }

  @Test func shouldResumeDoesNotRestartWhatTheUserHadPaused() async throws {
    let rig = try await Rig()
    await rig.h.engine.pause()
    rig.notes.interruptionBegan()
    rig.notes.interruptionEnded(shouldResume: true)
    await rig.settle()
    #expect(!rig.h.engine.isPlaying)
  }

  @Test func endedWithoutBeganNeverResumes() async throws {
    let rig = try await Rig()
    await rig.h.engine.pause()
    rig.notes.interruptionEnded(shouldResume: true)
    await rig.settle()
    #expect(!rig.h.engine.isPlaying)
  }

  @Test func staleInterruptionStateDoesNotResumeLaterPause() async throws {
    let rig = try await Rig()
    rig.notes.interruptionBegan()  // playing: remembered, but no ended arrives
    await rig.settle()
    await rig.h.engine.resume()  // user resumes
    await rig.h.engine.pause()  // user pauses
    rig.notes.interruptionBegan()
    rig.notes.interruptionEnded(shouldResume: true)
    await rig.settle()
    #expect(!rig.h.engine.isPlaying)
  }

  @Test func routeLossPauseQueuedBeforeACallDoesNotResumeAfterIt() async throws {
    let rig = try await Rig()
    rig.notes.routeChange(reason: 2)
    rig.notes.interruptionBegan()
    rig.notes.interruptionEnded(shouldResume: true)
    await rig.settle()
    #expect(!rig.h.engine.isPlaying)
  }

  @Test func oldDeviceUnavailablePausesAndSaves() async throws {
    let rig = try await Rig()
    rig.notes.routeChange(reason: 2)
    await rig.settle()
    #expect(!rig.h.engine.isPlaying)
    #expect(try await rig.h.saved(a, "legends-s1-e01") == 42)
  }

  @Test func routeLossWhileCastingKeepsTheSpeakerPlaying() async throws {
    let rig = try await Rig()
    let speaker = FakeAudioPlayer()
    await rig.h.engine.switchPlayer(to: speaker, kind: .remote)
    speaker.currentTime = 60
    rig.notes.routeChange(reason: 2)  // headphones unplugged: nothing of ours played there
    await rig.settle()
    #expect(rig.h.engine.isPlaying)
    #expect(speaker.pauseCount == 0)
    #expect(try await rig.h.saved(a, "legends-s1-e01") == 60)  // the place is still saved
  }

  @Test func interruptionWhileCastingKeepsTheSpeakerPlaying() async throws {
    let rig = try await Rig()
    let speaker = FakeAudioPlayer()
    await rig.h.engine.switchPlayer(to: speaker, kind: .remote)
    rig.notes.interruptionBegan()  // a phone call doesn't stop the speaker
    await rig.settle()
    #expect(rig.h.engine.isPlaying)
    #expect(speaker.pauseCount == 0)
    await rig.h.engine.pause()
    rig.notes.interruptionEnded(shouldResume: true)  // and its end doesn't restart it
    await rig.settle()
    #expect(!rig.h.engine.isPlaying)
  }

  @Test func otherRouteChangesAreIgnored() async throws {
    let rig = try await Rig()
    rig.notes.routeChange(reason: 1)  // newDeviceAvailable
    await rig.settle()
    #expect(rig.h.engine.isPlaying)
  }

  // MARK: Media services reset

  /// Makes fresh local players and records what the reset hook was told.
  @MainActor final class ResetRecorder {
    var made: [FakeAudioPlayer] = []
    var replaced: [any AudioPlayer] = []
  }

  func wireReset(_ rig: Rig) -> ResetRecorder {
    let recorder = ResetRecorder()
    rig.controller.makeLocalPlayer = {
      let fresh = FakeAudioPlayer()
      recorder.made.append(fresh)
      return fresh
    }
    rig.controller.onLocalPlayerReplaced = { recorder.replaced.append($0) }
    return recorder
  }

  /// Recorders made so far: each one writes one state op per listener when created.
  func stateOps(_ rig: Rig) async -> Int {
    await rig.h.outbox.appended.filter {
      if case .state = $0 { true } else { false }
    }.count
  }

  @Test func deadItemReportedBeforeTheResetKeepsTheStoryAndItsPlace() async throws {
    let rig = try await Rig()
    let reset = wireReset(rig)
    let recorders = await stateOps(rig)
    let pauses = rig.h.player.pauseCount
    rig.h.player.currentTime = 0  // the dead player forgot where it was
    await rig.h.send(.mediaServicesLost)  // the dead item's failure arrives first
    #expect(rig.h.engine.isLoaded)
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.h.engine.lastError == nil)
    #expect(try await rig.h.saved(a, "legends-s1-e01") == 42)
    rig.notes.mediaServicesReset()
    await rig.settle()

    let fresh = try #require(reset.made.first)
    #expect(rig.h.engine.player === fresh)
    #expect(fresh.loads.last?.startAt == 42)
    #expect(rig.h.engine.isLoaded)
    #expect(rig.h.engine.lastError == nil)
    #expect(rig.h.player.pauseCount == pauses)  // the dead player is left alone
    #expect(try await rig.h.saved(a, "legends-s1-e01") == 42)
    #expect(await stateOps(rig) == recorders)  // the same play-through goes on
    await rig.h.engine.resume()
    fresh.emit(.ended)
    await fresh.drain()
    #expect(try await rig.h.listens(a, "legends-s1-e01") == 1)
  }

  @Test func deadItemReportedAfterTheResetIsIgnored() async throws {
    let rig = try await Rig()
    let reset = wireReset(rig)
    rig.h.player.currentTime = 0
    rig.notes.mediaServicesReset()
    await rig.settle()
    await rig.h.send(.mediaServicesLost)
    await rig.h.send(.failed("AVFoundationErrorDomain -11819"))
    let fresh = try #require(reset.made.first)
    #expect(rig.h.engine.player === fresh)
    #expect(rig.h.engine.isLoaded)
    #expect(rig.h.engine.lastError == nil)
    #expect(try await rig.h.saved(a, "legends-s1-e01") == 42)
  }

  @Test func mediaResetRebuildsTheLocalPlayerPausedAtThePlace() async throws {
    let rig = try await Rig()
    let reset = wireReset(rig)
    await rig.controller.activate()
    rig.h.player.currentTime = 0  // the dead player forgot where it was
    rig.notes.mediaServicesReset()
    await rig.settle()

    let fresh = try #require(reset.made.first)
    #expect(reset.made.count == 1)
    #expect(reset.replaced.count == 1)
    #expect(reset.replaced.first === fresh)
    #expect(rig.h.engine.player === fresh)
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(fresh.loads.last?.startAt == 42)
    #expect(!fresh.isPlaying)
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.h.engine.isLoaded)
    #expect(try await rig.h.saved(a, "legends-s1-e01") == 42)
    // The session is configured again now, and activated afresh on the next play.
    #expect(rig.session.calls == ["category", "active:true", "category"])
    await rig.controller.activate()
    #expect(rig.session.calls.suffix(2) == ["category", "active:true"])
  }

  @Test func mediaResetWhileCastingOnlyReplacesTheLocalPlayer() async throws {
    let rig = try await Rig()
    let reset = wireReset(rig)
    let speaker = FakeAudioPlayer()
    await rig.h.engine.switchPlayer(to: speaker, kind: .remote)
    rig.notes.mediaServicesReset()
    await rig.settle()
    #expect(reset.made.count == 1)
    #expect(reset.replaced.first === reset.made.first)
    #expect(rig.h.engine.localPlayer === reset.made.first)
    #expect(rig.h.engine.player === speaker)
    #expect(rig.h.engine.isPlaying)
    #expect(speaker.pauseCount == 0)
  }

  @Test func mediaResetWithNothingLoadedSwapsThePlayer() async throws {
    let rig = try await Rig()
    let reset = wireReset(rig)
    await rig.h.engine.stop()
    rig.notes.mediaServicesReset()
    await rig.settle()
    let fresh = try #require(reset.made.first)
    #expect(rig.h.engine.player === fresh)
    #expect(fresh.loads.isEmpty)
  }

  @Test func mediaResetDoesNotResumeAfterALaterInterruption() async throws {
    let rig = try await Rig()
    _ = wireReset(rig)
    rig.notes.interruptionBegan()
    rig.notes.mediaServicesReset()
    rig.notes.interruptionEnded(shouldResume: true)
    await rig.settle()
    #expect(!rig.h.engine.isPlaying)
  }

  @Test func backgroundFlushesWithoutPausing() async throws {
    let rig = try await Rig()
    rig.h.player.currentTime = 77
    rig.notes.post(SystemNotifications.didEnterBackground)
    await rig.settle()
    #expect(rig.h.engine.isPlaying)
    #expect(try await rig.h.saved(a, "legends-s1-e01") == 77)
  }

  // MARK: Listening (voice search)

  @Test func listeningRecordsThenRestoresThePlaybackSession() async throws {
    let rig = try await Rig()
    await rig.controller.activate()
    await rig.h.engine.pause()
    #expect(await rig.controller.beginListening())
    #expect(rig.controller.isListening)
    await rig.controller.endListening()
    #expect(!rig.controller.isListening)
    // Playback was set up before; listening switches to record; afterwards the playback
    // category is back and, because the story's session was active, it is active again.
    #expect(
      rig.session.calls == [
        "category", "active:true", "listening", "active:true", "active:false", "category",
        "active:true",
      ])
  }

  @Test func listeningLeavesAnInactiveSessionInactive() async throws {
    let rig = try await Rig()
    #expect(await rig.controller.beginListening())
    await rig.controller.endListening()
    #expect(rig.session.calls == ["listening", "active:true", "active:false", "category"])
    // The next story activates it the usual way.
    await rig.controller.activate()
    #expect(rig.session.calls.suffix(2) == ["category", "active:true"])
  }

  @Test func listeningWhileCastingNeverTouchesPlaybackAfterwards() async throws {
    let rig = try await Rig()
    await rig.h.engine.switchPlayer(to: FakeAudioPlayer(), kind: .remote)
    #expect(await rig.controller.beginListening())
    await rig.controller.endListening()
    #expect(rig.session.calls == ["listening", "active:true", "active:false", "category"])
  }

  @Test func theSessionIsNotGivenBackWhileListening() async throws {
    let rig = try await Rig()
    await rig.h.engine.pause()
    #expect(await rig.controller.beginListening())
    await rig.controller.deactivateIfIdle()
    #expect(rig.session.calls == ["listening", "active:true"])
  }

  @Test func startingAStoryDuringListeningWinsTheSession() async throws {
    let rig = try await Rig()
    #expect(await rig.controller.beginListening())
    #expect(await rig.controller.activate())  // a story starts (CarPlay, the lock screen)
    #expect(!rig.controller.isListening)
    await rig.controller.endListening()  // the late end must not undo the story's session
    #expect(rig.session.calls == ["listening", "active:true", "category", "active:true"])
  }

  @Test func listeningThatCannotStartReportsItAndRestoresPlayback() async throws {
    let rig = try await Rig()
    rig.session.failure = NSError(domain: "x", code: 1)
    #expect(await rig.controller.beginListening() == false)
    #expect(!rig.controller.isListening)
    rig.session.failure = nil
    #expect(await rig.controller.activate())  // playback still works
    #expect(rig.session.calls == ["category", "active:true"])
  }

  @Test func playbackIsRestoredEvenWhenTheRecordSessionWontDeactivate() async throws {
    let rig = try await Rig()
    #expect(await rig.controller.beginListening())
    rig.session.deactivationFailure = NSError(domain: "x", code: 1)  // e.g. still busy
    await rig.controller.endListening()
    // The category goes back anyway, so the next story plays; the session counts as inactive.
    #expect(rig.session.calls.suffix(1) == ["category"])
    rig.session.deactivationFailure = nil
    await rig.controller.activate()
    #expect(rig.session.calls.suffix(2) == ["category", "active:true"])
  }

  @Test func beginningTwiceAndEndingTwiceAreHarmless() async throws {
    let rig = try await Rig()
    #expect(await rig.controller.beginListening())
    #expect(await rig.controller.beginListening())
    await rig.controller.endListening()
    await rig.controller.endListening()
    #expect(rig.session.calls == ["listening", "active:true", "active:false", "category"])
  }

  // MARK: Handing the audio back (Spotify handback)

  /// The rule, as a table: only a stop that is the app's own doing hands the audio back.
  @Test func handbackRuleTable() {
    func reason(
      timer: Bool = false, playing: Bool = false, loaded: Bool = true, casting: Bool = false,
      quiet: Bool = false
    ) -> AudioHandback? {
      AudioHandback.reason(
        sleepTimerFired: timer, isPlaying: playing, isLoaded: loaded, isCasting: casting,
        putAwayQuietly: quiet)
    }
    #expect(reason(timer: true) == .sleepTimer)  // a sleep timer stopped it, the story stays loaded
    #expect(reason(timer: true, loaded: false) == .sleepTimer)
    #expect(reason(loaded: false) == .nothingLoaded)  // stopped, unloaded, or the list ended
    #expect(reason() == nil)  // an ordinary pause mid-story
    #expect(reason(playing: true) == nil)  // still playing
    #expect(reason(timer: true, playing: true) == nil)  // the timer's pause hasn't landed yet
    #expect(reason(playing: true, loaded: false) == nil)
    #expect(reason(timer: true, casting: true) == nil)  // the speaker's, not this phone's session
    #expect(reason(loaded: false, casting: true) == nil)
    #expect(reason(loaded: false, quiet: true) == nil)  // kid mode put the story away
  }

  @Test func aSleepTimerStopHandsTheAudioBackPromptly() async throws {
    let rig = try await Rig()
    await rig.controller.activate()
    await rig.h.engine.pause()  // what the timer's fire does
    let started = ContinuousClock.now
    await rig.controller.handBackIfStopped(sleepTimerFired: true)
    #expect(ContinuousClock.now - started < .seconds(1))
    #expect(rig.session.calls == ["category", "active:true", "active:false"])
  }

  @Test func anOrdinaryPauseKeepsTheSession() async throws {
    let rig = try await Rig()
    await rig.controller.activate()
    await rig.h.engine.pause()  // a grown-up pausing mid-story
    await rig.controller.handBackIfStopped()
    #expect(rig.session.calls == ["category", "active:true"])
    // A timer still armed (not fired) changes nothing: resuming stays instant.
    await rig.controller.handBackIfStopped()
    #expect(rig.session.calls == ["category", "active:true"])
  }

  @Test func theTimersFlagAloneDoesNotHandBackWhileStillPlaying() async throws {
    let rig = try await Rig()
    await rig.controller.activate()
    #expect(rig.h.engine.isPlaying)
    await rig.controller.handBackIfStopped(sleepTimerFired: true)
    #expect(rig.session.calls == ["category", "active:true"])
  }

  @Test func stoppingOrUnloadingHandsTheAudioBack() async throws {
    let stopped = try await Rig()
    await stopped.controller.activate()
    await stopped.h.engine.stop()
    await stopped.controller.handBackIfStopped()
    #expect(stopped.session.calls.last == "active:false")

    let unloaded = try await Rig()
    await unloaded.controller.activate()
    await unloaded.h.engine.unload()
    await unloaded.controller.handBackIfStopped()
    #expect(unloaded.session.calls.last == "active:false")
  }

  @Test func nothingIsHandedBackWhileCasting() async throws {
    let rig = try await Rig()
    await rig.controller.activate()
    await rig.h.engine.switchPlayer(to: FakeAudioPlayer(), kind: .remote)
    await rig.controller.handBackIfStopped(sleepTimerFired: true)
    #expect(rig.session.calls == ["category", "active:true"])
  }

  @Test func theHandbackLeavesTheVolumeWatchAlone() async throws {
    let rig = try await Rig()
    await rig.controller.setVolumeWatch(true)
    await rig.h.engine.stop()
    await rig.controller.handBackIfStopped()
    #expect(rig.controller.isWatchingVolume)
    #expect(rig.session.calls == ["watch", "active:true"])
  }

  @Test func theHandbackNeverInterruptsVoiceSearch() async throws {
    let rig = try await Rig()
    await rig.h.engine.pause()
    #expect(await rig.controller.beginListening())
    await rig.controller.handBackIfStopped(sleepTimerFired: true)
    #expect(rig.controller.isListening)
    #expect(rig.session.calls == ["listening", "active:true"])
  }

  @Test func theHandbackHappensOnceWhenAskedTwice() async throws {
    let rig = try await Rig()
    await rig.controller.activate()
    await rig.h.engine.pause()
    await rig.controller.handBackIfStopped(sleepTimerFired: true)
    await rig.controller.handBackIfStopped(sleepTimerFired: true)
    #expect(rig.session.calls == ["category", "active:true", "active:false"])
  }

  /// Kid mode puts a paused story away (`unloadKeepingPlace`): that is not the end of anything,
  /// so a Spotify that was paused by us must not start. The next story that starts clears it.
  @Test func puttingAStoryAwayForKidModeDoesNotHandBack() async throws {
    let rig = try await Rig()
    await rig.controller.activate()
    await rig.h.engine.pause()
    await rig.h.engine.unloadKeepingPlace()
    #expect(!rig.h.engine.isLoaded)
    await rig.controller.handBackIfStopped()
    #expect(rig.session.calls == ["category", "active:true"])
    await rig.h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await rig.h.engine.stop()
    await rig.controller.handBackIfStopped()
    #expect(rig.session.calls.last == "active:false")
  }

  /// A `.minutes` timer keeps running while the story is paused. When it fires then, nothing was
  /// playing, so this is a plain pause that happens to be late: Spotify must not start.
  @Test func aMinutesTimerFiringOnAPausedStoryDoesNotHandBack() async throws {
    let rig = try await Rig()
    await rig.controller.activate()
    rig.h.engine.sleepTimer.set(.minutes(15))
    await rig.h.engine.pause()
    await rig.h.scheduler.fireLast()
    await rig.settle()
    #expect(rig.h.engine.sleepTimer.mode == .off)
    #expect(rig.session.calls == ["category", "active:true"])
  }

  /// The timer runs out while the next story is being loaded (an auto-advance): the engine says
  /// "not playing" right then, but by the time the timer's pause runs the new story plays.
  @Test func aMinutesTimerFiringDuringAnAutoAdvanceHandsBack() async throws {
    let rig = try await Rig()
    await rig.controller.activate()
    rig.h.engine.sleepTimer.set(.minutes(15))
    let h = rig.h
    h.player.onLoad = {
      h.player.onLoad = nil
      Task { @MainActor in await h.scheduler.fireLast() }  // queued behind the load
    }
    await h.send(.time(899), .ended)  // story 1 ends, story 2 loads, the timer fires meanwhile
    while h.engine.sleepTimer.mode != .off { await Task.yield() }
    await h.engine.flush()
    for _ in 0..<500 where rig.session.calls.last != "active:false" { await Task.yield() }
    await rig.settle()
    #expect(h.engine.current?.id == "legends-s1-e02" && !h.engine.isPlaying)
    #expect(rig.session.calls == ["category", "active:true", "active:false"])
  }

  /// A user's pause that was queued first has already paused the story when the timer's turn
  /// comes: a plain pause, so nothing is handed back.
  @Test func aUserPauseQueuedBeforeTheTimerFiresIsAPlainPause() async throws {
    let rig = try await Rig()
    await rig.controller.activate()
    rig.h.engine.sleepTimer.set(.minutes(15))
    let h = rig.h
    h.player.onLoad = {
      h.player.onLoad = nil
      Task { @MainActor in await h.engine.pause() }
      Task { @MainActor in await h.scheduler.fireLast() }
    }
    await h.send(.time(899), .ended)
    while h.engine.sleepTimer.mode != .off { await Task.yield() }
    await h.engine.flush()
    await rig.settle()
    #expect(!h.engine.isPlaying)
    #expect(rig.session.calls == ["category", "active:true"])
  }

  @Test func aMinutesTimerFiringOnAPlayingStoryHandsBack() async throws {
    let rig = try await Rig()
    await rig.controller.activate()
    rig.h.engine.sleepTimer.set(.minutes(15))
    await rig.h.scheduler.fireLast()
    await rig.settle()
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.session.calls == ["category", "active:true", "active:false"])
  }

  /// A one-story bedtime run that ends by itself, end to end with the fake player: the session
  /// is released, with no help from the app (the engine reports the stop).
  @Test func aOneStoryRunEndingNaturallyReleasesTheSession() async throws {
    let rig = try await Rig()
    await rig.controller.activate()
    rig.h.engine.sleepTimer.set(.stories(1))
    await rig.h.send(.time(899), .ended)
    await rig.settle()
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.session.calls == ["category", "active:true", "active:false"])
  }

  /// Switching the timer off straight on the engine (kid mode does) is not a stop.
  @Test func turningTheTimerOffDirectlyHandsNothingBack() async throws {
    let rig = try await Rig()
    await rig.controller.activate()
    rig.h.engine.sleepTimer.set(.minutes(15))
    await rig.h.engine.pause()
    rig.h.engine.sleepTimer.set(.off)
    await rig.settle()
    #expect(rig.session.calls == ["category", "active:true"])
  }

  /// A stop that ends a run on a speaker is not this phone's to hand back.
  @Test func aTimerStopWhileCastingHandsNothingBack() async throws {
    let rig = try await Rig()
    await rig.controller.activate()
    await rig.h.engine.switchPlayer(to: FakeAudioPlayer(), kind: .remote)
    rig.h.engine.sleepTimer.set(.stories(1))
    await rig.h.send(.time(899), .ended)
    await rig.settle()
    #expect(rig.session.calls == ["category", "active:true"])
  }

  @Test func stopCancelsSubscriptions() async throws {
    let rig = try await Rig()
    rig.controller.stop()
    #expect(rig.notes.cancelled == 4)
  }

  @Test func systemNotificationNamesMatchTheRealConstants() {
    #if os(iOS)
      #expect(SystemNotifications.interruption == AVAudioSession.interruptionNotification)
      #expect(SystemNotifications.routeChange == AVAudioSession.routeChangeNotification)
      #expect(
        SystemNotifications.didEnterBackground == UIApplication.didEnterBackgroundNotification)
      #expect(
        SystemNotifications.mediaServicesReset
          == AVAudioSession.mediaServicesWereResetNotification)
      #expect(
        SystemNotifications.interruptionBegan == AVAudioSession.InterruptionType.began.rawValue)
      #expect(
        SystemNotifications.shouldResume == AVAudioSession.InterruptionOptions.shouldResume.rawValue
      )
      #expect(
        SystemNotifications.oldDeviceUnavailable
          == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue)
    #endif
  }
}
