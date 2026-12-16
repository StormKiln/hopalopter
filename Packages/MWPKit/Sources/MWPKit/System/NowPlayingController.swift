import Foundation
import MWPCore
import MediaPlayer
import Observation
import os

#if canImport(UIKit)
  import UIKit
  public typealias PlatformImage = UIImage
#elseif canImport(AppKit)
  import AppKit
  public typealias PlatformImage = NSImage
#endif

/// Seam over `MPNowPlayingInfoCenter`.
@MainActor public protocol NowPlayingSink: AnyObject {
  var nowPlayingInfo: [String: Any]? { get set }
}

extension MPNowPlayingInfoCenter: NowPlayingSink {}

public enum RemoteCommandKind: Sendable, Equatable, CaseIterable {
  case play, pause, togglePlayPause, nextTrack, previousTrack
  case skipForward, skipBackward, changePlaybackPosition, changePlaybackRate
}

/// What a remote command carries, already pulled out of the (non-Sendable) system event.
public struct RemoteCommandInput: Sendable, Equatable {
  public var skipInterval: Double?
  public var position: Double?
  public var rate: Float?
  public init(skipInterval: Double? = nil, position: Double? = nil, rate: Float? = nil) {
    self.skipInterval = skipInterval
    self.position = position
    self.rate = rate
  }
}

public enum RemoteCommandResult: Sendable, Equatable { case success, commandFailed, noSuchContent }

/// Seam over `MPRemoteCommandCenter`. Registering a kind enables it with the app's settings
/// (skip interval 15 s, the offered playback rates).
@MainActor public protocol RemoteCommandRegistering {
  /// Replaces nothing: each call adds a handler. Cancel the returned handle to remove it.
  func register(
    _ kind: RemoteCommandKind,
    handler: @escaping @MainActor @Sendable (RemoteCommandInput) -> RemoteCommandResult
  ) -> NotificationSubscription

  /// Greys a control out (or back in) on the lock screen and in Control Center.
  func setEnabled(_ kind: RemoteCommandKind, _ isEnabled: Bool)
}

/// The real command center. The system may call handlers on any thread, so the target closures
/// are built in `nonisolated` code (a closure made in a main-actor method would carry main-actor
/// isolation and trap when called elsewhere) and hop to the main thread explicitly.
@MainActor public final class SystemRemoteCommands: RemoteCommandRegistering {
  private let center: MPRemoteCommandCenter

  public init(center: MPRemoteCommandCenter = .shared()) { self.center = center }

  public func register(
    _ kind: RemoteCommandKind,
    handler: @escaping @MainActor @Sendable (RemoteCommandInput) -> RemoteCommandResult
  ) -> NotificationSubscription {
    let command = self.command(kind)
    command.isEnabled = true
    let token = command.addTarget(handler: Self.makeTarget(handler))
    return NotificationSubscription { command.removeTarget(token) }
  }

  public func setEnabled(_ kind: RemoteCommandKind, _ isEnabled: Bool) {
    command(kind).isEnabled = isEnabled
  }

  private func command(_ kind: RemoteCommandKind) -> MPRemoteCommand {
    let command: MPRemoteCommand
    switch kind {
    case .play: command = center.playCommand
    case .pause: command = center.pauseCommand
    case .togglePlayPause: command = center.togglePlayPauseCommand
    case .nextTrack: command = center.nextTrackCommand
    case .previousTrack: command = center.previousTrackCommand
    case .skipForward:
      center.skipForwardCommand.preferredIntervals = [
        NSNumber(value: NowPlayingController.skipInterval)
      ]
      command = center.skipForwardCommand
    case .skipBackward:
      center.skipBackwardCommand.preferredIntervals = [
        NSNumber(value: NowPlayingController.skipInterval)
      ]
      command = center.skipBackwardCommand
    case .changePlaybackPosition: command = center.changePlaybackPositionCommand
    case .changePlaybackRate:
      center.changePlaybackRateCommand.supportedPlaybackRates = PlaybackEngine.offeredRates.map {
        NSNumber(value: $0)
      }
      command = center.changePlaybackRateCommand
    }
    return command
  }

