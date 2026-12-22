import Foundation
import GoogleCast
import MWPKit
import os

/// `RemoteMediaControlling` over the Cast SDK's `GCKRemoteMediaClient`: a thin adapter, the
/// logic lives in `CastAudioPlayer`. `CastController` attaches the current session's client.
///
/// A load is a queue: the current story and the stories after it, on into the next collection
/// (the Default Media Receiver has no queue of its own, and with the phone locked nothing else
/// could start the next story). Each item's media information carries its episode id in
/// `customData`; every status passes back the current item's episode id and queue item id
/// (`RemoteItem`), which is how the player notices the receiver moving on by itself. The
/// receiver's idle FINISHED between two queue items is not the end of anything and is not
/// reported as `.ended`.
///
/// Which statuses belong to which load (the `itemToken` contract) is `RemoteSessionGate`'s rule:
/// while a load request is in flight every status is dropped (the receiver may still report the
/// replaced item, even under the same URL); when the request completes, the media session id
/// the client then reports is locked in, and only that session's statuses, for items of the
/// loaded queue, are passed back, with the load's token. The current status is passed back at
/// that point too, since statuses that arrived during the load were dropped. A resumed
/// session's queue is adopted the same way (`adoptCurrentMedia`).
///
/// Commands sent before the receiver accepted a load would target the old media session, so
/// play/pause/seek are held while a load is in flight and applied when it completes.
///
/// Cast SDK calls stay on the main thread. Listener and request callbacks (nonisolated ObjC
/// protocols) copy plain values and hop with `MainActor.assumeIsolated`: the SDK delivers all
/// of them on the main thread (its documented threading model: "all methods and callbacks of
/// the framework must be invoked/are invoked on the main thread").
/// Never logs URLs (they carry the audio key).
@MainActor final class GoogleCastBridge: NSObject, RemoteMediaControlling {
  var onStatus:
    (@MainActor (_ itemToken: Int, _ status: RemoteStatus, _ item: RemoteItem?) -> Void)?
  /// The first playing or paused media the receiver reports after `expectReceiverMedia()` when
  /// nothing of ours is loaded on it (a resumed session: its status may arrive after the
  /// session did).
  var onUnclaimedMedia: (@MainActor (ReceiverMedia) -> Void)?
  /// The receiver answered a status request without a status (nothing claimed since).
  var onNoStatus: (@MainActor () -> Void)?

  private var client: GCKRemoteMediaClient?
  private let log = Logger(subsystem: "MagicWoods", category: "cast")

  /// The latest load's (or adoption's) token.
  private var token = 0
  private var gate = RemoteSessionGate()
  private var loadRequest: GCKRequest?
  /// Commands held while `loadRequest` is in flight.
  private var heldPlay: Bool?
  private var heldSeek: Double?
  private var lastPlayerState: GCKMediaPlayerState = .unknown
  /// The last command sent to the receiver, until a status arrives after it (diagnostics: when
  /// the receiver confirms it).
  private var unconfirmed: (kind: String, at: ContinuousClock.Instant)?
  /// When the client last reported any media status (diagnostics: how stale the cached one is).
  private var lastStatusAt: Date?
  /// A resumed session's receiver media hasn't been loaded, adopted or reported yet: its first
  /// playing or paused status is reported through `onUnclaimedMedia`.
  private var unclaimed = false
  /// The session is suspended or ending: a load the SDK cancels now isn't a failure
  /// (`RemoteStatusMapping.loadAborted`).
  private var sessionInterrupted = false
  /// The last status request of `requestStatus`, until it is answered.
  private var statusRequest: GCKRequest?
  /// The status request of `receiverAnswers`, and who waits for its outcome.
  private var answerCheck: (request: GCKRequest, waiter: CheckedContinuation<Bool, Never>)?

