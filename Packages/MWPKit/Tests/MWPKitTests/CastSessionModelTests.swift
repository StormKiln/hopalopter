import Foundation
import Testing

@testable import MWPKit

/// A remote player whose load always fails (the receiver refused the item).
@MainActor final class FailingRemotePlayer: RemoteAudioPlayer {
  struct LoadFailed: Error {}
  var currentTime: Double = 0
  var rate: Float = 1
  var volume: Float = 1
  private(set) var reloads = 0
  func load(
    _ url: URL, startAt: Double, metadata: AudioItemMetadata?, onEvent: @escaping AudioEventSink
  ) async throws { throw LoadFailed() }
  func play() {}
  func pause() {}
  func seek(to seconds: Double) async {}
  func reload(url: URL, artworkURL: URL?, upcoming: [AudioQueueItem]) { reloads += 1 }
  func adopt(_ status: RemoteStatus, item: RemoteItem?) {}
  func owns(_ item: RemoteItem?) -> Bool { true }
  func freeze() {}
  func resync() {}
}

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct CastSessionModelTests {
  let e01CDN = audioCDN.url(for: "legends/s1/e01.m4a")

  @MainActor final class Rig {
    let h: Harness
    let provider: SwitchableProvider
    let remote = FakeRemoteMedia()
    let ticker = ManualTicker()
    let castPlayer: CastAudioPlayer
    let model: CastSessionModel
    var endSessionCalls = 0
    var deactivations = 0
    var savePoints = 0
    /// Who the app says is listening (for adopting a story the speaker already plays).
    var listeners = [a]
    var stopCastingCalls = 0
    var disconnectCalls = 0
    var rescans = 0
    var rescanDones = 0
    /// Devices a session was started with (moving to another speaker).
    var sessionStarts: [String] = []
    /// What starting a session returns (false: the SDK refused).
    var startSessionResult = true
    /// What discovery last saw of the speaker (nil: not since the app came to the front).
    var sighting: SpeakerSighting?
    /// Other phones with a session on the speaker. The SDK: when this phone is the only sender,
    /// ending its session stops the receiver, whatever is asked (`GCKSessionManager.h`).
    var otherSenders = 0
    /// The receiver app was stopped by this phone's session ending (the model of the SDK's rule).
    var receiverStopped = false
    /// Times the receiver was asked for its status through the adapter.
    var refreshes = 0
    /// Times the model said it left a speaker (its volume is gone).
    var speakerLefts = 0
    /// What the receiver does when asked whether it is still there (`receiverAnswers`).
    var receiverAnswers = true
    /// Times the SDK was asked to reconnect a session whose receiver is silent.
    var reconnects = 0
    var carPlay = false
    var mayReconnect = true
    /// The SDK has a session to reconnect.
    var holdsSession = true

    init(
      castPlayer custom: (any RemoteAudioPlayer)? = nil, receiverWait: Duration = .seconds(60),
      commandHold: Duration = .seconds(60), rejoinRetry: Duration = .milliseconds(10),
      lostWindow: Duration = .seconds(300), launchHold: Duration = .milliseconds(1),
      reconnectWait: Duration = .seconds(60),
      resumeMarker: (any CastResumeMarking)? = nil,
      now: @escaping @MainActor () -> Date = { Date() },
      bedtimeStore: (any BedtimeRunStoring)? = nil,
      bedtimeNow: @escaping @MainActor () -> Date = { Date() }
    ) async throws {
      let provider = SwitchableProvider(audioCDN)
      self.provider = provider
      h = try await Harness(
        endpointProvider: provider, bedtimeStore: bedtimeStore, bedtimeNow: bedtimeNow)
      castPlayer = CastAudioPlayer(remote: remote, ticker: ticker)
      var hooks = CastSessionModel.Hooks()
      model = CastSessionModel(
        engine: h.engine, castPlayer: custom ?? castPlayer,
        endpoint: provider, catalog: h.catalog, receiverWait: receiverWait,
        moveRetryDelay: .seconds(60),  // tests send `.moveRetryElapsed` themselves
        commandHold: commandHold, rejoinRetry: rejoinRetry, lostWindow: lostWindow,
        launchHold: launchHold, resumeMarker: resumeMarker ?? FakeResumeMarker(),
        reconnectWait: reconnectWait, now: now)
      // Weak: a join or a wait the model's tasks still run when a test ends must not reach a
      // rig that is gone.
      hooks.endSession = { [weak self] in
        guard let self else { return }
        endSessionCalls += 1
        if otherSenders == 0 { receiverStopped = true }
      }
      hooks.deactivateLocalAudio = { [weak self] in self?.deactivations += 1 }
      hooks.savePoint = { [weak self] in self?.savePoints += 1 }
      hooks.listeners = { [weak self] in self?.listeners ?? [] }
      hooks.stopCasting = { [weak self] in
        guard let self else { return }
        stopCastingCalls += 1
        receiverStopped = true
      }
      hooks.startSession = { [weak self] device in
        guard let self else { return false }
        sessionStarts.append(device)
        return startSessionResult
      }
      hooks.disconnect = { [weak self] in
        guard let self else { return }
        disconnectCalls += 1
        if otherSenders == 0 { receiverStopped = true }
      }
      hooks.speakerLeft = { [weak self] in self?.speakerLefts += 1 }
      hooks.rescanSpeakers = { [weak self] in self?.rescans += 1 }
      hooks.rescanFinished = { [weak self] in self?.rescanDones += 1 }
      hooks.speakerSighting = { [weak self] _ in self?.sighting }
      hooks.refreshReceiver = { [weak self] in self?.refreshes += 1 }
      hooks.receiverMedia = { [weak self] in self?.remote.snapshot }
      hooks.receiverAnswers = { [weak self] in self?.receiverAnswers ?? false }
      hooks.reconnectSession = { [weak self] in
        self?.reconnects += 1
        return self?.holdsSession ?? false
      }
      hooks.mayReconnect = { [weak self] in self?.mayReconnect ?? true }
      hooks.isCarPlayConnected = { [weak self] in self?.carPlay ?? false }
      model.hooks = hooks
    }

    /// Plays legends-s1-e01 locally from `position`.
    func playLocally(at position: Double) async {
      await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
      await h.send(.time(position))
    }

    /// The receiver's item `id` of the latest load (as a resumed session reports it).
    func own(_ id: String?, _ itemId: Int) -> RemoteItem {
      RemoteItem(episodeId: id, itemId: itemId, nonce: remote.nonces.last)
    }

    /// The receiver reports `status` for the latest load; waits until the engine handled it.
    func report(_ status: RemoteStatus, item: RemoteItem? = nil) async {
      remote.report(status, item: item)
      await h.engine.flush()  // queued behind the event
    }

    /// Sends `event`. A receiver the event carries is what the SDK's client holds (the snapshot
    /// is taken from it and a later request for the status is answered from it), unless
    /// `holdsIt` is false: the client then holds whatever the test cached before.
    func send(_ event: CastSessionModel.Event, clientHoldsIt holdsIt: Bool = true) async {
      if holdsIt {
        switch event {
        case .started(_, let media?, _, _), .receiverReported(let media):
          if let status = media.status { remote.cache(status, item: media.item) }
        default: break
        }
      }
      await model.send(event).value
    }
  }

  @Test func connectingThenConnectedMovesTheStoryToTheSpeaker() async throws {
    let rig = try await Rig()
    await rig.playLocally(at: 300)
    await rig.send(.starting)
    #expect(rig.model.state == .connecting)
    await rig.send(.started(deviceName: "Living Room"))

    #expect(rig.model.state == .connected(deviceName: "Living Room"))
    #expect(rig.model.deviceName == "Living Room")
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(rig.remote.loads.map(\.url) == [e01CDN])
    #expect(rig.remote.loads.last?.startAt == 300)
    #expect(rig.remote.isPlaying)
    #expect(rig.h.engine.isPlaying)
    #expect(!rig.h.player.isPlaying)
    #expect(rig.deactivations == 1)
    #expect(rig.endSessionCalls == 0)
  }

  @Test func handoverWithoutTheInternetEndsTheSessionAndKeepsPlayingHere() async throws {
    let rig = try await Rig()
    await rig.playLocally(at: 120)
    rig.provider.set(nil)
    await rig.send(.started(deviceName: "Living Room"))

    #expect(rig.endSessionCalls == 1)
    #expect(rig.model.state == .idle)
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(rig.h.engine.isPlaying)
    #expect(rig.h.player.isPlaying)
    #expect(rig.h.engine.lastError == PlaybackEngine.castNeedsInternetMessage)
    #expect(rig.deactivations == 0)
    #expect(rig.remote.loads.isEmpty)

    // The SDK then reports the session it was asked to end: nothing more to do.
    await rig.send(.ending)
    await rig.send(.ended)
    #expect(rig.model.state == .idle)
    #expect(rig.h.player.loads.count == 1)
    #expect(rig.h.player.isPlaying)
  }

  @Test func failedLoadOnTheSpeakerEndsTheSessionAndComesBackHere() async throws {
    let failing = FailingRemotePlayer()
    let rig = try await Rig(castPlayer: failing)
    await rig.playLocally(at: 120)
    await rig.send(.started(deviceName: "Living Room"))

    #expect(rig.endSessionCalls == 1)
    #expect(rig.model.state == .idle)
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(rig.h.engine.player === rig.h.player)
    #expect(rig.h.engine.lastError == PlaybackEngine.castPlayFailedMessage)
    #expect(try await rig.h.saved(a, "legends-s1-e01") == 120)
    #expect(rig.deactivations == 0)
  }

  @Test func sessionEndSavesThePlaceAndComesBackPausedThere() async throws {
    let rig = try await Rig()
    await rig.playLocally(at: 300)
    await rig.send(.started(deviceName: "Living Room"))
    await rig.report(.playing(400))
    #expect(rig.h.engine.position == 400)

    await rig.send(.ending)
    #expect(rig.model.state == .ending)
    await rig.send(.ended)

    #expect(rig.model.state == .idle)
    #expect(rig.model.deviceName == nil)
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(rig.h.engine.player === rig.h.player)
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.h.engine.isLoaded)
    #expect(rig.h.engine.current?.id == "legends-s1-e01")
    #expect(rig.h.player.loads.last == .init(url: e01CDN, startAt: 400))
    #expect(!rig.h.player.isPlaying)
    #expect(rig.remote.pauseCount >= 1)
    #expect(try await rig.h.saved(a, "legends-s1-e01") == 400)
    #expect(rig.savePoints == 1)
    #expect(rig.endSessionCalls == 0)
  }

  /// Casting legends-s1-e01 from 300, then the session is suspended.
  func castThenSuspend(_ rig: Rig) async {
    await rig.playLocally(at: 300)
    await rig.send(.started(deviceName: "Living Room"))
    await rig.report(.playing(410))
    await rig.send(.suspended)
  }

  @Test func suspensionChangesNothing() async throws {
    let rig = try await Rig()
    await castThenSuspend(rig)
    #expect(rig.model.state == .suspended(deviceName: "Living Room"))
    #expect(rig.model.statusLine == "Reconnecting to Living Room…")
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(rig.h.engine.isPlaying)
    #expect(rig.remote.pauseCount == 0)
    #expect(rig.h.player.loads.count == 1)
    #expect(rig.savePoints == 0)
  }

  @Test func suspensionFreezesTheSpeakersPositionUntilItIsAdopted() async throws {
    let rig = try await Rig()
    await castThenSuspend(rig)
    // While suspended the SDK's view of the receiver is stale or empty: nothing reaches the
    // engine, and the place stays the last one heard before the suspension.
    rig.remote.isPlaying = true
    rig.remote.position = 0
    rig.ticker.tick()
    await rig.report(.playing(5))
    await rig.report(.paused(7))
    await rig.report(.buffering)
    rig.remote.position = 3
    rig.ticker.tick()
    await rig.h.engine.flush()
    #expect(rig.h.engine.position == 410)
    #expect(rig.h.engine.isPlaying)
    #expect(rig.castPlayer.currentTime == 410)
    #expect(!rig.ticker.isRunning)
    #expect(try await rig.h.saved(a, "legends-s1-e01") == 410)

    // Adopting the receiver's item takes updates again.
    rig.remote.position = 600  // the SDK's view is current again after the resume
    let receiver = ReceiverMedia(url: e01CDN, status: .playing(600), item: rig.own(nil, 1))
    await rig.send(.started(deviceName: "Living Room", receiver: receiver))
    await rig.h.engine.flush()
    #expect(rig.h.engine.position == 600)
    rig.remote.position = 601
    rig.ticker.tick()
    await rig.h.engine.flush()
    #expect(rig.h.engine.position == 601)
  }

  @Test func endAfterSuspensionSavesTheFrozenPlace() async throws {
    let rig = try await Rig()
    await castThenSuspend(rig)
    rig.remote.position = 5  // a stale SDK value after the drop
    await rig.send(.ended)
    #expect(try await rig.h.saved(a, "legends-s1-e01") == 410)
    #expect(rig.h.player.loads.last == .init(url: e01CDN, startAt: 410))
  }

  @Test func resumeAdoptsTheSpeakersItemAndItsPlace() async throws {
    let rig = try await Rig()
    await castThenSuspend(rig)
    let receiver = ReceiverMedia(url: e01CDN, status: .playing(600), item: rig.own(nil, 1))
    await rig.send(.started(deviceName: "Living Room", receiver: receiver))
    await rig.h.engine.flush()

    #expect(rig.model.state == .connected(deviceName: "Living Room"))
    #expect(rig.remote.loads.count == 1)  // adopted, not reloaded
    #expect(rig.remote.adoptions.count == 1)
    #expect(rig.h.engine.position == 600)
    #expect(try await rig.h.saved(a, "legends-s1-e01") == 600)
    #expect(rig.h.engine.activePlayerKind == .remote)
  }

  @Test func resumeAdoptsAMatchingItemUnderAnOlderKey() async throws {
    let rig = try await Rig()
    await castThenSuspend(rig)
    let oldKey = ContentEndpoint(cdnBase: audioCDN.cdnBase, audioKey: "old")
    let receiver = ReceiverMedia(
      url: oldKey.url(for: "legends/s1/e01.m4a"), status: .paused(500), item: rig.own(nil, 1))
    await rig.send(.started(deviceName: "Living Room", receiver: receiver))
    await rig.h.engine.flush()
    #expect(rig.remote.adoptions.count == 1)
    #expect(rig.h.engine.position == 500)
  }

  @Test func resumeAfterTheStoryFinishedOnTheSpeakerCreditsOnceAndPlaysTheNext() async throws {
    let rig = try await Rig()
    await castThenSuspend(rig)
    let receiver = ReceiverMedia(url: e01CDN, status: .ended, item: rig.own(nil, 1))
    await rig.send(.started(deviceName: "Living Room", receiver: receiver))
    await rig.h.engine.flush()

    #expect(try await rig.h.listens(a, "legends-s1-e01") == 1)
    #expect(rig.h.engine.current?.id == "legends-s1-e02")
    #expect(rig.remote.loads.last?.url == audioCDN.url(for: "legends/s1/e02.m4a"))
    #expect(rig.remote.loads.last?.startAt == 0)
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(rig.h.player.loads.count == 1)
  }

  @Test func resumeWithAFinishedStatusWithoutMediaInfoUsesTheGatesURL() async throws {
    let rig = try await Rig()
    await castThenSuspend(rig)
    // The bridge's gate locked e01's session at load; the receiver's idle FINISHED status after
    // the resume names only that session (no media information).
    var gate = RemoteSessionGate()
    gate.onLoadSent(url: e01CDN)
    gate.onLoadFinished(sessionID: 7)
    let receiver = ReceiverMedia(
      url: gate.urlForStatus(sessionID: 7, reportedURL: nil), status: .ended, item: rig.own(nil, 1))
    await rig.send(.started(deviceName: "Living Room", receiver: receiver))
    await rig.h.engine.flush()
    #expect(try await rig.h.listens(a, "legends-s1-e01") == 1)
    #expect(rig.h.engine.current?.id == "legends-s1-e02")
    #expect(rig.h.engine.activePlayerKind == .remote)
  }

  /// Whatever a resumed speaker plays that isn't our queue is left alone (#149): nothing is loaded
  /// on it, it is not told to pause, and the story is here, paused, with a notice.
  func expectGivenUp(_ rig: Rig, pauses: Int, loads: Int, notice: String) {
    #expect(rig.remote.adoptions.isEmpty)
    #expect(rig.remote.loads.count == loads)
    #expect(rig.remote.pauseCount == pauses)
    // The SDK stops the receiver when its last sender ends: a session whose media isn't ours is
    // never ended, so the receiver keeps playing.
    #expect(rig.endSessionCalls == 0)
    #expect(!rig.receiverStopped)
    #expect(rig.stopCastingCalls == 0)
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.h.engine.current?.id == "legends-s1-e01")
    #expect(rig.model.notice == notice)
    #expect(rig.model.isDetached)
  }

  @Test func resumeWithMediaThatIsNotOursLeavesItAloneAndBringsTheStoryBackPaused() async throws {
    let rig = try await Rig()
    await castThenSuspend(rig)
    let pauses = rig.remote.pauseCount
    let other = ReceiverMedia(
      url: URL(string: "https://elsewhere.example.com/other.m4a")!, status: .playing(30))
    await rig.send(.started(deviceName: "Living Room", receiver: other))
    expectGivenUp(
      rig, pauses: pauses, loads: 1,
      notice: "Living Room is playing something else. The story is paused here.")
  }

  @Test func resumeWithoutReceiverMediaBringsTheStoryBackPausedAfterTheWait() async throws {
    let rig = try await Rig()
    await castThenSuspend(rig)
    let pauses = rig.remote.pauseCount
    await rig.send(.started(deviceName: "Living Room", resumed: true))
    #expect(rig.remote.loads.count == 1)  // waits for the receiver rather than reload
    #expect(rig.h.engine.activePlayerKind == .remote)
    await rig.send(.receiverWaitElapsed)
    expectGivenUp(
      rig, pauses: pauses, loads: 1,
      notice: "Couldn\u{2019}t hear from Living Room. The story is paused here.")
  }

  @Test func endAfterSuspensionSavesAndComesBackHere() async throws {
    let rig = try await Rig()
    await castThenSuspend(rig)
    await rig.send(.ended)
    #expect(rig.model.state == .idle)
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.h.player.loads.last == .init(url: e01CDN, startAt: 410))
    #expect(try await rig.h.saved(a, "legends-s1-e01") == 410)
    #expect(rig.savePoints == 1)
  }

  @Test func statusLineSaysConnectedWhenTheSpeakerFailed() async throws {
    let rig = try await Rig()
    await rig.playLocally(at: 300)
    await rig.send(.started(deviceName: "Living Room"))
    #expect(rig.model.statusLine == "Playing on Living Room")
    await rig.report(.failed("nope"))
    #expect(rig.h.engine.lastError == PlaybackEngine.castPlayFailedMessage)
    #expect(rig.model.statusLine == "Connected to Living Room")
    await rig.send(.ended)
    #expect(rig.model.statusLine == nil)
  }

  @Test func sessionResumedAfterRelaunchPlaysTheNextStoryOnTheSpeaker() async throws {
    let rig = try await Rig()
    // Relaunch: nothing loaded yet, and the SDK reports the session it resumed.
    await rig.send(.started(deviceName: "Kitchen"))
    #expect(rig.model.state == .connected(deviceName: "Kitchen"))
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(rig.remote.loads.isEmpty)

    await rig.h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .startOver)
    #expect(rig.remote.loads.map(\.url) == [e01CDN])
    #expect(rig.remote.loads.last?.startAt == 0)
    #expect(rig.h.player.loads.isEmpty)
    #expect(rig.h.engine.isPlaying)
  }

  @Test func audioKeyChangeWhileCastingReloadsAtTheSamePlace() async throws {
    let rig = try await Rig()
    await rig.playLocally(at: 300)
    await rig.send(.started(deviceName: "Living Room"))
    await rig.report(.playing(350))

    let rotated = ContentEndpoint(cdnBase: audioCDN.cdnBase, audioKey: "k2")
    rig.provider.set(rotated)
    await rig.send(.audioKeyChanged)

    #expect(rig.remote.loads.count == 2)
    let reload = try #require(rig.remote.loads.last)
    #expect(reload.url == rotated.url(for: "legends/s1/e01.m4a"))
    #expect(reload.startAt == 350)
    #expect(reload.autoplay)
    #expect(rig.h.engine.activePlayerKind == .remote)
  }

  @Test func pauseAndPlayOnTheSpeakerItselfFollowHere() async throws {
    let rig = try await Rig()
    await rig.playLocally(at: 300)
    await rig.send(.started(deviceName: "Living Room"))
    await rig.report(.playing(350))
    rig.remote.position = 360
    await rig.report(.paused(360))
    #expect(!rig.h.engine.isPlaying)
    #expect(try await rig.h.saved(a, "legends-s1-e01") == 360)
    await rig.report(.playing(360))
    #expect(rig.h.engine.isPlaying)
  }

  @Test func audioKeyChangeWhilePlayingHereDoesNothing() async throws {
    let rig = try await Rig()
    await rig.playLocally(at: 300)
    rig.provider.set(ContentEndpoint(cdnBase: audioCDN.cdnBase, audioKey: "k2"))
    await rig.send(.audioKeyChanged)
    #expect(rig.remote.loads.isEmpty)
    #expect(rig.h.player.loads.count == 1)
  }

  @Test func sessionEndUsesTheLocalPlayerRebuiltWhileCasting() async throws {
    let rig = try await Rig()
    await rig.playLocally(at: 300)
    await rig.send(.started(deviceName: "Living Room"))
    await rig.report(.playing(400))
    let rebuilt = FakeAudioPlayer()  // media services were reset meanwhile
    await rig.h.engine.replaceLocalPlayer(rebuilt)
    await rig.send(.ended)
    #expect(rig.h.engine.player === rebuilt)
    #expect(rebuilt.loads.last == .init(url: e01CDN, startAt: 400))
    #expect(rig.h.player.loads.count == 1)
  }

  @Test func failedStartLeavesPlaybackAlone() async throws {
    let rig = try await Rig()
    await rig.playLocally(at: 50)
    await rig.send(.starting)
    await rig.send(.startFailed)
    #expect(rig.model.state == .idle)
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(rig.h.engine.isPlaying)
    #expect(rig.endSessionCalls == 0)
  }

  @Test func eventsAreHandledInOrder() async throws {
    let rig = try await Rig()
    await rig.playLocally(at: 300)
    // Not awaited one by one: an end right after a start must still land last.
    rig.model.send(.started(deviceName: "Living Room"))
    rig.model.send(.ending)
    await rig.model.send(.ended).value
    #expect(rig.model.state == .idle)
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(rig.h.player.loads.last?.startAt == 300)
    #expect(!rig.h.engine.isPlaying)
  }

  // MARK: Receiver queue

  let e02CDN = audioCDN.url(for: "legends/s1/e02.m4a")
  let s2e01CDN = audioCDN.url(for: "legends/s2/e01.mp3")
  let t01CDN = audioCDN.url(for: "tales/s1/e01.m4a")
  func item(_ id: String, _ itemId: Int) -> RemoteItem { RemoteItem(episodeId: id, itemId: itemId) }

  @Test func handoverLoadsAQueueOfTheRestOfTheLibrary() async throws {
    let rig = try await Rig()
    await rig.playLocally(at: 300)
    await rig.send(.started(deviceName: "Living Room"))
    let queue = try #require(rig.remote.queues.last)
    // Crosses the season, then the collection (Tales is the last story of the library).
    #expect(
      queue.map(\.episodeId) == [
        "legends-s1-e01", "legends-s1-e02", "legends-s2-e01", "tales-s1-e01",
      ])
    #expect(queue.map(\.url) == [e01CDN, e02CDN, s2e01CDN, t01CDN])
    #expect(queue.last?.subtitle == "Tales, season 1")
    #expect(rig.remote.loads.last?.startAt == 300)
    #expect(rig.remote.loads.count == 1)
  }

  @Test func everyStartWhileCastingLoadsAQueueFromThatStory() async throws {
    let rig = try await Rig()
    await rig.playLocally(at: 300)
    await rig.send(.started(deviceName: "Living Room"))
    await rig.h.engine.next()
    #expect(
      rig.remote.queues.last?.map(\.episodeId) == [
        "legends-s1-e02", "legends-s2-e01", "tales-s1-e01",
      ])
    await rig.h.engine.play(
      episodeId: "legends-s1-e01", listeners: [a], reason: .startOver)
    #expect(rig.remote.queues.last?.count == 4)
    #expect(rig.remote.loads.last?.startAt == 0)
  }

  @Test func theSpeakerMovingToTheNextItemAdvancesWithoutALoad() async throws {
    let rig = try await Rig()
    await rig.playLocally(at: 300)
    await rig.send(.started(deviceName: "Living Room"))
    await rig.report(.playing(880), item: item("legends-s1-e01", 1))
    await rig.report(.playing(0), item: item("legends-s1-e02", 2))

    #expect(rig.h.engine.current?.id == "legends-s1-e02")
    #expect(rig.h.engine.position == 0)
    #expect(rig.h.engine.isPlaying)
    #expect(rig.remote.loads.count == 1)  // the receiver advanced by itself
    #expect(try await rig.h.listens(a, "legends-s1-e01") == 1)
    #expect(try await rig.h.saved(a, "legends-s1-e02") == 0)

    // The statuses that follow, even repeated ones, credit nothing more.
    await rig.report(.playing(0), item: item("legends-s1-e02", 2))
    await rig.report(.playing(2), item: item("legends-s1-e02", 2))
    await rig.report(.buffering, item: item("legends-s1-e02", 2))
    #expect(try await rig.h.listens(a, "legends-s1-e01") == 1)
    #expect(try await rig.h.listens(a, "legends-s1-e02") == 0)
    #expect(rig.h.engine.position == 2)
    #expect(rig.remote.loads.count == 1)
  }

  @Test func theLastStoryEndingOnTheSpeakerIsCreditedOnce() async throws {
    let rig = try await Rig()
    await rig.h.engine.play(episodeId: "tales-s1-e01", listeners: [a], reason: .startOver)
    await rig.send(.started(deviceName: "Living Room"))
    await rig.report(.playing(100), item: item("tales-s1-e01", 1))
    await rig.report(.ended, item: item("tales-s1-e01", 1))
    await rig.report(.ended, item: item("tales-s1-e01", 1))
    #expect(try await rig.h.listens(a, "tales-s1-e01") == 1)
    #expect(rig.remote.loads.count == 1)
  }

  @Test func aCollectionsLastStoryEndingOnTheSpeakerCarriesOnIntoTheNextCollection() async throws {
    let rig = try await Rig()
    await rig.h.engine.play(episodeId: "legends-s2-e01", listeners: [a], reason: .startOver)
    await rig.send(.started(deviceName: "Living Room"))
    #expect(rig.remote.queues.last?.map(\.episodeId) == ["legends-s2-e01", "tales-s1-e01"])
    // The receiver moves on to the next collection's story by itself.
    await rig.report(.playing(590), item: item("legends-s2-e01", 1))
    await rig.report(.playing(0), item: item("tales-s1-e01", 2))
    #expect(rig.h.engine.current?.id == "tales-s1-e01")
    #expect(try await rig.h.listens(a, "legends-s2-e01") == 1)
    #expect(rig.remote.loads.count == 1)  // the queue did it, no new load
  }

  @Test func resumeAdoptsTheItemTheSpeakerMovedTo() async throws {
    let rig = try await Rig()
    await castThenSuspend(rig)  // e01 on the speaker, last heard at 410
    let receiver = ReceiverMedia(
      url: e02CDN, status: .playing(30), item: rig.own("legends-s1-e02", 2))
    await rig.send(.started(deviceName: "Living Room", receiver: receiver))
    await rig.h.engine.flush()

    #expect(rig.h.engine.current?.id == "legends-s1-e02")
    #expect(rig.h.engine.position == 30)
    #expect(rig.h.engine.isPlaying)
    #expect(rig.remote.loads.count == 1)  // adopted, not reloaded
    #expect(rig.remote.adoptions.count == 1)
    #expect(try await rig.h.listens(a, "legends-s1-e01") == 1)
    #expect(try await rig.h.listens(a, "legends-s1-e02") == 0)
    #expect(try await rig.h.saved(a, "legends-s1-e02") == 30)
    #expect(try await rig.h.saved(a, "legends-s1-e01") == 0)
  }

  @Test func resumeCreditsEveryStoryTheSpeakerFinishedMeanwhileOnceEach() async throws {
    let rig = try await Rig()
    await castThenSuspend(rig)
    let receiver = ReceiverMedia(
      url: s2e01CDN, status: .paused(5), item: rig.own("legends-s2-e01", 3))
    await rig.send(.started(deviceName: "Living Room", receiver: receiver))
    await rig.h.engine.flush()

    #expect(try await rig.h.listens(a, "legends-s1-e01") == 1)
    #expect(try await rig.h.listens(a, "legends-s1-e02") == 1)
    #expect(try await rig.h.listens(a, "legends-s2-e01") == 0)
    #expect(rig.h.engine.current?.id == "legends-s2-e01")
    #expect(rig.h.engine.position == 5)
    #expect(try await rig.h.saved(a, "legends-s2-e01") == 5)

    // The same resume reported again (the SDK may call it twice): nothing is credited again.
    await rig.send(.started(deviceName: "Living Room", receiver: receiver))
    await rig.h.engine.flush()
    #expect(try await rig.h.listens(a, "legends-s1-e01") == 1)
    #expect(try await rig.h.listens(a, "legends-s1-e02") == 1)
    #expect(rig.remote.loads.count == 1)
  }

  @Test func resumeOnTheSameItemCreditsNothing() async throws {
    let rig = try await Rig()
    await castThenSuspend(rig)
    let receiver = ReceiverMedia(
      url: e01CDN, status: .playing(500), item: rig.own("legends-s1-e01", 1))
    await rig.send(.started(deviceName: "Living Room", receiver: receiver))
    await rig.h.engine.flush()
    #expect(rig.h.engine.current?.id == "legends-s1-e01")
    #expect(rig.h.engine.position == 500)
    #expect(try await rig.h.listens(a, "legends-s1-e01") == 0)
  }

  @Test func resumeFindsTheStoryFromItsURLWhenTheItemCarriesNoEpisodeId() async throws {
    let rig = try await Rig()
    await castThenSuspend(rig)
    // A queue loaded by an older build: no customData, but the URL names the story.
    let oldKey = ContentEndpoint(cdnBase: audioCDN.cdnBase, audioKey: "old")
    let receiver = ReceiverMedia(
      url: oldKey.url(for: "legends/s1/e02.m4a"), status: .playing(70), item: rig.own(nil, 2))
    await rig.send(.started(deviceName: "Living Room", receiver: receiver))
    await rig.h.engine.flush()
    #expect(rig.h.engine.current?.id == "legends-s1-e02")
    #expect(rig.h.engine.position == 70)
    #expect(try await rig.h.listens(a, "legends-s1-e01") == 1)
  }

  func item2(_ id: String?, _ itemId: Int) -> RemoteItem {
    RemoteItem(episodeId: id, itemId: itemId)
  }

  // MARK: Relaunch while the speaker plays

  /// The queue the last launch sent (its tag is kept with the resume marker): the only media a
  /// relaunched session adopts. Anything else on the speaker is left alone (N7).
  func relaunchedRig() async throws -> Rig {
    let marker = FakeResumeMarker()
    marker.nonce = "our-queue"
    return try await Rig(resumeMarker: marker)
  }

  func ourOld(_ id: String, _ itemId: Int) -> RemoteItem {
    RemoteItem(episodeId: id, itemId: itemId, nonce: "our-queue")
  }

  @Test func relaunchAdoptsTheStoryTheSpeakerIsPlaying() async throws {
    let rig = try await relaunchedRig()
    let receiver = ReceiverMedia(
      url: e02CDN, status: .playing(120), item: ourOld("legends-s1-e02", 2))
    await rig.send(.started(deviceName: "Kitchen", receiver: receiver, resumed: true))

    #expect(rig.model.state == .connected(deviceName: "Kitchen"))
    #expect(rig.h.engine.activePlayerKind == .remote)
    #expect(rig.h.engine.current?.id == "legends-s1-e02")
    #expect(rig.h.engine.listeners == [a])
    #expect(rig.h.engine.position == 120)
    #expect(rig.h.engine.isPlaying)
    #expect(rig.remote.loads.last?.startAt == 120)
    #expect(rig.remote.isPlaying)
    #expect(
      rig.remote.queues.last?.map(\.episodeId) == [
        "legends-s1-e02", "legends-s2-e01", "tales-s1-e01",
      ])
    #expect(try await rig.h.saved(a, "legends-s1-e02") == 120)  // the place is saved on adopt
    #expect(try await rig.h.listens(a, "legends-s1-e01") == 0)
    #expect(rig.h.player.loads.isEmpty)
    #expect(rig.deactivations == 1)
  }

  @Test func relaunchAdoptsAPausedSpeakerPaused() async throws {
    let rig = try await relaunchedRig()
    let receiver = ReceiverMedia(
      url: e01CDN, status: .paused(75), item: ourOld("legends-s1-e01", 1))
    await rig.send(.started(deviceName: "Kitchen", receiver: receiver, resumed: true))
    #expect(rig.h.engine.current?.id == "legends-s1-e01")
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.remote.loads.count == 1)
    #expect(rig.remote.playCount == 0)
    #expect(try await rig.h.saved(a, "legends-s1-e01") == 75)
  }

  @Test func aSpeakerStatusThatArrivesAfterTheSessionIsAdoptedToo() async throws {
    let rig = try await relaunchedRig()
    await rig.send(.receiverReported(ReceiverMedia(url: e02CDN, status: .playing(9))))
    #expect(rig.h.engine.current == nil)  // no session yet: not ours to act on

    await rig.send(.started(deviceName: "Kitchen", resumed: true))  // no status there yet
    #expect(rig.h.engine.current == nil)
    let media = ReceiverMedia(url: e02CDN, status: .playing(90), item: ourOld("legends-s1-e02", 2))
    await rig.send(.receiverReported(media))
    #expect(rig.h.engine.current?.id == "legends-s1-e02")
    #expect(rig.h.engine.position == 90)
    #expect(rig.remote.loads.last?.startAt == 90)

    // A second report (or one while a story is loaded) changes nothing.
    await rig.send(
      .receiverReported(
        ReceiverMedia(url: e01CDN, status: .playing(5), item: item("legends-s1-e01", 1))))
    #expect(rig.h.engine.current?.id == "legends-s1-e02")
    #expect(rig.remote.loads.count == 1)
  }

  @Test func relaunchWithNobodySelectedAdoptsNothing() async throws {
    let rig = try await relaunchedRig()
    rig.listeners = []
    let receiver = ReceiverMedia(
      url: e02CDN, status: .playing(120), item: ourOld("legends-s1-e02", 2))
    await rig.send(.started(deviceName: "Kitchen", receiver: receiver, resumed: true))
    #expect(rig.h.engine.current == nil)
    #expect(rig.remote.loads.isEmpty)
    #expect(rig.h.engine.activePlayerKind == .remote)
  }

  /// N7: after a relaunch the speaker plays a story of the catalog that is not our queue's (its
  /// tag is not the one kept, or it carries none): it is another sender's. Nothing is adopted and
  /// nothing is loaded over it.
  @Test(arguments: [nil, "another-senders-queue"])
  func relaunchWithAnotherSendersCatalogStoryLeavesTheSpeakerAlone(tag: String?) async throws {
    let rig = try await relaunchedRig()
    let receiver = ReceiverMedia(
      url: e02CDN, status: .playing(120),
      item: RemoteItem(episodeId: "legends-s1-e02", itemId: 2, nonce: tag))
    await rig.send(.started(deviceName: "Kitchen", receiver: receiver, resumed: true))
    #expect(rig.h.engine.current == nil)
    #expect(rig.remote.loads.isEmpty, "nothing is loaded over another sender's media")
    #expect(rig.remote.pauseCount == 0)
    #expect(rig.endSessionCalls == 0)
    #expect(!rig.receiverStopped)
  }

  @Test func relaunchWithMediaThatIsNotOursOrNotPlayingAdoptsNothing() async throws {
    let rig = try await Rig()
    let foreign = ReceiverMedia(
      url: URL(string: "https://elsewhere.example.com/x.m4a")!, status: .playing(5))
    await rig.send(.started(deviceName: "Kitchen", receiver: foreign, resumed: true))
    #expect(rig.h.engine.current == nil)
    let ended = ReceiverMedia(url: e02CDN, status: .ended, item: item("legends-s1-e02", 2))
    await rig.send(.started(deviceName: "Kitchen", receiver: ended, resumed: true))
    #expect(rig.h.engine.current == nil)
    #expect(rig.remote.loads.isEmpty)
  }

  // MARK: The session ends while an advance is pending

  @Test func sessionEndWithAnAdvancePendingSettlesOnTheNextStoryPausedHere() async throws {
    let rig = try await Rig()
    try await rig.h.seed(a, "legends-s1-e02", 300)
    await rig.playLocally(at: 300)
    await rig.send(.started(deviceName: "Living Room"))
    await rig.report(.playing(100), item: item("legends-s1-e01", 1))

    // The story ends on the speaker, and the session ends before the engine acts on it.
    rig.remote.report(.ended, item: item("legends-s1-e01", 1))
    rig.model.send(.ending)
    await rig.send(.ended)

    #expect(rig.remote.loads.count == 1)  // the next story was not loaded on the speaker
    #expect(rig.model.state == .idle)
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(rig.h.engine.current?.id == "legends-s1-e02")
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.h.engine.isLoaded)
    #expect(rig.h.player.loads.last == .init(url: e02CDN, startAt: 0))
    #expect(!rig.h.player.isPlaying)
    #expect(try await rig.h.listens(a, "legends-s1-e01") == 1)
    #expect(try await rig.h.saved(a, "legends-s1-e02") == 0)
    #expect(rig.savePoints == 1)
  }

  @Test func sessionEndRightAfterTheSpeakerReportedTheNextItemSettlesOnIt() async throws {
    let rig = try await Rig()
    await rig.playLocally(at: 300)
    await rig.send(.started(deviceName: "Living Room"))
    await rig.report(.playing(880), item: item("legends-s1-e01", 1))

    rig.remote.report(.playing(7), item: item("legends-s1-e02", 2))  // not yet handled
    await rig.send(.ended)

    #expect(rig.h.engine.current?.id == "legends-s1-e02")
    #expect(rig.h.player.loads.last == .init(url: e02CDN, startAt: 7))
    #expect(!rig.h.engine.isPlaying)
    #expect(try await rig.h.saved(a, "legends-s1-e02") == 7)
    #expect(try await rig.h.listens(a, "legends-s1-e01") == 1)
    #expect(rig.remote.loads.count == 1)
  }

  @Test func sessionEndWithoutEndingFirstStillNeverResumesTheNextStoryHere() async throws {
    let rig = try await Rig()
    await rig.playLocally(at: 300)
    await rig.send(.started(deviceName: "Living Room"))
    await rig.report(.playing(100))
    rig.remote.report(.ended)  // the engine's advance would load the next story on the speaker
    await rig.send(.ended)
    #expect(rig.h.engine.current?.id == "legends-s1-e02")
    #expect(!rig.h.engine.isPlaying)
    #expect(!rig.h.player.isPlaying)
    #expect(try await rig.h.listens(a, "legends-s1-e01") == 1)
  }

  @Test func theSpeakersLateStatusesAfterTheSessionEndedChangeNothing() async throws {
    let rig = try await Rig()
    await rig.playLocally(at: 300)
    await rig.send(.started(deviceName: "Living Room"))
    await rig.report(.playing(400), item: item("legends-s1-e01", 1))
    await rig.send(.ended)
    rig.remote.report(.playing(0), item: item("legends-s1-e02", 2))
    rig.remote.report(.ended)
    await rig.h.engine.flush()
    #expect(rig.h.engine.current?.id == "legends-s1-e01")
    #expect(rig.h.engine.position == 400)
    #expect(try await rig.h.listens(a, "legends-s1-e01") == 0)
  }

  @Test func keyChangeReloadsTheWholeQueueUnderTheNewKey() async throws {
    let rig = try await Rig()
    await rig.playLocally(at: 300)
    await rig.send(.started(deviceName: "Living Room"))
    await rig.report(.playing(1), item: item("legends-s1-e01", 1))
    await rig.report(.playing(0), item: item("legends-s1-e02", 2))
    await rig.report(.playing(60), item: item("legends-s1-e02", 2))
    let rotated = ContentEndpoint(cdnBase: audioCDN.cdnBase, audioKey: "k2")
    rig.provider.set(rotated)
    await rig.send(.audioKeyChanged)
    let queue = try #require(rig.remote.queues.last)
    #expect(queue.map(\.episodeId) == ["legends-s1-e02", "legends-s2-e01", "tales-s1-e01"])
    #expect(queue.allSatisfy { $0.url.query == "k=k2" })
    #expect(rig.remote.loads.last?.startAt == 60)
  }

  // MARK: Fresh sessions, resumed sessions

  @Test func aSessionTheUserJustStartedNeverAdoptsWhatTheSpeakerHas() async throws {
    let rig = try await Rig()
    let media = ReceiverMedia(
      url: e02CDN, status: .playing(120), item: item("legends-s1-e02", 2))
    await rig.send(.started(deviceName: "Kitchen", receiver: media))  // not resumed
    #expect(rig.h.engine.current == nil)
    #expect(rig.remote.loads.isEmpty)
    await rig.send(.receiverReported(media))
    #expect(rig.h.engine.current == nil)
    #expect(rig.remote.loads.isEmpty)
  }

  @Test func resumingWithNoStatusYetWaitsThenAdoptsTheLaterItemWithoutReloading() async throws {
    let rig = try await Rig()
    await castThenSuspend(rig)
    await rig.send(.started(deviceName: "Living Room", resumed: true))
    #expect(rig.remote.loads.count == 1)  // nothing reloaded at the stale place

    let media = ReceiverMedia(url: e02CDN, status: .playing(30), item: rig.own("legends-s1-e02", 2))
    await rig.send(.receiverReported(media))
    await rig.h.engine.flush()
    #expect(rig.h.engine.current?.id == "legends-s1-e02")
    #expect(rig.h.engine.position == 30)
    #expect(try await rig.h.listens(a, "legends-s1-e01") == 1)
    #expect(rig.remote.loads.count == 1)
    #expect(rig.remote.adoptions.count == 1)

    // The wait running out afterwards does nothing.
    await rig.send(.receiverWaitElapsed)
    #expect(rig.remote.loads.count == 1)
  }

  @Test func theWaitForAResumedReceiverEndsOnItsOwn() async throws {
    let rig = try await Rig(receiverWait: .milliseconds(20))
    await castThenSuspend(rig)
    await rig.send(.started(deviceName: "Living Room", resumed: true))
    #expect(rig.remote.loads.count == 1)
    for _ in 0..<300 where rig.h.engine.activePlayerKind == .remote {
      try? await Task.sleep(for: .milliseconds(10))
    }
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(rig.remote.loads.count == 1)
    #expect(rig.endSessionCalls == 0)
    #expect(!rig.receiverStopped)
  }

  @Test func theKeyChangeReloadsAnEndOfStoryPauseIntoTheQueue() async throws {
    let rig = try await Rig()
    await rig.playLocally(at: 300)
    await rig.send(.started(deviceName: "Living Room"))
    rig.h.engine.sleepTimer.set(.endOfStory)
    rig.provider.set(ContentEndpoint(cdnBase: audioCDN.cdnBase, audioKey: "k2"))
    await rig.send(.audioKeyChanged)
    let queue = try #require(rig.remote.queues.last)
    #expect(queue.map(\.autoplay).dropFirst().first == false)
    #expect(
      queue.map(\.episodeId) == [
        "legends-s1-e01", "legends-s1-e02", "legends-s2-e01", "tales-s1-e01",
      ])
  }

  @Test func resumeWithAnotherSendersQueueOfTheSameStoriesIsLeftAlone() async throws {
    let rig = try await Rig()
    await castThenSuspend(rig)  // e01 on the speaker, last heard at 410
    // A sibling cast the same collection to the same speaker meanwhile: later items, not our
    // nonce.
    let theirs = RemoteItem(episodeId: "legends-s2-e01", itemId: 9, nonce: "someone else's")
    let receiver = ReceiverMedia(url: s2e01CDN, status: .playing(30), item: theirs)
    await rig.send(.started(deviceName: "Living Room", receiver: receiver, resumed: true))
    await rig.h.engine.flush()
    #expect(rig.remote.adoptions.isEmpty)
    #expect(try await rig.h.listens(a, "legends-s1-e01") == 0)
    #expect(try await rig.h.listens(a, "legends-s1-e02") == 0)
    #expect(rig.h.engine.current?.id == "legends-s1-e01")
    // Theirs is left alone: nothing loaded over it, not paused, our story is here, paused.
    #expect(rig.remote.loads.count == 1)
    #expect(rig.h.engine.activePlayerKind == .local)
    #expect(!rig.h.engine.isPlaying)
    #expect(rig.endSessionCalls == 0)
    #expect(!rig.receiverStopped)
  }

  @Test func aResumeWaitingForTheReceiverGetsAFinishedQueueAsItsFirstStatus() async throws {
    let rig = try await Rig()
    await castThenSuspend(rig)
    await rig.send(.started(deviceName: "Living Room", resumed: true))
    #expect(rig.remote.loads.count == 1)
    // The speaker played through the whole queue meanwhile: its first status is FINISHED on the
    // last item.
    let media = ReceiverMedia(
      url: t01CDN, status: .ended, item: rig.own("tales-s1-e01", 4))
    await rig.send(.receiverReported(media))
    await rig.h.engine.flush()
    for story in ["legends-s1-e01", "legends-s1-e02", "legends-s2-e01", "tales-s1-e01"] {
      #expect(try await rig.h.listens(a, story) == 1)
    }
    #expect(rig.remote.loads.count == 1)  // no stale reload
    #expect(!rig.h.engine.isLoaded)
  }

  @Test func aResumeWaitingForTheReceiverAlsoGetsAFailedStatus() async throws {
    let rig = try await Rig()
    await castThenSuspend(rig)
    await rig.send(.started(deviceName: "Living Room", resumed: true))
    let media = ReceiverMedia(
      url: e01CDN, status: .failed("no"), item: rig.own("legends-s1-e01", 1))
    await rig.send(.receiverReported(media))
    await rig.h.engine.flush()
    #expect(rig.h.engine.lastError == PlaybackEngine.castPlayFailedMessage)
    #expect(rig.remote.loads.count == 1)
  }

  @Test func relaunchAdoptionStillIgnoresAFinishedOrBufferingStatus() async throws {
    let rig = try await relaunchedRig()
    await rig.send(.started(deviceName: "Kitchen", resumed: true))
    let buffering = ReceiverMedia(
      url: e02CDN, status: .buffering, item: ourOld("legends-s1-e02", 2))
    await rig.send(.receiverReported(buffering))
    #expect(rig.h.engine.current == nil)
    let playing = ReceiverMedia(
      url: e02CDN, status: .playing(40), item: ourOld("legends-s1-e02", 2))
    await rig.send(.receiverReported(playing))
    #expect(rig.h.engine.current?.id == "legends-s1-e02")
  }

  @Test func lockAtHalfOfTheFirstStoryAndUnlockTwoStoriesLaterCreditsBoth() async throws {
    let rig = try await Rig()
    await rig.playLocally(at: 300)
    await rig.send(.started(deviceName: "Living Room"))
    await rig.report(.playing(450), item: item("legends-s1-e01", 1))  // 50% of the first
    await rig.send(.suspended)
    // The snapshot taken as the session resumes is from before the lock: the speaker was on the
    // second story. What the receiver says when asked shows it is on the third.
    let cached = ReceiverMedia(
      url: e02CDN, status: .playing(20), item: rig.own("legends-s1-e02", 2))
    rig.remote.cache(.playing(0), item: rig.own("legends-s2-e01", 3))
    await rig.send(
      .started(deviceName: "Living Room", receiver: cached, resumed: true), clientHoldsIt: false)
    for _ in 0..<10 { await Task.yield() }
    await rig.h.engine.flush()
    #expect(try await rig.h.listens(a, "legends-s1-e01") == 1)
    #expect(try await rig.h.listens(a, "legends-s1-e02") == 1)
    #expect(try await rig.h.listens(a, "legends-s2-e01") == 0)
    #expect(rig.h.engine.current?.id == "legends-s2-e01")
  }
}
