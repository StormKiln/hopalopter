import Foundation
import MWPCore
import MediaPlayer
import Testing

@testable import MWPKit

#if canImport(UIKit)
  import UIKit
#else
  import AppKit
#endif

func testImage() -> PlatformImage {
  #if canImport(UIKit)
    UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { _ in }
  #else
    NSImage(size: NSSize(width: 4, height: 4))
  #endif
}

@MainActor final class FakeNowPlayingSink: NowPlayingSink {
  private(set) var writes = 0
  var nowPlayingInfo: [String: Any]? {
    didSet { writes += 1 }
  }
  func string(_ key: String) -> String? { nowPlayingInfo?[key] as? String }
  func double(_ key: String) -> Double? { nowPlayingInfo?[key] as? Double }
}

@MainActor final class FakeRemoteCommands: RemoteCommandRegistering {
  private var handlers:
    [RemoteCommandKind: @MainActor (RemoteCommandInput) -> RemoteCommandResult] =
      [:]
  private(set) var cancelled = 0
  func register(
    _ kind: RemoteCommandKind,
    handler: @escaping @MainActor @Sendable (RemoteCommandInput) -> RemoteCommandResult
  ) -> NotificationSubscription {
    handlers[kind] = handler
    registerCalls += 1
    return NotificationSubscription { [weak self] in self?.cancelled += 1 }
  }
  private(set) var registerCalls = 0
  private(set) var enabled: [RemoteCommandKind: Bool] = [:]
  func setEnabled(_ kind: RemoteCommandKind, _ isEnabled: Bool) { enabled[kind] = isEnabled }