  /// Follows the current Cast session's media client (nil when there is none). A new session
  /// knows nothing of earlier loads; a `resumed` one (the SDK's new client for the session we
  /// had) keeps the queue the gate knows, since the receiver may report only part of it.
  func attach(_ newClient: GCKRemoteMediaClient?, resumed: Bool = false) {
    sessionInterrupted = false
    guard newClient !== client else { return }
    settleAnswerCheck(false)
    client?.remove(self)
    client = newClient
    lastStatusAt = nil
    newClient?.add(self)
    if !resumed || newClient == nil { gate.reset() }
    loadRequest = nil
    heldPlay = nil
    heldSeek = nil
    lastPlayerState = .unknown
    unclaimed = false
  }

  /// What the client holds, for a `cast-diag` line (#149): whether it is connected, its cached
  /// status's player state, and how long ago a status last arrived.
  func diagFields(now: Date) -> [(String, String)] {
    [
      ("remoteClient", client.map { CastDiag.flag($0.connected) } ?? "none"),
      (
        "player",
        client?.mediaStatus.map { String(describing: Self.playerState($0.playerState)) } ?? "none"
      ),
      ("statusAge", CastDiag.seconds(since: lastStatusAt, now: now)),
    ]
  }

  /// The session was suspended or is ending (until the next `attach`).
  func sessionWasInterrupted() { sessionInterrupted = true }

  /// A resumed session: whatever the receiver reports next is ours to adopt (`onUnclaimedMedia`)
  /// until something is loaded or adopted. Stays armed through buffering and idle statuses.
  func expectReceiverMedia() { unclaimed = client != nil }

  /// What the receiver has loaded now (for adopting it after a resume); nil when unknown.
  func receiverMedia() -> ReceiverMedia? {
    guard let client, let status = client.mediaStatus else { return nil }
    // A finished item is reported as it is: whoever adopts it decides what comes next.
    let mapped = RemoteStatusMapping.status(
      state: Self.playerState(status.playerState), idleReason: Self.idleReason(status.idleReason),
      position: client.approximateStreamPosition(), queueContinues: false)
    let url = gate.urlForStatus(
      sessionID: status.mediaSessionID, reportedURL: Self.currentURL(status))
    return ReceiverMedia(
      url: url, status: mapped, item: Self.remoteItem(status),
      hasNoMedia: Self.hasNoMedia(
        state: status.playerState, idleReason: status.idleReason, url: Self.currentURL(status)),
      queueContinues: Self.queueContinues(status))
  }

  /// The receiver application is idle with nothing loaded: no media, and no reason it went idle
  /// (a finished or failed item is reported with its reason).
  nonisolated private static func hasNoMedia(
    state: GCKMediaPlayerState, idleReason: GCKMediaPlayerIdleReason, url: URL?
  ) -> Bool {
    state == .idle && idleReason == .none && url == nil
  }

  // MARK: RemoteMediaControlling

  func loadQueue(
    items: [AudioQueueItem], startAt: Double, autoplay: Bool, itemToken: Int, nonce: String
  ) {
    // The previous load is replaced before the SDK hears of the new one: the load may abort it
    // synchronously, and that abort must not be taken for the new load's.
    loadRequest?.delegate = nil
    loadRequest = nil
    token = itemToken
    unclaimed = false
    // Every item of this load carries the same nonce, so the gate can tell our queue from
    // another sender's of the same stories.
    gate.onLoadSent(urls: items.map(\.url), nonce: nonce)
    heldPlay = nil
    heldSeek = nil
    lastPlayerState = .unknown
    guard let client, !items.isEmpty else {
      diagCommand("load", .failed)
      gate.onLoadFailed()
      report(.failed("No speaker is connected."), token: itemToken)
      return
    }

    // The first item starts at `startAt` and only plays at once when asked to; the rest follow
    // as the receiver reaches them (each by its own `autoplay`: an item that doesn't play by
    // itself pauses the queue, for the sleep timer). The queue load options have no autoplay
    // (the receiver's default may be yes), so this is a load request with queue data.
    let queueItems = items.enumerated().map { index, item in
      Self.queueItem(item, autoplay: index == 0 ? autoplay : item.autoplay, nonce: nonce)
    }
    let queue = GCKMediaQueueDataBuilder(queueType: .generic)
    queue.items = queueItems
    queue.startIndex = 0
    queue.startTime = startAt
    queue.repeatMode = .off
    let request = GCKMediaLoadRequestDataBuilder()
    request.queueData = queue.build()
    request.startTime = startAt
    request.autoplay = NSNumber(value: autoplay)

    let sent = client.loadMedia(with: request.build())
    sent.delegate = self
    loadRequest = sent
    diagCommand("load", .sent)
  }

