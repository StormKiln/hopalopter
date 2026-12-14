import Foundation
import MWPCore

/// What the loaded item reports back to the engine.
public enum AudioPlayerEvent: Sendable, Equatable {
  /// Current position in seconds, about once a second while playing.
  case time(Double)
  /// The item played to its end.
  case ended
  /// The item can't play further (bad file, network failure).
  case failed(String)
  /// Playback is waiting on the network.
  case stalled
  /// The player started (`true`) or paused (`false`) on its own, not because the engine asked:
  /// e.g. someone used the Cast speaker's or TV's own controls. Local players never send it.
  case playState(Bool)
  /// The system's media services were reset under this item: the player is dead, but the
  /// story isn't over. The engine keeps the play-through and waits for a fresh local player
  /// (`PlaybackEngine.replaceLocalPlayer`).
  case mediaServicesLost
  /// A remote receiver moved to another item of the queue it was given (normally the next
  /// story, on its own). Sent once per move, before that item's first `.time`. `finished` is
  /// true when the receiver said the item it left played to its end (or the app was away and
  /// can't tell), false when it just moved on (e.g. "next" on the speaker's own controls).
  /// `catchingUp` is true when the move happened while the app was away (found on adopting the
  /// receiver's state after a resume): the receiver may have done more since, e.g. been played
  /// again from its own controls, so the move is history to credit, not a moment to act on.
  case itemChanged(episodeId: String, finished: Bool, catchingUp: Bool = false)
}

/// Receives one item's events on the main actor, in order. Returns the engine's handling of
/// the event: real players ignore it; test players await it as an acknowledgement.
public typealias AudioEventSink = @MainActor @Sendable (AudioPlayerEvent) -> Task<Void, Never>

/// One story of the queue a remote receiver plays through on its own. The URLs carry the audio
/// key (`?k=`): never log them.
public struct AudioQueueItem: Sendable, Equatable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  /// The catalog episode; nil for an item that isn't one (tests).
  public var episodeId: String?
  public var url: URL
  public var title: String
  /// "Collection, season N".
  public var subtitle: String
  public var artworkURL: URL?
  /// Whether the receiver starts this item by itself on reaching it. When false the queue
  /// pauses at it (used to stop at the end of a story for the sleep timer).
  public var autoplay: Bool

  public init(
    episodeId: String?, url: URL, title: String, subtitle: String, artworkURL: URL? = nil,
    autoplay: Bool = true
  ) {
    self.episodeId = episodeId
    self.url = url
    self.title = title
    self.subtitle = subtitle
    self.artworkURL = artworkURL
    self.autoplay = autoplay
  }

  /// From the URL path's extension (never the query, which holds the key).
  public var contentType: String { CastAudioPlayer.contentType(for: url) }

  /// Never includes the URLs.
  public var description: String {
    "AudioQueueItem(episode: \(episodeId ?? "none"), title: \(title))"
  }

  public var debugDescription: String { description }
}

/// What a remote receiver shows for the loaded item. Local players ignore it. The artwork URL
/// carries the audio key (`?k=`): never log it.
public struct AudioItemMetadata: Sendable, Equatable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  public var title: String
  /// "Collection, season N".
  public var subtitle: String
  public var artworkURL: URL?
  /// The catalog episode being loaded. Remote receivers report it back per item.
  public var episodeId: String?
  /// What a remote receiver plays after this item without being asked again (the rest of the
  /// collection, capped); empty for local players.
  public var upcoming: [AudioQueueItem]

  public init(
    title: String, subtitle: String, artworkURL: URL? = nil, episodeId: String? = nil,
    upcoming: [AudioQueueItem] = []
  ) {
    self.title = title
    self.subtitle = subtitle
    self.artworkURL = artworkURL
    self.episodeId = episodeId
    self.upcoming = upcoming
  }

  /// Never includes the artwork URL's query (the audio key).
  public var description: String {
    var artwork = "none"
    if let artworkURL, var parts = URLComponents(url: artworkURL, resolvingAgainstBaseURL: false) {
      parts.query = nil
      parts.fragment = nil
      artwork = parts.string ?? "set"
    }
    return "AudioItemMetadata(title: \(title), subtitle: \(subtitle), artwork: \(artwork), "
      + "upcoming: \(upcoming.count))"
  }

  public var debugDescription: String { description }
}