  /// Not main-actor: the returned closure may run on any thread.
  nonisolated static func makeTarget(
    _ handler: @escaping @MainActor @Sendable (RemoteCommandInput) -> RemoteCommandResult
  ) -> @Sendable (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
    { event in
      var input = RemoteCommandInput()
      if let e = event as? MPSkipIntervalCommandEvent { input.skipInterval = e.interval }
      if let e = event as? MPChangePlaybackPositionCommandEvent { input.position = e.positionTime }
      if let e = event as? MPChangePlaybackRateCommandEvent { input.rate = e.playbackRate }
      return dispatch(input, to: handler)
    }
  }

  /// Runs `handler` on the main thread (directly when already there) and maps its result.
  nonisolated static func dispatch(
    _ input: RemoteCommandInput,
    to handler: @escaping @MainActor @Sendable (RemoteCommandInput) -> RemoteCommandResult
  ) -> MPRemoteCommandHandlerStatus {
    let result: RemoteCommandResult =
      Thread.isMainThread
      ? MainActor.assumeIsolated { handler(input) }
      : DispatchQueue.main.sync { MainActor.assumeIsolated { handler(input) } }
    switch result {
    case .success: return .success
    case .commandFailed: return .commandFailed
    case .noSuchContent: return .noSuchContent
    }
  }
}

/// Lock screen, Control Center and headphone controls: publishes what's playing and routes
/// the remote commands to the engine.
///
/// `refresh()` is cheap and idempotent: call it whenever engine state changes (`startObserving`
/// does that). It republishes on a story, play/pause or rate change, on a seek (or the place
/// drifting `seekTolerance` from the system's extrapolation), and otherwise only every
/// `driftInterval` seconds, since the system extrapolates the elapsed time itself. Each publish is
/// a message to the system's media server, so a playing story publishes about once a minute, not
/// every few seconds (battery, #116).
@MainActor public final class NowPlayingController {
  public static let skipInterval: Double = 15
  public static let driftInterval: TimeInterval = 60
  /// A position this far from where the system's extrapolation would be counts as a seek.
  static let seekTolerance: Double = 1.5

  private let engine: PlaybackEngine
  private let catalog: CatalogStore
  private let sink: any NowPlayingSink
  private let commands: any RemoteCommandRegistering
  private let artist: String
  private let artworkImage: @MainActor (Episode) async -> PlatformImage?
  private let now: @MainActor () -> TimeInterval
  private let activateSession: @MainActor () async -> Void
  private let log = Logger(subsystem: "MWPKit", category: "now-playing")

  private struct Published {
    var episodeId: String
    var isPlaying: Bool
    var rate: Float
    var position: Double
    var at: TimeInterval
  }
  private var published: Published?
  /// What the Cast diagnostics (`CastDiag`) add to a remote command's line: the app state, the
  /// SDK's connection state, whether the remote media client is connected. Set by the app.
  public var diagContext: @MainActor () -> [(String, String)] = { [] }
  /// The remote command being handled (so `perform` can name it in its line).
  private var activeCommand = "none"
  private var artwork: (episodeId: String, value: MPMediaItemArtwork)?
  private var artworkTask: Task<Void, Never>?
  private var isObserving = false
  private var registrations: [NotificationSubscription] = []
  /// Last enabled state sent for Next / Previous / speed.
  private var commandAvailability: (next: Bool, previous: Bool, rate: Bool)?

  public init(
    engine: PlaybackEngine, catalog: CatalogStore, sink: any NowPlayingSink,
    commands: any RemoteCommandRegistering, artist: String = Brand.displayName,
    artworkImage: @escaping @MainActor (Episode) async -> PlatformImage? = { _ in nil },
    now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
    activateSession: @escaping @MainActor () async -> Void = {}
  ) {
    self.engine = engine
    self.catalog = catalog
    self.sink = sink
    self.commands = commands
    self.artist = artist
    self.artworkImage = artworkImage
    self.now = now
    self.activateSession = activateSession
  }

  // MARK: - Remote commands