  private static func queueItem(
    _ item: AudioQueueItem, autoplay: Bool, nonce: String
  ) -> GCKMediaQueueItem {
    let metadata = GCKMediaMetadata(metadataType: .musicTrack)
    metadata.setString(item.title, forKey: kGCKMetadataKeyTitle)
    metadata.setString(item.subtitle, forKey: kGCKMetadataKeyArtist)
    metadata.setString(item.subtitle, forKey: kGCKMetadataKeyAlbumTitle)
    if let artworkURL = item.artworkURL {
      metadata.addImage(GCKImage(url: artworkURL, width: 0, height: 0))
    }

    let media = GCKMediaInformationBuilder(contentURL: item.url)
    media.streamType = .buffered
    media.contentType = item.contentType
    media.metadata = metadata
    media.customData = RemoteItem.customData(episodeId: item.episodeId, nonce: nonce)

    let builder = GCKMediaQueueItemBuilder()
    builder.mediaInformation = media.build()
    builder.autoplay = autoplay
    return builder.build()
  }

  func adoptCurrentMedia(itemToken: Int) {
    token = itemToken
    loadRequest?.delegate = nil
    loadRequest = nil
    heldPlay = nil
    heldSeek = nil
    unclaimed = false
    let status = client?.mediaStatus
    var urls: [URL] = []
    for index in 0..<Int(status?.queueItemCount ?? 0) {
      if let url = status?.queueItem(at: UInt(index))?.mediaInformation.contentURL {
        urls.append(url)
      }
    }
    let current = status.flatMap(Self.currentURL)
    if let current, !urls.contains(current) { urls.append(current) }
    // Merged into what the gate knows of our queue: the status may list only part of it.
    gate.adopt(
      sessionID: status?.mediaSessionID, urls: urls, current: current,
      nonce: status.flatMap { Self.remoteItem($0).nonce })
    lastPlayerState = status?.playerState ?? .unknown
  }

  func play() {
    if loadRequest != nil {
      heldPlay = true
      diagCommand("play", .held)
      return
    }
    guard let client else { return diagCommand("play", .dropped) }
    client.play()
    diagCommand("play", .sent)
  }

  func pause() {
    if loadRequest != nil {
      heldPlay = false
      diagCommand("pause", .held)
      return
    }
    guard let client else { return diagCommand("pause", .dropped) }
    client.pause()
    diagCommand("pause", .sent)
  }

  /// What became of a command (#149): `sent` to the receiver, `held` until the load in flight
  /// completes, `dropped` (no client) or `failed` (the load was refused or aborted). The
  /// delay is from the lock-screen or CarPlay command that caused it, when there was one; the
  /// receiver's next status then confirms a sent one (`confirmCommand`).
  private enum DiagOutcome: String { case sent, held, dropped, failed }

  private func diagCommand(_ kind: String, _ outcome: DiagOutcome) {
    CastDiag.note(
      "command",
      [
        ("kind", kind), ("outcome", outcome.rawValue),
        ("sinceRemote", CastDiag.sinceRemoteCommand()),
      ])
    if outcome == .sent { unconfirmed = (kind, .now) }
  }

  /// The receiver reported a status after a command was sent: it reached the receiver.
  private func confirmCommand(player: String) {
    guard let unconfirmed else { return }
    self.unconfirmed = nil
    CastDiag.note(
      "command confirmed",
      [
        ("kind", unconfirmed.kind), ("player", player),
        ("ms", CastDiag.milliseconds(ContinuousClock.now - unconfirmed.at)),
        ("sinceRemote", CastDiag.sinceRemoteCommand()),
      ])
  }

