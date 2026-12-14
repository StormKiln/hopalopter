import Foundation

/// What a remote receiver (Cast) reports about the loaded item.
public enum RemoteStatus: Sendable, Equatable {
  case playing(Double)
  case paused(Double)
  case buffering
  /// The current item played to its end and the receiver's queue goes on to the next one by
  /// itself (not an end of anything: `.ended` is only for the last item).
  case itemFinished
  case ended
  /// A short message with no URLs, keys or tokens in it.
  case failed(String)
}

/// Which queue item of the receiver a status is about. Plain values copied out of the SDK.
public struct RemoteItem: Sendable, Equatable {
  /// Keys of the `customData` every queued item carries.
  public static let episodeKey = "episodeId"
  public static let nonceKey = "nonce"

  /// The catalog episode the item was loaded for (carried in its `customData`); nil when the
  /// receiver doesn't say (an item loaded by an older build).
  public var episodeId: String?
  /// The receiver's id for the queue item (assigned when the queue is loaded).
  public var itemId: Int?
  /// The item's URL as the receiver reports it (carries the audio key: never log it).
  public var url: URL?
  /// Tags every item of one load, so another sender's queue of the same stories isn't taken for
  /// ours (also carried in `customData`).
  public var nonce: String?

  public init(
    episodeId: String?, itemId: Int? = nil, url: URL? = nil, nonce: String? = nil
  ) {
    self.episodeId = episodeId
    self.itemId = itemId
    self.url = url
    self.nonce = nonce
  }

  /// From an item's `customData` as the SDK hands it over (anything; only strings under our
  /// keys count).
  public init(customData: Any?, itemId: Int?, url: URL?) {
    let dictionary = customData as? [String: Any]
    self.init(
      episodeId: dictionary?[Self.episodeKey] as? String, itemId: itemId, url: url,
      nonce: dictionary?[Self.nonceKey] as? String)
  }

  /// What an item is loaded with, for `init(customData:itemId:url:)` to read back.
  public static func customData(episodeId: String?, nonce: String) -> [String: String] {
    var data = [nonceKey: nonce]
    if let episodeId { data[episodeKey] = episodeId }
    return data
  }
}

/// The Cast SDK, reduced to what `CastAudioPlayer` needs, so the player is testable without
/// the SDK. Everything runs on the main actor (the SDK requires the main thread). The SDK
/// adapter lives in App/ and must copy plain values out of SDK objects.
@MainActor public protocol RemoteMediaControlling: AnyObject {
  /// Loads a queue on the receiver: `items[0]` is the one to play, at `startAt`, and plays at
  /// once only when `autoplay`; the receiver goes through the rest on its own. Each item's
  /// `episodeId` must come back in the statuses it produces (`RemoteItem`). The URLs carry the
  /// audio key (`?k=`): never log them.
  ///
  /// `nonce` tags every item of this load in its `customData` (`RemoteItem.nonceKey`) and comes
  /// back in the statuses: it tells our queue from another sender's of the same stories.
  ///
  /// `itemToken` identifies this load. The bridge must pass it back, unchanged, with every
  /// status that this load's items produce (`onStatus(itemToken, status, item)`); the player
  /// drops statuses whose token isn't the latest load's, so a late status from a replaced
  /// queue can't be mistaken for the new one's.
  func loadQueue(
    items: [AudioQueueItem], startAt: Double, autoplay: Bool, itemToken: Int, nonce: String)
  func play()
  func pause()
  func seek(to seconds: Double)
  /// The receiver's position in seconds; 0 when it reports none (before the first status, or
  /// after the session ended).
  var position: Double { get }
  var isPlaying: Bool { get }
  /// The item the receiver is on according to the SDK's own state (which can be ahead of the
  /// statuses delivered to `onStatus`); nil when unknown.
  var currentItem: RemoteItem? { get }
  /// `item` says which queue item the status is about (nil when the bridge can't tell).
  var onStatus:
    (@MainActor (_ itemToken: Int, _ status: RemoteStatus, _ item: RemoteItem?) -> Void)?
  { get set }
  /// Takes over the item the receiver has now (after a session resumed) without loading:
  /// its statuses from here on carry `itemToken`.
  func adoptCurrentMedia(itemToken: Int)
  /// What the SDK's own current status for the loaded (or adopted) queue says the receiver is
  /// doing now, as `onStatus` would have been told; nil when there is none, it is for another
  /// queue, or a load is in flight. A resume or a wake can't trust the statuses pushed so far:
  /// they may have been dropped while the app was away, or be the last ones the SDK held.
  var liveStatus: RemoteStatus? { get }
  /// Asks the receiver for its media status. The answer comes back as a pushed status
  /// (`onStatus`) like any other.
  func requestStatus()
}