/// Seam over AVFoundation so the engine can be tested without audio.
@MainActor public protocol AudioPlayer: AnyObject {
  /// Replaces the current item. `onEvent` receives only this item's events; it may still be
  /// called after a later `load` (late notifications), so the engine tags each sink with a
  /// generation and drops stale events.
  /// `metadata` is for remote receivers; local players ignore it.
  func load(
    _ url: URL, startAt: Double, metadata: AudioItemMetadata?, onEvent: @escaping AudioEventSink
  ) async throws
  func play()
  func pause()
  func seek(to seconds: Double) async
  var currentTime: Double { get }
  /// Rate used whenever playback runs; setting it while paused does not start playback.
  var rate: Float { get set }
  /// Output volume, 0 (silent) to 1 (full): the bedtime fade lowers it. Remote receivers keep
  /// their own volume and ignore it.
  var volume: Float { get set }
  /// Seconds between `.time` reports while playing (1 by default). The engine lengthens it while
  /// nothing on screen shows the place (`PlaybackEngine.quietTickInterval`).
  var tickInterval: Double { get set }
}

extension AudioPlayer {
  /// Players that can't change their cadence report about once a second regardless.
  public var tickInterval: Double {
    get { PlaybackEngine.liveTickInterval }
    set {}
  }
}

/// A remote player that can change what it plays after the current item without touching the
/// current item's place (the sleep timer changed while casting).
@MainActor public protocol RemoteQueueUpdating: AudioPlayer {
  /// Replaces the items after the current one, if `episodeId` is still the current item (the
  /// receiver may have moved on since the caller looked); does nothing otherwise.
  func updateUpcoming(_ upcoming: [AudioQueueItem], after episodeId: String)
}

/// A remote player whose queue is tagged, so a queue found on the receiver after an app
/// relaunch can be told from another sender's, and taken over as it is.
@MainActor public protocol RemoteQueueAttaching: AudioPlayer {
  /// The tag of the queue last sent to the receiver (nil before the first load).
  var queueNonce: String? { get }
  /// Called with the tag of every queue sent to the receiver, whoever asked for the load (the
  /// app's commands, the lock screen, CarPlay, a reload): it is what a relaunch can adopt.
  var onQueueSent: (@MainActor (String) -> Void)? { get set }
  /// Takes over the queue already on the receiver (`nonce`'s) as `queue`, whose first item is
  /// the one it is on, at `startAt` and `playing` as the receiver reported, without sending
  /// anything. Like an adopted session, whatever the receiver did while the app was away counts
  /// as played until a live status confirms the item. Statuses follow through `onEvent`.
  func attach(
    queue: [AudioQueueItem], nonce: String, startAt: Double, playing: Bool,
    onEvent: @escaping AudioEventSink)
  /// Sends the player's events to `onEvent` from now on, keeping its queue (a session joined
  /// again after it was lost: the engine has a new generation, nothing is loaded or sent).
  func rebind(onEvent: @escaping AudioEventSink)
}

/// Where the engine's player sends audio: this device, or a remote receiver (Cast).
public enum PlayerKind: Sendable, Equatable {
  /// This device (AVFoundation); plays downloaded files when there are some.
  case local
  /// A remote receiver: always streams the CDN URL, never a local file. The app keeps the
  /// local audio session inactive while this is active.
  case remote
}

/// Finds a downloaded copy of an episode (Downloads conforms in Task 6).
public protocol LocalFileResolving: Sendable {
  func localURL(for episode: Episode) async -> URL?
}

/// Asked to fetch a collection's audio when one of its stories plays.
@MainActor public protocol CollectionPrefetcher {
  /// The user chose a story in this collection: fetch it, even if they had removed it.
  func ensureCollection(_ collectionId: String, index: CatalogIndex)
  /// Playback ran on into this collection by itself: fetch it, unless the user removed it
  /// (which stays removed; only choosing a story in it brings it back).
  func prefetchUnlessRemoved(_ collectionId: String, index: CatalogIndex)
}

/// No downloads: everything streams.
public struct NoLocalFiles: LocalFileResolving {
  public init() {}
  public func localURL(for episode: Episode) async -> URL? { nil }
}