  func requestStatus() {
    let request = client?.requestStatus()
    request?.delegate = self
    statusRequest = request
  }

  /// The receiver answered a status request. With nothing loaded it may have no status to send:
  /// that answer is then the only sign of it.
  fileprivate func statusAnswered(_ request: ObjectIdentifier) {
    guard let asked = statusRequest, ObjectIdentifier(asked) == request else { return }
    statusRequest = nil
    guard unclaimed, let client else { return }
    Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(500))  // the status itself may come just after
      guard let self, unclaimed, self.client === client, client.mediaStatus == nil else { return }
      onNoStatus?()
    }
  }

  /// Whether the receiver answers a status request within `limit`. After a long lock the SDK can
  /// call a session connected whose socket died meanwhile (#149).
  func receiverAnswers(within limit: Duration) async -> Bool {
    settleAnswerCheck(false)
    guard let client else { return false }
    let request = client.requestStatus()
    request.delegate = self
    let timeout = Task { [weak self] in
      try? await Task.sleep(for: limit)
      guard !Task.isCancelled else { return }
      self?.answered(ObjectIdentifier(request), false)
    }
    defer { timeout.cancel() }
    return await withCheckedContinuation { answerCheck = (request, $0) }
  }

  fileprivate func answered(_ request: ObjectIdentifier, _ answered: Bool) {
    guard let answerCheck, ObjectIdentifier(answerCheck.request) == request else { return }
    settleAnswerCheck(answered)
  }

  private func settleAnswerCheck(_ answered: Bool) {
    guard let check = answerCheck else { return }
    answerCheck = nil
    CastDiag.note("receiver answers", [("answered", CastDiag.flag(answered))])
    check.waiter.resume(returning: answered)
  }

  var liveStatus: RemoteStatus? {
    guard let client, let status = client.mediaStatus, isOurs(status) else { return nil }
    return RemoteStatusMapping.status(
      state: Self.playerState(status.playerState), idleReason: Self.idleReason(status.idleReason),
      position: client.approximateStreamPosition(), queueContinues: Self.queueContinues(status))
  }

  func seek(to seconds: Double) {
    if loadRequest != nil {
      heldSeek = seconds
      diagCommand("seek", .held)
      return
    }
    let options = GCKMediaSeekOptions()
    options.interval = seconds
    options.resumeState = .unchanged
    guard let client else { return diagCommand("seek", .dropped) }
    client.seek(with: options)
    diagCommand("seek", .sent)
  }

  var position: Double {
    guard let client, isCurrent(client.mediaStatus) else { return 0 }
    return client.approximateStreamPosition()
  }

  var isPlaying: Bool {
    guard let client, isCurrent(client.mediaStatus) else { return false }
    return client.mediaStatus?.playerState == .playing
  }

  var currentItem: RemoteItem? {
    guard let status = client?.mediaStatus, isOurs(status) else { return nil }
    return Self.remoteItem(status)
  }

  // MARK: Statuses

  /// The status is about our queue: its session is the one accepted and its item carries our
  /// nonce (another sender's queue of the same stories, or an item with none, is not ours).
  private func isOurs(_ status: GCKMediaStatus) -> Bool {
    isCurrent(status) && gate.carriesOurNonce(Self.remoteItem(status).nonce)
  }

  private func isCurrent(_ status: GCKMediaStatus?) -> Bool {
    guard let status else { return false }
    return gate.accept(sessionID: status.mediaSessionID, url: Self.currentURL(status))
  }

  /// The current item's URL (the status may name it only through the queue).
  nonisolated private static func currentURL(_ status: GCKMediaStatus) -> URL? {
    status.mediaInformation?.contentURL ?? status.currentQueueItem?.mediaInformation.contentURL
  }

  /// Which queue item the status is about, copied out as plain values.
  nonisolated private static func remoteItem(_ status: GCKMediaStatus) -> RemoteItem {
    let info =
      status.mediaInformation ?? status.currentQueueItem?.mediaInformation
      ?? status.queueItem(withItemID: status.currentItemID)?.mediaInformation
    let valid = status.currentItemID != kGCKMediaQueueInvalidItemID
    return RemoteItem(
      customData: info?.customData, itemId: valid ? Int(status.currentItemID) : nil,
      url: currentURL(status))
  }

  nonisolated private static func playerState(_ state: GCKMediaPlayerState)
    -> ReceiverPlayerState
  {
    switch state {
    case .idle: return .idle
    case .playing: return .playing
    case .paused: return .paused
    case .buffering: return .buffering
    case .loading: return .loading
    default: return .unknown
    }
  }

  nonisolated private static func idleReason(_ reason: GCKMediaPlayerIdleReason)
    -> ReceiverIdleReason
  {
    switch reason {
    case .finished: return .finished
    case .cancelled: return .cancelled
    case .interrupted: return .interrupted
    case .error: return .error
    default: return .none
    }
  }

  fileprivate func statusChanged(
    sessionID: Int, contentURL url: URL?, playerState: GCKMediaPlayerState,
    idleReason: GCKMediaPlayerIdleReason, item: RemoteItem, queueContinues: Bool
  ) {
    guard gate.observe(sessionID: sessionID, url: url, nonce: item.nonce) else { return }
    let previous = lastPlayerState
    lastPlayerState = playerState
    if playerState == .idle, previous == .idle { return }
    let position = client?.approximateStreamPosition() ?? 0
    if let status = RemoteStatusMapping.status(
      state: Self.playerState(playerState), idleReason: Self.idleReason(idleReason),
      position: position, queueContinues: queueContinues)
    {
      report(status, token: token, item: item)
    }
  }

  /// A status while nothing of ours is loaded or adopted: every one that names media is offered
  /// to `onUnclaimedMedia`, until something is loaded or adopted. The model decides what to do
  /// with each (a resume wants even a finished or failed one; a relaunch adopts only a playing
  /// or paused story).
  fileprivate func unclaimedStatus(_ media: ReceiverMedia?) {
    guard unclaimed, let media, media.hasNoMedia || (media.url != nil && media.status != nil)
    else { return }
    onUnclaimedMedia?(media)
  }

  fileprivate func loadFinished(_ request: ObjectIdentifier, failed: Bool) {
    guard let loadRequest, ObjectIdentifier(loadRequest) == request else { return }
    self.loadRequest = nil
    if failed {
      diagCommand("load", .failed)
      gate.onLoadFailed()
      log.error("the speaker refused the story")
      report(.failed("The speaker couldn't play this story."), token: token)
      return
    }
    // The load response: the receiver's media session is now the new item's.
    let current = client?.mediaStatus
    gate.onLoadFinished(sessionID: current?.mediaSessionID)
    if let current {
      statusChanged(
        sessionID: current.mediaSessionID, contentURL: Self.currentURL(current),
        playerState: current.playerState, idleReason: current.idleReason,
        item: Self.remoteItem(current), queueContinues: Self.queueContinues(current))
    }
    if let seconds = heldSeek {
      heldSeek = nil
      seek(to: seconds)
    }
    if let play = heldPlay {
      heldPlay = nil
      if play { client?.play() } else { client?.pause() }
      diagCommand(play ? "play" : "pause", client == nil ? .dropped : .sent)
    }
  }

  /// Only an abort of the current load, for a reason other than being replaced, settles it;
  /// aborts of earlier requests never report. Whether it is a failure is
  /// `RemoteStatusMapping.loadAborted`'s rule.
  fileprivate func loadAborted(_ request: ObjectIdentifier, reason: LoadAbortReason) {
    guard reason != .replaced, let loadRequest, ObjectIdentifier(loadRequest) == request else {
      return
    }
    self.loadRequest = nil
    gate.onLoadFailed()
    guard
      let failure = RemoteStatusMapping.loadAborted(
        reason, sessionInterrupted: sessionInterrupted)
    else {
      log.info("the speaker load was cancelled while the session was interrupted")
      return
    }
    log.error("the speaker load was aborted")
    diagCommand("load", .failed)
    report(failure, token: token)
  }

  /// Delivered on the next main-actor turn, never from inside the caller's command.
  private func report(_ status: RemoteStatus, token: Int, item: RemoteItem? = nil) {
    Task { @MainActor [weak self] in self?.onStatus?(token, status, item) }
  }

  /// The receiver has another item to go on to (or is already preloading one).
  nonisolated private static func queueContinues(_ status: GCKMediaStatus) -> Bool {
    status.queueHasNextItem || status.queueHasLoadingItem
  }
}