/// Fires a handler on a fixed interval until stopped (injectable so tests control time).
@MainActor public protocol PollTicker: AnyObject {
  var isRunning: Bool { get }
  /// Does nothing when already running.
  func start(every interval: Duration, _ fire: @escaping @MainActor () -> Void)
  func stop()
}

/// `PollTicker` on a sleeping `Task`.
@MainActor public final class TaskPollTicker: PollTicker {
  private var task: Task<Void, Never>?

  public init() {}

  public var isRunning: Bool { task != nil }

  public func start(every interval: Duration, _ fire: @escaping @MainActor () -> Void) {
    guard task == nil else { return }
    task = Task { @MainActor in
      while !Task.isCancelled {
        try? await Task.sleep(for: interval)
        if Task.isCancelled { break }
        fire()
      }
    }
  }

  public func stop() {
    task?.cancel()
    task = nil
  }

  isolated deinit { task?.cancel() }
}

/// `AudioPlayer` that plays on a remote receiver, as a queue: `load` hands the receiver the story
/// and the ones after it (`AudioItemMetadata.upcoming`), so it goes on to the next story by itself
/// while the phone is locked. When a status says the receiver is on another item of the queue, the
/// player reports `.itemChanged` once and its place starts again at 0.
///
/// Position comes from the receiver: pushed statuses plus a poll while playing (every `tickInterval`), both reported
/// as `.time`. A pause or play that didn't come from us (the speaker's or TV's own controls) is
/// reported as `.playState`. The remote's `rate` is not applied (the Default Media Receiver plays
/// at 1x); the value is only stored.
///
/// `currentTime` never falls back to 0 on its own: when the receiver reports no position
/// (before its first status, or after a disconnect) it returns the last known one.
///
/// `freeze()` (the Cast session is suspended) stops listening to the receiver: no polling, no
/// statuses, `currentTime` stays the last known place. The next `load`, `reload` or `adopt`
/// takes updates again.
///
/// Whether the story plays is the receiver's to say (#149). A status passes on a change of play
/// state as `.playState` (an edge, against what this player last passed on). `resync()` reads the
/// receiver's state again for when the app can't know it heard every change (after a wake or a
/// resume) and follows it through the same logic.
@MainActor public final class CastAudioPlayer: AudioPlayer, RemoteQueueAttaching {
  /// Seconds between polls of the receiver's position while it plays (each one a `.time`); the
  /// engine lengthens it in the background. A running poll picks the new interval up at once.
  public var tickInterval: Double = PlaybackEngine.liveTickInterval {
    didSet {
      guard tickInterval != oldValue, tickInterval > 0, ticker.isRunning else { return }
      ticker.stop()
      startPolling()
    }
  }

  public var rate: Float = 1

  /// The speaker keeps its own volume (the phone's volume buttons change it, `CastVolumeModel`);
  /// the bedtime fade doesn't reach it yet.
  public var volume: Float {
    get { 1 }
    set {}
  }

  public var currentTime: Double {
    if !isFrozen, pendingPosition == nil, !receiverIsOnAnotherItem, remote.position.isFinite,
      remote.position > 0
    {
      lastPosition = remote.position
    }
    return lastPosition
  }

  private let remote: any RemoteMediaControlling
  private let ticker: any PollTicker
  private var sink: AudioEventSink?
  /// Last known position in seconds.
  private var lastPosition: Double = 0
  /// A position we asked for (load, seek) that the receiver hasn't confirmed yet; the
  /// receiver's own position may still be the old one until its next status.
  private var pendingPosition: Double?
  private var wantsPlay = false
  /// The play state we last asked the receiver for (play, pause, autoplay load) until a
  /// status or a polled position shows it, or `awaitTimeout` passes; statuses saying
  /// otherwise meanwhile are from before the command.
  private var awaitedPlayState: Bool?
  private var awaitedSince: TimeInterval = 0
  /// A command the receiver never confirmed stops masking its statuses after this long.
  static let awaitTimeout: TimeInterval = 5
  private let now: @MainActor () -> TimeInterval
  /// The session is suspended: the SDK's view of the receiver can't be trusted.
  private var isFrozen = false
  /// Bumped by every load and reload; statuses carry the one they belong to.
  private var itemToken = 0
  private var endedReported = false
  private var stalledReported = false
  private var failedReported = false
  /// The receiver said the current item finished and has gone on, or will, to the next one.
  private var itemFinishedSeen = false
  /// Tags the items of the latest load (and statuses of it come back with it).
  private var nonce: String?
  /// Items the receiver moved through since `adopt` count as played to their end until a live
  /// status confirms the item adopted: the status adopted may be a cached one from before the
  /// app was suspended.
  private var catchingUp = false