  /// Registers the lock-screen / headphone commands. Safe to call again (does nothing while
  /// registered). Handlers don't keep the controller alive.
  public func registerRemoteCommands() {
    guard registrations.isEmpty else { return }
    func on(
      _ kind: RemoteCommandKind,
      _ body: @escaping @MainActor (NowPlayingController, RemoteCommandInput) -> RemoteCommandResult
    ) {
      registrations.append(
        commands.register(kind) { [weak self] input in
          guard let self else { return .commandFailed }
          let name = String(describing: kind)
          let received = ContinuousClock.now
          CastDiag.noteRemoteCommandReceived()
          CastDiag.note(
            "remote command",
            [("command", name)] + diagContext()
              + [("casting", CastDiag.flag(engine.activePlayerKind == .remote))])
          activeCommand = name
          let result = body(self, input)
          activeCommand = "none"
          // `accepted`: handed to the engine; `failed` / `dropped`: refused at once.
          let outcome =
            switch result {
            case .success: "accepted"
            case .commandFailed: "failed"
            case .noSuchContent: "dropped"
            }
          CastDiag.note(
            "remote command result",
            [
              ("command", name), ("outcome", outcome),
              ("ms", CastDiag.milliseconds(ContinuousClock.now - received)),
            ])
          return result
        })
    }
    on(.play) { c, _ in
      c.perform(c.engine.current != nil) { [activate = c.activateSession] in
        await activate()
        await $0.resume()
      }
    }
    on(.pause) { c, _ in c.perform(c.engine.isLoaded) { await $0.pause() } }
    on(.togglePlayPause) { c, _ in
      c.perform(c.engine.current != nil) { [activate = c.activateSession] in
        // Only a toggle that starts playback needs the audio session.
        if !$0.isPlaying { await activate() }
        await $0.togglePlayPause()
      }
    }
    on(.nextTrack) { c, _ in
      c.perform(c.engine.hasNext, otherwise: .noSuchContent) { await $0.next() }
    }
    on(.previousTrack) { c, _ in c.perform(c.engine.current != nil) { await $0.previous() } }
    on(.skipForward) { c, input in
      let s = input.skipInterval ?? Self.skipInterval
      return c.perform(c.engine.isLoaded) { await $0.skip(by: s) }
    }
    on(.skipBackward) { c, input in
      let s = input.skipInterval ?? Self.skipInterval
      return c.perform(c.engine.isLoaded) { await $0.skip(by: -s) }
    }
    on(.changePlaybackPosition) { c, input in
      guard let p = input.position else { return .commandFailed }
      return c.perform(c.engine.isLoaded) { await $0.seek(to: p) }
    }
    on(.changePlaybackRate) { c, input in
      guard c.engine.current != nil, c.engine.activePlayerKind == .local, let r = input.rate,
        c.engine.setRate(r)
      else {
        return .commandFailed
      }
      c.refresh()
      return .success
    }
  }

  /// Removes the remote command handlers. Call before dropping the controller if the command
  /// center should stop offering the controls (a deallocated controller's handlers just fail).
  public func unregisterRemoteCommands() {
    for registration in registrations { registration.cancel() }
    registrations = []
    commandAvailability = nil
  }

  /// After the system's media services were reset: registers the remote commands again and
  /// publishes the current info even if nothing changed.
  public func republish() {
    unregisterRemoteCommands()
    registerRemoteCommands()
    published = nil
    refresh()
  }

  /// Next is offered only when there is a next story; Previous whenever a story is loaded;
  /// speed only while the story plays on this device (a Cast speaker plays at 1x).
  private func updateCommandAvailability() {
    guard !registrations.isEmpty else { return }
    let next = engine.hasNext
    let previous = engine.current != nil
    let rate = engine.activePlayerKind == .local
    if let last = commandAvailability, last == (next, previous, rate) { return }
    commandAvailability = (next, previous, rate)
    commands.setEnabled(.nextTrack, next)
    commands.setEnabled(.previousTrack, previous)
    commands.setEnabled(.changePlaybackRate, rate)
  }

  /// Runs an engine command in the background when `ok`; otherwise reports why not.
  private func perform(
    _ ok: Bool, otherwise failure: RemoteCommandResult = .commandFailed,
    _ command: @escaping @MainActor (PlaybackEngine) async -> Void
  ) -> RemoteCommandResult {
    guard ok else { return failure }
    let engine = engine
    let name = activeCommand
    let received = ContinuousClock.now
    Task {
      await command(engine)
      // The engine's work is over (a command held for the Cast session waits inside it).
      CastDiag.note(
        "remote command finished",
        [("command", name), ("ms", CastDiag.milliseconds(ContinuousClock.now - received))])
    }
    return .success
  }

