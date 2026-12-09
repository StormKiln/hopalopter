import Foundation
import MWPCore
import Testing

@testable import MWPKit

/// An endpoint that can go away (the phone loses the internet mid-cast).
final class SwitchableProvider: ContentEndpointProvider, @unchecked Sendable {
  private let lock = NSLock()
  private var endpoint: ContentEndpoint?
  init(_ endpoint: ContentEndpoint?) { self.endpoint = endpoint }
  func set(_ e: ContentEndpoint?) { lock.withLock { endpoint = e } }
  func current() async -> ContentEndpoint? { lock.withLock { endpoint } }
}

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct PlaybackHandoverTests {
  let e01CDN = audioCDN.url(for: "legends/s1/e01.m4a")
  let e02CDN = audioCDN.url(for: "legends/s1/e02.m4a")

  func listenOps(_ h: Harness) async throws -> Int {
    try await h.outbox.pending(limit: .max).filter {
      if case .listen = $0.op { true } else { false }
    }.count
  }

  /// Emits on `player` and waits for the engine to handle it.
  func send(_ player: FakeAudioPlayer, _ events: AudioPlayerEvent...) async {
    for e in events { player.emit(e) }
    await player.drain()
  }

  @Test func handoverMidStoryCarriesPositionAndKeepsPlaying() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(300))
    let remote = FakeAudioPlayer()
    let switched = await h.engine.switchPlayer(to: remote, kind: .remote)

    #expect(switched)
    #expect(h.engine.activePlayerKind == .remote)
    #expect(h.engine.player === remote)
    #expect(!h.player.isPlaying)
    #expect(remote.loads == [.init(url: e01CDN, startAt: 300)])
    #expect(remote.isPlaying)
    #expect(h.engine.isPlaying)
    #expect(h.engine.position == 300)
    #expect(h.engine.current?.id == "legends-s1-e01")
    #expect(try await h.saved(a, "legends-s1-e01") == 300)
    #expect(h.player.loads.count == 1)
  }

  @Test func handoverKeepsOneRecorderSoFinishedIsCalledOnce() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(855))  // 95%: a is credited by this play-through's recorder
    #expect(try await h.listens(a, "legends-s1-e01") == 1)
    let remote = FakeAudioPlayer()
    await h.engine.switchPlayer(to: remote, kind: .remote)
    await send(remote, .time(880), .ended)
    // A fresh recorder would credit again on finished(); the same one does not.
    #expect(try await h.listens(a, "legends-s1-e01") == 1)
    #expect(try await listenOps(h) == 1)
    #expect(try await h.saved(a, "legends-s1-e01") == 0)
  }

  @Test func handoverBeforeNinetyPercentCreditsOnceAtTheEnd() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a, b], reason: .userSelected)
    await h.send(.time(100))
    let remote = FakeAudioPlayer()
    await h.engine.switchPlayer(to: remote, kind: .remote)
    #expect(try await listenOps(h) == 0)
    await send(remote, .time(860), .ended)
    #expect(try await h.listens(a, "legends-s1-e01") == 1)
    #expect(try await h.listens(b, "legends-s1-e01") == 1)
    #expect(try await listenOps(h) == 2)
  }

  @Test func oldPlayersLateEventsAreIgnored() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(300))
    let remote = FakeAudioPlayer()
    await h.engine.switchPlayer(to: remote, kind: .remote)
    await h.send(.time(10), .ended, .failed("late"))
    #expect(h.engine.position == 300)
    #expect(h.engine.current?.id == "legends-s1-e01")
    #expect(h.engine.isPlaying)
    #expect(h.engine.lastError == nil)
    #expect(try await h.listens(a, "legends-s1-e01") == 0)
    #expect(remote.loads.count == 1)
    await send(remote, .time(320))
    #expect(h.engine.position == 320)
    #expect(try await h.saved(a, "legends-s1-e01") == 320)
  }

  @Test func autoAdvanceOnNewPlayerStartsNextAtZeroThere() async throws {
    let h = try await Harness()
    try await h.seed(a, "legends-s1-e02", 300)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    let remote = FakeAudioPlayer()
    await h.engine.switchPlayer(to: remote, kind: .remote)
    await send(remote, .time(500), .ended)
    #expect(h.engine.current?.id == "legends-s1-e02")
    #expect(remote.loads.last == .init(url: e02CDN, startAt: 0))
    #expect(remote.isPlaying)
    #expect(h.player.loads.count == 1)
    #expect(try await h.saved(a, "legends-s1-e02") == 0)
    #expect(try await h.listens(a, "legends-s1-e01") == 1)
  }

  @Test func handoverWhilePausedStaysPaused() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(200))
    await h.engine.pause()
    let remote = FakeAudioPlayer()
    await h.engine.switchPlayer(to: remote, kind: .remote)
    #expect(remote.loads == [.init(url: e01CDN, startAt: 200)])
    #expect(remote.playCount == 0)
    #expect(!h.engine.isPlaying)
    #expect(h.engine.isLoaded)
    await h.engine.resume()
    #expect(remote.playCount == 1)
    #expect(h.engine.isPlaying)
    #expect(remote.loads.count == 1)
    #expect(h.player.playCount == 1)
  }

  @Test func handoverDuringPendingStartIsSerialized() async throws {
    let gate = Gate()
    let h = try await Harness(files: FakeFiles(gates: ["legends-s1-e02": gate]))
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    let advance = Task { await h.engine.next() }
    await gate.arrived()
    let remote = FakeAudioPlayer()
    let handover = Task { await h.engine.switchPlayer(to: remote, kind: .remote) }
    await settle()
    #expect(remote.loads.isEmpty)
    await gate.release()
    await advance.value
    await handover.value
    #expect(h.player.loads.map(\.url) == [e01CDN, e02CDN])
    #expect(!h.player.isPlaying)
    #expect(remote.loads == [.init(url: e02CDN, startAt: 0)])
    #expect(remote.isPlaying)
    #expect(h.engine.current?.id == "legends-s1-e02")
    #expect(h.engine.activePlayerKind == .remote)
  }

  @Test func switchingWhenNothingLoadedJustSwaps() async throws {
    let h = try await Harness()
    let remote = FakeAudioPlayer()
    let switched = await h.engine.switchPlayer(to: remote, kind: .remote)
    #expect(switched)
    #expect(h.engine.activePlayerKind == .remote)
    #expect(remote.loads.isEmpty)
    #expect(remote.playCount == 0)
    #expect(!h.engine.isPlaying)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    #expect(remote.loads == [.init(url: e01CDN, startAt: 0)])
    #expect(h.player.loads.isEmpty)
  }

  @Test func remoteNeverPlaysALocalFile() async throws {
    let local = URL(fileURLWithPath: "/tmp/e01.m4a")
    let h = try await Harness(files: FakeFiles(files: ["legends-s1-e01": local]))
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    #expect(h.player.loads.last?.url == local)
    await h.send(.time(120))
    let remote = FakeAudioPlayer()
    await h.engine.switchPlayer(to: remote, kind: .remote)
    #expect(remote.loads == [.init(url: e01CDN, startAt: 120)])
    // Choosing a story while casting also streams from the CDN.
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .startOver)
    #expect(remote.loads.last == .init(url: e01CDN, startAt: 0))
  }

  @Test func switchingBackToLocalPrefersTheDownloadedFile() async throws {
    let local = URL(fileURLWithPath: "/tmp/e01.m4a")
    let h = try await Harness(files: FakeFiles(files: ["legends-s1-e01": local]))
    let remote = FakeAudioPlayer()
    await h.engine.switchPlayer(to: remote, kind: .remote)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await send(remote, .time(400))
    await h.engine.pause()
    await h.engine.switchPlayer(to: h.player, kind: .local)
    #expect(h.engine.activePlayerKind == .local)
    #expect(h.player.loads == [.init(url: local, startAt: 400)])
    #expect(!h.player.isPlaying)
    #expect(!h.engine.isPlaying)
  }

  @Test func switchToRemoteWithoutEndpointKeepsTheLocalPlayer() async throws {
    let local = URL(fileURLWithPath: "/tmp/e01.m4a")
    let h = try await Harness(
      contentEndpoint: nil, files: FakeFiles(files: ["legends-s1-e01": local]))
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(50))
    let remote = FakeAudioPlayer()
    let switched = await h.engine.switchPlayer(to: remote, kind: .remote)
    #expect(!switched)
    #expect(h.engine.lastError == "Casting needs the internet.")
    #expect(h.engine.activePlayerKind == .local)
    #expect(h.engine.player === h.player)
    #expect(remote.loads.isEmpty)
    #expect(h.player.isPlaying)
    #expect(h.player.pauseCount == 0)
    #expect(h.engine.isPlaying)
    await h.send(.time(60))
    #expect(h.engine.position == 60)
  }

  @Test func switchBackToLocalWithNothingToPlaySavesThePlace() async throws {
    let provider = SwitchableProvider(audioCDN)
    let h = try await Harness(endpointProvider: provider)
    let remote = FakeAudioPlayer()
    await h.engine.switchPlayer(to: remote, kind: .remote)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await send(remote, .time(250))
    provider.set(nil)  // the internet went with the Cast session
    let switched = await h.engine.switchPlayer(to: h.player, kind: .local)
    #expect(!switched)
    #expect(h.engine.activePlayerKind == .local)
    #expect(h.engine.player === h.player)
    #expect(!remote.isPlaying)
    #expect(!h.engine.isPlaying)
    #expect(!h.engine.isLoaded)
    #expect(h.engine.current?.id == "legends-s1-e01")
    #expect(h.engine.position == 250)
    #expect(h.engine.lastError == "This story isn't downloaded yet.")
    #expect(try await h.saved(a, "legends-s1-e01") == 250)
    await send(remote, .time(260), .ended)
    #expect(try await h.listens(a, "legends-s1-e01") == 0)
    // Once back online, Play resumes locally from the saved place.
    provider.set(audioCDN)
    await h.engine.resume()
    #expect(h.player.loads == [.init(url: e01CDN, startAt: 250)])
    #expect(h.engine.isPlaying)
  }

  @Test func newPlayerLoadFailureSavesThePlaceAndReportsIt() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.time(150))
    let remote = FakeAudioPlayer()
    remote.loadError = URLError(.cannotConnectToHost)
    let switched = await h.engine.switchPlayer(to: remote, kind: .remote)
    #expect(!switched)
    #expect(h.engine.lastError == "Couldn't play on the speaker.")
    #expect(!h.engine.isPlaying)
    #expect(!h.engine.isLoaded)
    #expect(!h.player.isPlaying)
    #expect(try await h.saved(a, "legends-s1-e01") == 150)
  }

  @Test func localLoadFailureUsesTheGenericMessage() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    let other = FakeAudioPlayer()
    other.loadError = URLError(.cannotConnectToHost)
    let switched = await h.engine.switchPlayer(to: other, kind: .local)
    #expect(!switched)
    #expect(h.engine.lastError == "Couldn't start this story.")
  }

  @Test func successfulHandoverClearsAnEarlierError() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.engine.play(episodeId: "no-such-story", listeners: [a], reason: .userSelected)
    #expect(h.engine.lastError == "This story isn't available.")
    let remote = FakeAudioPlayer()
    let switched = await h.engine.switchPlayer(to: remote, kind: .remote)
    #expect(switched)
    #expect(h.engine.lastError == nil)
  }

  @Test func handoverPassesTitleSubtitleAndKeyedArtwork() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    #expect(h.player.metadatas.count == 1)
    let remote = FakeAudioPlayer()
    await h.engine.switchPlayer(to: remote, kind: .remote)
    let meta = try #require(remote.metadatas.last ?? nil)
    #expect(meta.title == "The Pumpkin of Magic Woods (Part I)")
    #expect(meta.subtitle == "Legends of Magic Woods, season 1")
    #expect(meta.artworkURL == audioCDN.url(for: "art/legends.jpg"))
    #expect(meta.episodeId == "legends-s1-e01")
    #expect(remote.metadatas.count == 1)
    // An episode's own artwork wins over its collection's.
    await h.engine.next()
    #expect(remote.metadatas.last??.artworkURL == audioCDN.url(for: "art/e02.jpg"))
  }

  @Test func playbackFailureWhileCastingUsesTheSpeakerMessage() async throws {
    let h = try await Harness()
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    let remote = FakeAudioPlayer()
    await h.engine.switchPlayer(to: remote, kind: .remote)
    await send(remote, .failed("boom"))
    #expect(h.engine.lastError == "Couldn't play on the speaker.")
    await h.engine.switchPlayer(to: h.player, kind: .local)
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    await h.send(.failed("boom"))
    #expect(h.engine.lastError == "This story stopped playing.")
  }

  @Test func metadataFallsBackToSeasonArtworkAndOmitsMissingParts() {
    func ep(_ id: String, season: String) -> Episode {
      Episode(
        id: id, seasonId: season, number: 1, title: "Title", durationSec: 10, audioPath: "x.m4a",
        format: .m4a, sizeBytes: 1, sha256: "s", order: 1)
    }
    let catalog = Catalog(
      version: 1,
      collections: [StoryCollection(id: "c", title: "Coll", order: 1)],
      seasons: [
        Season(
          id: "s2", collectionId: "c", number: 2, title: "S2", artwork: "art/s2.jpg", order: 1,
          sizeBytes: 1),
        Season(id: "orphan", collectionId: "gone", number: 3, title: "S3", order: 2, sizeBytes: 1),
      ],
      episodes: [ep("e1", season: "s2"), ep("e2", season: "orphan"), ep("e3", season: "none")])
    let index = CatalogIndex(catalog)
    let m1 = PlaybackEngine.itemMetadata(
      for: ep("e1", season: "s2"), index: index, endpoint: audioCDN)
    #expect(m1.subtitle == "Coll, season 2")
    #expect(m1.artworkURL == audioCDN.url(for: "art/s2.jpg"))
    let m2 = PlaybackEngine.itemMetadata(
      for: ep("e2", season: "orphan"), index: index, endpoint: nil)
    #expect(m2.subtitle == "Season 3")
    #expect(m2.artworkURL == nil)
    let m3 = PlaybackEngine.itemMetadata(
      for: ep("e3", season: "none"), index: index, endpoint: audioCDN)
    #expect(m3.subtitle == "")
    #expect(m3.title == "Title")
  }

  @Test func rateCarriesOverToTheNewPlayer() async throws {
    let h = try await Harness()
    #expect(h.engine.setRate(1.25))
    await h.engine.play(episodeId: "legends-s1-e01", listeners: [a], reason: .userSelected)
    let remote = FakeAudioPlayer()
    await h.engine.switchPlayer(to: remote, kind: .remote)
    #expect(remote.rate == 1.25)
    #expect(h.engine.rate == 1.25)
    #expect(h.engine.setRate(1.5))
    #expect(remote.rate == 1.5)
    #expect(h.player.rate == 1.25)
  }
}