  /// The queue as last loaded; its first item is the one that was playing then.
  private var queue: [AudioQueueItem] = []
  /// The queue item the receiver is on, by episode id (nil: not an episode, no changes tracked).
  private var currentEpisodeId: String?
  /// The item we're on, with its current URL (a reload changes the URL).
  private var item: AudioQueueItem?

  public init(
    remote: any RemoteMediaControlling, ticker: any PollTicker = TaskPollTicker(),
    now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
  ) {
    self.remote = remote
    self.ticker = ticker
    self.now = now
  }

  private func expect(_ playing: Bool) {
    awaitedPlayState = playing
    awaitedSince = now()
  }

  /// The awaited play state, forgotten once it is older than `awaitTimeout`.
  private var pendingPlayState: Bool? {
    if awaitedPlayState != nil, now() - awaitedSince > Self.awaitTimeout {
      awaitedPlayState = nil
    }
    return awaitedPlayState
  }

  isolated deinit {
    ticker.stop()
    remote.onStatus = nil
  }

  public func load(
    _ url: URL, startAt: Double, metadata: AudioItemMetadata?, onEvent: @escaping AudioEventSink
  ) async throws {
    sink = onEvent
    let first = AudioQueueItem(
      episodeId: metadata?.episodeId, url: url, title: metadata?.title ?? "",
      subtitle: metadata?.subtitle ?? "", artworkURL: metadata?.artworkURL)
    queue = [first] + (metadata?.upcoming ?? [])
    item = first
    currentEpisodeId = first.episodeId
    wantsPlay = false
    awaitedPlayState = nil
    endedReported = false
    stalledReported = false
    failedReported = false
    itemFinishedSeen = false
    catchingUp = false
    isFrozen = false
    ticker.stop()
    lastPosition = max(0, startAt)
    pendingPosition = lastPosition
    remote.onStatus = { [weak self] token, status, item in
      self?.handle(status, token: token, item: item, live: true)
    }
    sendLoad(autoplay: false)
  }

  /// The tag of the queue last sent to (or taken over from) the receiver.
  public var queueNonce: String? { nonce }

  public var onQueueSent: (@MainActor (String) -> Void)?

  /// Takes over the queue already on the receiver without loading it (the app was relaunched
  /// and the receiver's queue is ours, by its nonce). `queue[0]` is the item it is on, at
  /// `startAt`, playing or not as reported. Adopts it in the same call (`adopt`), so no status
  /// can be taken for live before the catch-up starts.
  public func attach(
    queue items: [AudioQueueItem], nonce: String, startAt: Double, playing: Bool,
    onEvent: @escaping AudioEventSink
  ) {
    sink = onEvent
    queue = items
    item = items.first
    currentEpisodeId = items.first?.episodeId
    self.nonce = nonce
    wantsPlay = false
    itemFinishedSeen = false
    lastPosition = max(0, startAt)
    remote.onStatus = { [weak self] token, status, item in
      self?.handle(status, token: token, item: item, live: true)
    }
    adopt(
      playing ? .playing(lastPosition) : .paused(lastPosition),
      item: RemoteItem(episodeId: items.first?.episodeId))
  }

  /// The engine attached this player again after the story had been here, paused (it says it is
  /// not playing): what this player last believed of the receiver is stale, so its next status
  /// is a change like any first one, and the receiver's state is passed on.
  public func rebind(onEvent: @escaping AudioEventSink) {
    sink = onEvent
    wantsPlay = false
    awaitedPlayState = nil
    remote.onStatus = { [weak self] token, status, item in
      self?.handle(status, token: token, item: item, live: true)
    }
  }

  /// The audio key changed: reloads the queue under the new key, starting with the item the
  /// receiver is on at the current position, keeping its metadata and whether it was playing.
  /// `url` is that item's URL under the new key; `artworkURL` its artwork under it (nil keeps the
  /// old one); `upcoming` the items after it. Does nothing before the first `load`.
  public func reload(url: URL, artworkURL: URL?, upcoming: [AudioQueueItem] = []) {
    guard var item else { return }
    let position = currentTime
    item.url = url
    if let artworkURL { item.artworkURL = artworkURL }
    self.item = item
    queue = [item] + upcoming
    itemFinishedSeen = false
    catchingUp = false
    endedReported = false
    stalledReported = false
    failedReported = false
    isFrozen = false
    expect(wantsPlay)
    lastPosition = position
    pendingPosition = position
    sendLoad(autoplay: wantsPlay)
  }