  var registered: Set<RemoteCommandKind> { Set(handlers.keys) }
  @discardableResult func fire(_ kind: RemoteCommandKind, _ input: RemoteCommandInput = .init())
    -> RemoteCommandResult
  { handlers[kind]!(input) }
}

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct NowPlayingControllerTests {
  @MainActor final class Clock {
    var t: TimeInterval = 1000
  }

  @MainActor struct Rig {
    let h: Harness
    let sink = FakeNowPlayingSink()
    let commands = FakeRemoteCommands()
    let clock = Clock()
    let controller: NowPlayingController

    init(artwork: @escaping @MainActor (Episode) async -> PlatformImage? = { _ in nil })
      async throws
    {
      h = try await Harness()
      let clock = clock
      controller = NowPlayingController(
        engine: h.engine, catalog: h.catalog, sink: sink, commands: commands, artist: "Magic Woods",
        artworkImage: artwork, now: { clock.t })
      controller.registerRemoteCommands()
    }

    func play(_ id: String = "legends-s1-e01") async {
      await h.engine.play(episodeId: id, listeners: [a], reason: .userSelected)
      controller.refresh()
    }
  }

  @Test func publishesStoryInfoWhilePlaying() async throws {
    let rig = try await Rig()
    #expect(rig.sink.nowPlayingInfo == nil)
    await rig.play()
    let s = rig.sink
    #expect(s.string(MPMediaItemPropertyTitle) == "The Pumpkin of Magic Woods (Part I)")
    #expect(s.string(MPMediaItemPropertyAlbumTitle) == "Legends of Magic Woods, season 1")
    #expect(s.string(MPMediaItemPropertyArtist) == "Magic Woods")
    #expect(s.double(MPMediaItemPropertyPlaybackDuration) == 900)
    #expect(s.double(MPNowPlayingInfoPropertyElapsedPlaybackTime) == 0)
    #expect(s.double(MPNowPlayingInfoPropertyPlaybackRate) == 1)
  }

  @Test func albumUsesTheSeasonNumberAcrossSeasons() async throws {
    let rig = try await Rig()
    await rig.play("legends-s2-e01")
    #expect(rig.sink.string(MPMediaItemPropertyAlbumTitle) == "Legends of Magic Woods, season 2")
  }

  @Test func pauseSetsRateZeroAtTheSavedPosition() async throws {
    let rig = try await Rig()
    await rig.play()
    await rig.h.send(.time(30))
    await rig.h.engine.pause()
    rig.controller.refresh()
    #expect(rig.sink.double(MPNowPlayingInfoPropertyPlaybackRate) == 0)
    #expect(rig.sink.double(MPNowPlayingInfoPropertyElapsedPlaybackTime) == 30)
    await rig.h.engine.resume()
    rig.controller.refresh()
    #expect(rig.sink.double(MPNowPlayingInfoPropertyPlaybackRate) == 1)
  }

  @Test func rateChangeIsPublished() async throws {
    let rig = try await Rig()
    await rig.play()
    rig.h.engine.setRate(1.25)
    rig.controller.refresh()
    #expect(rig.sink.double(MPNowPlayingInfoPropertyPlaybackRate) == 1.25)
  }

  @Test func nextStoryReplacesTheInfo() async throws {
    let rig = try await Rig()
    await rig.play()
    await rig.h.engine.next()
    rig.controller.refresh()
    #expect(rig.sink.string(MPMediaItemPropertyTitle) == "The Pumpkin of Magic Woods (Part II)")
    #expect(rig.sink.double(MPMediaItemPropertyPlaybackDuration) == 840.5)
    #expect(rig.sink.double(MPNowPlayingInfoPropertyElapsedPlaybackTime) == 0)
  }

  @Test func ticksWithinDriftIntervalDoNotRepublishButSeeksAndDriftDo() async throws {
    let rig = try await Rig()
    await rig.play()
    let base = rig.sink.writes

    // Normal playback: position and wall time advance together. The system extrapolates the
    // elapsed time itself, so a minute of ticks publishes nothing (battery, #116).
    #expect(NowPlayingController.driftInterval == 60)
    for i in 1...59 {
      rig.clock.t += 1
      await rig.h.send(.time(Double(i)))
      rig.controller.refresh()
    }
    #expect(rig.sink.writes == base)

    // Reaching the drift interval republishes.
    rig.clock.t += 1
    await rig.h.send(.time(60))
    rig.controller.refresh()
    #expect(rig.sink.writes == base + 1)
    #expect(rig.sink.double(MPNowPlayingInfoPropertyElapsedPlaybackTime) == 60)

    // A jump is a seek: republished at once.
    rig.clock.t += 1
    await rig.h.engine.seek(to: 300)
    rig.controller.refresh()
    #expect(rig.sink.writes == base + 2)
    #expect(rig.sink.double(MPNowPlayingInfoPropertyElapsedPlaybackTime) == 300)
  }

  @Test func artworkArrivesLaterWithoutBlocking() async throws {
    let gate = Gate()
    let rig = try await Rig(artwork: { _ in
      await gate.pass()
      return testImage()
    })
    await rig.play("legends-s1-e02")
    #expect(rig.sink.nowPlayingInfo?[MPMediaItemPropertyArtwork] == nil)
    #expect(rig.sink.string(MPMediaItemPropertyTitle) != nil)
    await gate.release()
    await settle()
    #expect(rig.sink.nowPlayingInfo?[MPMediaItemPropertyArtwork] is MPMediaItemArtwork)
    #expect(rig.sink.string(MPMediaItemPropertyTitle) == "The Pumpkin of Magic Woods (Part II)")
  }

  @Test func staleArtworkForAReplacedStoryIsDropped() async throws {
    let gate = Gate()
    let rig = try await Rig(artwork: { ep in
      if ep.id == "legends-s1-e01" { await gate.pass() }
      return nil
    })
    await rig.play()
    await rig.h.engine.next()
    rig.controller.refresh()
    await gate.release()
    await settle()
    #expect(rig.sink.string(MPMediaItemPropertyTitle) == "The Pumpkin of Magic Woods (Part II)")
    #expect(rig.sink.nowPlayingInfo?[MPMediaItemPropertyArtwork] == nil)
  }

  @Test func observationRepublishesOnEngineChanges() async throws {
    let rig = try await Rig()
    rig.controller.startObserving()
    await rig.h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await settle()
    #expect(rig.sink.string(MPMediaItemPropertyTitle) == "The Pumpkin of Magic Woods (Part I)")
    await rig.h.engine.pause()
    await settle()
    #expect(rig.sink.double(MPNowPlayingInfoPropertyPlaybackRate) == 0)
  }

  @Test func artworkRequestHandlerRunsOffTheMainActor() async throws {
    let art = NowPlayingController.makeArtwork(testImage())
    let size = await Task.detached { art.image(at: CGSize(width: 2, height: 2))?.size }.value
    #expect(size != nil)
  }

  @Test func remoteCommandDispatchWorksFromABackgroundThread() async throws {
    let rig = try await Rig()
    await rig.play()
    let handler: @MainActor @Sendable (RemoteCommandInput) -> RemoteCommandResult = { input in
      #expect(Thread.isMainThread)
      return input.rate == 1 ? .success : .noSuchContent
    }
    let (ok, missing) = await Task.detached {
      (
        SystemRemoteCommands.dispatch(.init(rate: 1), to: handler),
        SystemRemoteCommands.dispatch(.init(rate: 2), to: handler)
      )
    }.value
    #expect(ok == .success)
    #expect(missing == .noSuchContent)
    #expect(SystemRemoteCommands.dispatch(.init(rate: 1), to: handler) == .success)
  }

  @Test func registeringTwiceIsANoOpAndUnregisterRemovesHandlers() async throws {
    let rig = try await Rig()  // Rig already registered once
    let count = rig.commands.registerCalls
    rig.controller.registerRemoteCommands()
    #expect(rig.commands.registerCalls == count)
    rig.controller.unregisterRemoteCommands()
    #expect(rig.commands.cancelled == count)
    rig.controller.registerRemoteCommands()
    #expect(rig.commands.registerCalls == count * 2)
  }

  @Test func artistDefaultsToTheBrandName() async throws {
    let h = try await Harness()
    let sink = FakeNowPlayingSink()
    let controller = NowPlayingController(
      engine: h.engine, catalog: h.catalog, sink: sink, commands: FakeRemoteCommands())
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    controller.refresh()
    #expect(sink.string(MPMediaItemPropertyArtist) == Brand.displayName)
  }

  @Test func commandsReportWhenTheEngineWouldDoNothing() async throws {
    let rig = try await Rig()
    await rig.play("tales-s1-e01")  // the last story of the library
    #expect(rig.commands.fire(.nextTrack) == .noSuchContent)
    await rig.h.send(.ended)
    #expect(!rig.h.engine.isLoaded)
    #expect(rig.commands.fire(.skipForward) == .commandFailed)
    #expect(rig.commands.fire(.skipBackward) == .commandFailed)
    #expect(rig.commands.fire(.changePlaybackPosition, .init(position: 3)) == .commandFailed)
    #expect(rig.commands.fire(.pause) == .commandFailed)
    #expect(rig.commands.fire(.play) == .success)  // plays it again
    await settle()
    #expect(rig.h.engine.isPlaying)
  }

  @Test func remotePlayReactivatesTheSessionBeforeResuming() async throws {
    let h = try await Harness()
    let session = FakeAudioSession()
    let controller = AudioSessionController(
      engine: h.engine, session: session, notifications: FakeNotificationSource())
    let commands = FakeRemoteCommands()
    let engine = h.engine
    nonisolated(unsafe) var playingWhenActivated: [Bool] = []
    let now = NowPlayingController(
      engine: engine, catalog: h.catalog, sink: FakeNowPlayingSink(), commands: commands,
      activateSession: {
        playingWhenActivated.append(engine.isPlaying)
        await controller.activate()
      })
    now.registerRemoteCommands()
    await engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await controller.activate()
    await engine.pause()
    await controller.deactivateIfIdle()
    #expect(session.calls.last == "active:false")

    #expect(commands.fire(.play) == .success)
    await settle()
    #expect(session.calls.suffix(2) == ["category", "active:true"])
    #expect(playingWhenActivated == [false])
    #expect(engine.isPlaying)

    // Toggle that pauses doesn't touch the session; toggle that plays does.
    commands.fire(.togglePlayPause)
    await settle()
    #expect(!engine.isPlaying)
    #expect(playingWhenActivated == [false])
    await controller.deactivateIfIdle()
    commands.fire(.togglePlayPause)
    await settle()
    #expect(playingWhenActivated == [false, false])
    #expect(session.calls.last == "active:true")
    #expect(engine.isPlaying)
  }

  @Test func nextAndPreviousEnabledFollowTheEngine() async throws {
    let rig = try await Rig()
    rig.controller.refresh()
    #expect(rig.commands.enabled[.nextTrack] == false)
    #expect(rig.commands.enabled[.previousTrack] == false)
    await rig.play("legends-s1-e02")
    #expect(rig.commands.enabled[.nextTrack] == true)
    #expect(rig.commands.enabled[.previousTrack] == true)
    await rig.play("legends-s2-e01")  // last story of its collection: the next one follows
    #expect(rig.commands.enabled[.nextTrack] == true)
    #expect(rig.commands.enabled[.previousTrack] == true)
    await rig.play("tales-s1-e01")  // the library's last story; the previous collection's before it
    #expect(rig.commands.enabled[.nextTrack] == false)
    #expect(rig.commands.enabled[.previousTrack] == true)
  }

  @Test func registersEveryRemoteCommand() async throws {
    let rig = try await Rig()
    #expect(rig.commands.registered == Set(RemoteCommandKind.allCases))
  }

  @Test func remoteCommandsFailWithoutAStory() async throws {
    let rig = try await Rig()
    for kind in RemoteCommandKind.allCases {
      #expect(rig.commands.fire(kind, .init(position: 1, rate: 1)) != .success)
    }
  }

  @Test func remoteCommandsDriveTheEngine() async throws {
    let rig = try await Rig()
    await rig.play()
    let engine = rig.h.engine
    await rig.h.send(.time(100))

    #expect(rig.commands.fire(.pause) == .success)
    await settle()
    #expect(!engine.isPlaying)

    #expect(rig.commands.fire(.play) == .success)
    await settle()
    #expect(engine.isPlaying)

    #expect(rig.commands.fire(.togglePlayPause) == .success)
    await settle()
    #expect(!engine.isPlaying)
    rig.commands.fire(.togglePlayPause)
    await settle()
    #expect(engine.isPlaying)

    rig.commands.fire(.skipForward, .init(skipInterval: 15))
    await settle()
    #expect(rig.h.player.seeks.last == 115)
    rig.commands.fire(.skipBackward, .init(skipInterval: 15))
    await settle()
    #expect(rig.h.player.seeks.last == 100)

    #expect(rig.commands.fire(.changePlaybackPosition, .init(position: 321)) == .success)
    await settle()
    #expect(rig.h.player.seeks.last == 321)
    #expect(rig.commands.fire(.changePlaybackPosition) == .commandFailed)

    #expect(rig.commands.fire(.changePlaybackRate, .init(rate: 1.5)) == .success)
    #expect(engine.rate == 1.5)
    #expect(rig.sink.double(MPNowPlayingInfoPropertyPlaybackRate) == 1.5)
    #expect(rig.commands.fire(.changePlaybackRate, .init(rate: 3)) == .commandFailed)

    #expect(rig.commands.fire(.nextTrack) == .success)
    await settle()
    #expect(engine.current?.id == "legends-s1-e02")
    #expect(rig.commands.fire(.previousTrack) == .success)
    await settle()
    #expect(engine.current?.id == "legends-s1-e01")
  }

  @Test func republishAfterMediaResetRegistersAndPublishesAgain() async throws {
    let rig = try await Rig()
    await rig.play()
    let writes = rig.sink.writes
    let registered = rig.commands.registerCalls
    rig.controller.refresh()
    #expect(rig.sink.writes == writes)  // nothing changed: cached
    rig.controller.republish()
    #expect(rig.sink.writes == writes + 1)
    #expect(rig.sink.string(MPMediaItemPropertyTitle) != nil)
    #expect(rig.commands.cancelled == registered)
    #expect(rig.commands.registerCalls == 2 * registered)
    #expect(rig.commands.registered == Set(RemoteCommandKind.allCases))
  }

  @Test func whileCastingTheRateIsOneAndCannotBeChanged() async throws {
    let rig = try await Rig()
    await rig.play()
    #expect(rig.h.engine.setRate(1.5))
    rig.controller.startObserving()
    await rig.h.engine.switchPlayer(to: FakeAudioPlayer(), kind: .remote)
    await Task.yield()
    rig.controller.refresh()
    #expect(rig.sink.double(MPNowPlayingInfoPropertyPlaybackRate) == 1)
    #expect(rig.commands.enabled[.changePlaybackRate] == false)
    #expect(rig.commands.fire(.changePlaybackRate, .init(rate: 1.25)) == .commandFailed)
    #expect(rig.h.engine.rate == 1.5)

    await rig.h.engine.switchPlayer(to: FakeAudioPlayer(), kind: .local)
    rig.controller.refresh()
    #expect(rig.sink.double(MPNowPlayingInfoPropertyPlaybackRate) == 1.5)
    #expect(rig.commands.enabled[.changePlaybackRate] == true)
  }
}