// The SDK invokes these on the main thread (see the type's comment), so assumeIsolated holds.
extension GoogleCastBridge: GCKRemoteMediaClientListener {
  @objc(remoteMediaClient:didUpdateMediaStatus:)
  nonisolated func remoteMediaClient(
    _ client: GCKRemoteMediaClient, didUpdate mediaStatus: GCKMediaStatus?
  ) {
    guard let mediaStatus else {
      MainActor.assumeIsolated { CastDiag.note("status", [("status", "none")]) }
      return
    }
    let sessionID = mediaStatus.mediaSessionID
    let queueIndex = Int(mediaStatus.queueIndex(forItemID: mediaStatus.currentItemID))
    let queueCount = Int(mediaStatus.queueItemCount)
    let url = Self.currentURL(mediaStatus)
    let state = mediaStatus.playerState
    let reason = mediaStatus.idleReason
    let item = Self.remoteItem(mediaStatus)
    let continues = Self.queueContinues(mediaStatus)
    let position = client.approximateStreamPosition()
    // When it names media, or says the receiver has none (nothing playing: ending our session
    // then stops nothing).
    let empty = Self.hasNoMedia(state: state, idleReason: reason, url: url)
    let unclaimed =
      (url == nil && !empty)
      ? nil
      : ReceiverMedia(
        url: url,
        status: RemoteStatusMapping.status(
          state: Self.playerState(state), idleReason: Self.idleReason(reason),
          position: position, queueContinues: false),
        item: item, hasNoMedia: empty, queueContinues: continues)
    MainActor.assumeIsolated {
      lastStatusAt = Date()
      confirmCommand(player: String(describing: Self.playerState(state)))
      CastDiag.note(
        "status",
        [
          ("player", String(describing: Self.playerState(state))),
          ("idle", String(describing: Self.idleReason(reason))),
          ("nonce", CastDiag.flag(gate.carriesOurNonce(item.nonce))),
          ("item", queueIndex >= 0 ? String(queueIndex) : "none"),
          ("of", String(queueCount)),
          ("mediaSession", String(sessionID)),
        ])
      statusChanged(
        sessionID: sessionID, contentURL: url, playerState: state, idleReason: reason, item: item,
        queueContinues: continues)
      unclaimedStatus(unclaimed)
    }
  }
}