  // MARK: - Now playing info

  /// Re-publishes the info when something the system can't extrapolate changed.
  public func refresh() {
    updateCommandAvailability()
    guard let episode = engine.current else {
      artworkTask?.cancel()
      artwork = nil
      published = nil
      sink.nowPlayingInfo = nil
      return
    }
    let t = now()
    if let p = published, p.episodeId == episode.id, p.isPlaying == engine.isPlaying,
      p.rate == engine.effectiveRate
    {
      let expected = p.position + (p.isPlaying ? Double(p.rate) * (t - p.at) : 0)
      let isSeek = abs(engine.position - expected) > Self.seekTolerance
      if !isSeek && t - p.at < Self.driftInterval { return }
    }
    if artwork?.episodeId != episode.id {
      artwork = nil
      loadArtwork(for: episode)
    }
    publish(episode, at: t)
  }

  /// Calls `refresh()` now and whenever the engine's observable state changes. Runs for the
  /// controller's lifetime (re-arming itself on each change, holding it only weakly), so call
  /// it once; the loop ends when the controller is deallocated.
  public func startObserving() {
    guard !isObserving else { return }
    isObserving = true
    observe()
  }

  private func observe() {
    refresh()
    withObservationTracking {
      _ = engine.current
      _ = engine.playList
      _ = engine.isPlaying
      _ = engine.position
      _ = engine.rate
      _ = engine.activePlayerKind
    } onChange: { [weak self] in
      Task { @MainActor in self?.observe() }
    }
  }

  private func publish(_ episode: Episode, at t: TimeInterval) {
    var info: [String: Any] = [
      MPMediaItemPropertyTitle: episode.title,
      MPMediaItemPropertyArtist: artist,
      MPMediaItemPropertyPlaybackDuration: episode.durationSec,
      MPNowPlayingInfoPropertyElapsedPlaybackTime: engine.position,
      MPNowPlayingInfoPropertyPlaybackRate: Double(engine.isPlaying ? engine.effectiveRate : 0),
    ]
    if let album = albumTitle(for: episode) { info[MPMediaItemPropertyAlbumTitle] = album }
    if let art = artwork, art.episodeId == episode.id {
      info[MPMediaItemPropertyArtwork] = art.value
    }
    sink.nowPlayingInfo = info
    if engine.activePlayerKind == .remote {
      // The item's place in the play list only: no title, album or artwork.
      let item = engine.playList?.ids.firstIndex(of: episode.id).map(String.init) ?? "none"
      CastDiag.note(
        "now-playing published",
        [
          ("item", item), ("playing", CastDiag.flag(engine.isPlaying)),
          ("position", CastDiag.seconds(engine.position)),
          ("artwork", CastDiag.flag(info[MPMediaItemPropertyArtwork] != nil)),
        ])
    }
    published = Published(
      episodeId: episode.id, isPlaying: engine.isPlaying, rate: engine.effectiveRate,
      position: engine.position, at: t)
  }

  /// "Collection title, season N".
  private func albumTitle(for episode: Episode) -> String? {
    guard let index = catalog.index, let season = index.season(episode.seasonId),
      let collection = index.collection(season.collectionId)
    else { return nil }
    return "\(collection.title), season \(season.number)"
  }

  /// Not main-actor: the system calls the artwork's request handler on a background queue, and
  /// a closure created in a main-actor method would trap there.
  nonisolated static func makeArtwork(_ image: PlatformImage) -> MPMediaItemArtwork {
    MPMediaItemArtwork(boundsSize: image.size) { _ in image }
  }

  private func loadArtwork(for episode: Episode) {
    artworkTask?.cancel()
    artworkTask = Task { @MainActor [weak self] in
      guard let self, let image = await self.artworkImage(episode), !Task.isCancelled,
        self.engine.current?.id == episode.id
      else { return }
      let art = Self.makeArtwork(image)
      self.artwork = (episode.id, art)
      self.publish(episode, at: self.now())
    }
  }
}