  /// The session resumed with our queue still on the receiver (the app checked it's ours): takes
  /// it over at the receiver's item, place and state without reloading. If `item` is another
  /// item of the queue than the one we were on, `.itemChanged` comes first. `.time` reports the
  /// place (also when paused), `.ended` a story that finished meanwhile. Does nothing before the
  /// first `load`.
  public func adopt(_ status: RemoteStatus, item receiverItem: RemoteItem? = nil) {
    guard item != nil else { return }
    itemToken += 1
    endedReported = false
    stalledReported = false
    failedReported = false
    isFrozen = false
    awaitedPlayState = nil
    pendingPosition = nil
    ticker.stop()
    remote.adoptCurrentMedia(itemToken: itemToken)
    // The app was away: whatever the receiver went through since is taken as played to its end.
    catchingUp = true
    handle(status, token: itemToken, item: receiverItem, live: false)
    if case .paused = status { emit(.time(lastPosition)) }
  }

  /// The app can't know it heard everything the receiver said (it came to the front after being
  /// away, or a session resumed with the status the SDK held from before): asks the receiver for
  /// its status, which comes back as a pushed status like any other, and meanwhile follows what
  /// the SDK's own current status for our queue says, through the same logic as a pushed status
  /// (play state as a change against what this player last passed on, place, item). Does nothing
  /// while frozen (the session is not connected: its resume adopts the receiver), before a
  /// load, or when the SDK has no playing or paused status for our queue (an ended or failed one
  /// is for the pushed statuses to act on, not a snapshot).
  ///
  /// A command the receiver hasn't answered yet still wins over what the SDK holds, as for any
  /// status. Play state is never passed on beyond a change: a Pause or Play queued behind this
  /// call in the engine would otherwise be undone by a status older than it.
  public func resync() {
    guard item != nil, !isFrozen, !endedReported else { return }
    remote.requestStatus()
    guard let status = remote.liveStatus else { return }
    switch status {
    case .playing, .paused: break
    case .buffering, .itemFinished, .ended, .failed: return
    }
    handle(status, token: itemToken, item: remote.currentItem, live: false)
    // A paused receiver ticks no more: its place is told once (as `adopt` does).
    if case .paused = status, pendingPlayState == nil { emit(.time(lastPosition)) }
  }

  /// Replaces the items after the current one (the sleep timer changed), by reloading the queue
  /// at the current place. Sends nothing when the receiver's queue already goes on with exactly
  /// these items: a reload re-buffers the speaker and hides its statuses until it completes.
  public func updateUpcoming(_ upcoming: [AudioQueueItem], after episodeId: String) {
    guard let item, currentEpisodeId == episodeId else { return }
    if let at = queue.firstIndex(where: { $0.episodeId == episodeId }) {
      let ahead = Array(queue[(at + 1)...])
      // A queue loaded at its cap runs out sooner than the same library from here (the cap
      // counts from the first item): what it still holds being the start of `upcoming` is
      // enough.
      let capped = queue.count >= RemoteQueue.maxItems
      if ahead == upcoming
        || (capped && !ahead.isEmpty && ahead == Array(upcoming.prefix(ahead.count)))
      {
        return
      }
    }
    reload(url: item.url, artworkURL: nil, upcoming: upcoming)
  }

  /// Whether the receiver's current item belongs to the queue we loaded (it carries our nonce),
  /// rather than another sender's.
  public func owns(_ item: RemoteItem?) -> Bool {
    guard let nonce else { return false }
    return item?.nonce == nonce
  }

  /// The Cast session is suspended: keeps the last known place and ignores the receiver until
  /// the next `load`, `reload` or `adopt`.
  public func freeze() {
    isFrozen = true
    ticker.stop()
  }

  public func play() {
    wantsPlay = true
    expect(true)
    remote.play()
    startPolling()
  }

  public func pause() {
    wantsPlay = false
    expect(false)
    remote.pause()
    ticker.stop()
  }

  public func seek(to seconds: Double) async {
    let target = max(0, seconds)
    lastPosition = target
    pendingPosition = target
    remote.seek(to: target)
  }