extension GoogleCastBridge: GCKRequestDelegate {
  @objc(requestDidComplete:)
  nonisolated func requestDidComplete(_ request: GCKRequest) {
    let id = ObjectIdentifier(request)
    MainActor.assumeIsolated {
      CastDiag.note("request", [("result", "complete")])
      loadFinished(id, failed: false)
      answered(id, true)
      statusAnswered(id)
    }
  }

  @objc(request:didFailWithError:)
  nonisolated func request(_ request: GCKRequest, didFailWithError error: GCKError) {
    let id = ObjectIdentifier(request)
    let error = error as NSError
    MainActor.assumeIsolated {
      CastDiag.note("request", [("result", "failed")] + error.castDiagFields)
      loadFinished(id, failed: true)
      answered(id, false)
    }
  }

  @objc(request:didAbortWithReason:)
  nonisolated func request(_ request: GCKRequest, didAbortWith abortReason: GCKRequestAbortReason) {
    let id = ObjectIdentifier(request)
    let reason: LoadAbortReason = abortReason == .replaced ? .replaced : .cancelled
    MainActor.assumeIsolated {
      CastDiag.note("request", [("result", "aborted"), ("reason", String(describing: reason))])
      loadAborted(id, reason: reason)
      answered(id, false)
    }
  }
}