  private func sendLoad(autoplay: Bool) {
    guard item != nil else { return }
    itemToken += 1
    let nonce = UUID().uuidString
    self.nonce = nonce
    remote.loadQueue(
      items: queue, startAt: lastPosition, autoplay: autoplay, itemToken: itemToken, nonce: nonce)
    onQueueSent?(nonce)
    if autoplay { startPolling() }
  }

  private func startPolling() {
    guard !isFrozen else { return }
    ticker.start(every: .seconds(tickInterval)) { [weak self] in self?.poll() }
  }

  private func poll() {
    // Between the SDK moving to another item and that status reaching us, its position is the
    // other item's.
    guard !isFrozen, remote.isPlaying, pendingPosition == nil, !receiverIsOnAnotherItem else {
      return
    }
    let position = remote.position
    guard position.isFinite, position > 0 else { return }
    lastPosition = position
    if awaitedPlayState == true { awaitedPlayState = nil }  // it is playing: the play arrived
    emit(.time(position))
  }

  /// The SDK's own current item isn't the one we're on (its status is still on the way).
  private var receiverIsOnAnotherItem: Bool {
    guard let current = currentEpisodeId, let item = remote.currentItem,
      let id = episodeId(of: item)
    else { return false }
    return id != current
  }

  /// The episode a receiver item is: the one it carries, else the queue item with the same URL
  /// path (the key may differ).
  private func episodeId(of item: RemoteItem) -> String? {
    if let id = item.episodeId { return id }
    guard let url = item.url else { return nil }
    return queue.first { $0.url.path == url.path }?.episodeId
  }

  private func handle(
    _ status: RemoteStatus, token: Int, item receiverItem: RemoteItem?, live: Bool
  ) {
    // A status from a replaced queue, or anything after the story ended, is stale.
    // So is anything while the session is suspended.
    guard token == itemToken, !endedReported, !isFrozen else { return }
    var changedNow = false
    if let receiverItem, let id = episodeId(of: receiverItem), let current = currentEpisodeId,
      id != current
    {
      // Another item of our queue: the receiver went on (or someone went back on the speaker).
      // Any other item isn't ours.
      guard let moved = queue.first(where: { $0.episodeId == id }) else { return }
      let finished = catchingUp || itemFinishedSeen || status == .itemFinished
      item = moved
      currentEpisodeId = id
      itemFinishedSeen = false
      changedNow = true
      stalledReported = false
      failedReported = false
      awaitedPlayState = nil
      pendingPosition = nil
      lastPosition = 0
      emit(.itemChanged(episodeId: id, finished: finished, catchingUp: catchingUp))
    }
    // A live status that stays on the item adopted confirms it: no more catching up.
    if live, !changedNow { catchingUp = false }
    switch status {
    case .itemFinished:
      if !changedNow { itemFinishedSeen = true }
    case .playing(let position):
      confirm(position)
      stalledReported = false
      // From before our pause reached the receiver.
      if pendingPlayState == false { return }
      awaitedPlayState = nil
      if !wantsPlay {
        wantsPlay = true
        emit(.playState(true))  // started from the receiver's own controls
      }
      startPolling()
      emit(.time(lastPosition))
    case .paused(let position):
      confirm(position)
      stalledReported = false
      // From before our play reached the receiver (e.g. the load's own status).
      if pendingPlayState == true { return }
      awaitedPlayState = nil
      ticker.stop()
      if wantsPlay {
        wantsPlay = false
        emit(.playState(false))  // paused from the receiver's own controls
      }
    case .buffering:
      guard !stalledReported else { return }
      stalledReported = true
      emit(.stalled)
    case .ended:
      wantsPlay = false
      ticker.stop()
      endedReported = true
      emit(.ended)
    case .failed(let message):
      ticker.stop()
      guard !failedReported else { return }
      failedReported = true
      emit(.failed(message))
    }
  }

  /// A status carries the receiver's real position. A zero is "none" unless we're at the
  /// start anyway; it doesn't move us (a pending load/seek position stands until the receiver
  /// reports a real one).
  private func confirm(_ position: Double) {
    guard position.isFinite, position > 0 || lastPosition == 0 else { return }
    lastPosition = max(0, position)
    pendingPosition = nil
  }

  private func emit(_ event: AudioPlayerEvent) { _ = sink?(event) }

  /// From the URL path's extension (never the query, which holds the key).
  nonisolated static func contentType(for url: URL) -> String {
    url.pathExtension.lowercased() == "mp3" ? "audio/mpeg" : "audio/mp4"
  }
}
