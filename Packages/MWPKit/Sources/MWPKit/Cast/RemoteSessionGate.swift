import Foundation

/// Which receiver media session's statuses belong to the latest load, for the Cast SDK
/// adapter (kept SDK-free so the rule is tested).
///
/// While a load is in flight nothing is accepted: the receiver may still report the item being
/// replaced, possibly under the same URL (a resume reloads the same story). When the load
/// request completes, the adapter passes the media session id the receiver then reports; only
/// that session's statuses are accepted from then on, and only for the loaded queue's URLs
/// (statuses without media information, e.g. idle FINISHED, are matched by session id alone).
///
/// A load always gets a new media session on the receiver. If the session the client reports when
/// the request completes is the one the load replaced (or an older one), the SDK hasn't caught up
/// yet: its statuses (e.g. the replaced item's idle FINISHED) are not the new load's, so nothing is
/// locked then, and the first status that carries this load's nonce locks its session instead.
///
/// A queue load is one media session whose items the receiver plays one after another. If the
/// receiver reports a later item of the queue under a newer session id, `observe` follows it, but
/// only when the status carries this load's nonce (every item is tagged with one in its
/// `customData`): an older session's late statuses, and another sender's queue of the same
/// stories, stay out.
public struct RemoteSessionGate: Sendable, Equatable {
  /// The accepted media session; nil while loading or when none is known.
  public private(set) var sessionID: Int?
  /// The URL of the item the receiver is on, as far as the statuses seen say.
  private var url: URL?
  /// The loaded queue's URLs, in order.
  private var queue: [URL] = []
  /// Tags the items of the queue we loaded (or adopted); nil when there is none.
  private var nonce: String?
  private var loading = false
  /// The media session the latest load replaced: the load's own session is a newer one.
  private var replaced: Int?

  public init() {}

  public mutating func onLoadSent(urls: [URL], nonce: String? = nil) {
    queue = urls
    self.nonce = nonce
    url = urls.first
    loading = true
    // A load sent before the previous one locked a session replaces that one's predecessor.
    replaced = sessionID ?? replaced
    sessionID = nil
  }

  public mutating func onLoadSent(url: URL) { onLoadSent(urls: [url]) }

  /// The load request completed; `sessionID` is the receiver's media session at that point. Not
  /// locked when it is the replaced session or an older one (see the type's comment).
  public mutating func onLoadFinished(sessionID: Int?) {
    loading = false
    if let sessionID, let replaced, sessionID <= replaced {
      self.sessionID = nil
      return
    }
    self.sessionID = sessionID
  }

  /// The receiver keeps the media the load was to replace: the next load replaces it.
  public mutating func onLoadFailed() {
    loading = false
    sessionID = nil
  }

  /// Takes over the receiver's current media session (resume after a suspension): `urls` are
  /// the items of its queue the receiver reports (possibly only a window of it), `current` the
  /// one it is on, `nonce` the tag its current item carries. They are merged into the queue
  /// already known, not substituted for it, and the nonce is only taken when we have none (a
  /// relaunch): a receiver's queue with another nonce is not ours to take over.
  public mutating func adopt(
    sessionID: Int?, urls: [URL], current: URL?, nonce: String? = nil
  ) {
    loading = false
    replaced = nil
    self.sessionID = sessionID
    queue += urls.filter { !queue.contains($0) }
    if self.nonce == nil { self.nonce = nonce }
    url = current
  }

  public mutating func adopt(sessionID: Int?, url: URL?) {
    queue = []
    adopt(sessionID: sessionID, urls: url.map { [$0] } ?? [], current: url)
  }

  /// Whether `reported` is the tag of the queue we loaded (or adopted): the status is about our
  /// queue and not another sender's, even one of the same stories. False when we have no tag or
  /// the status carries none.
  public func carriesOurNonce(_ reported: String?) -> Bool {
    guard let nonce, let reported else { return false }
    return nonce == reported
  }

  /// Forgets everything (new Cast session).
  public mutating func reset() { self = RemoteSessionGate() }

  /// The URL a status refers to: its own, or, when it carries no media information (e.g. idle
  /// FINISHED), the URL of the item the locked session is on if it is that session. Nil
  /// otherwise.
  public func urlForStatus(sessionID reported: Int, reportedURL: URL?) -> URL? {
    if let reportedURL { return reportedURL }
    guard !loading, let sessionID, reported == sessionID else { return nil }
    return url
  }

  public func accept(sessionID reported: Int, url reportedURL: URL?) -> Bool {
    guard !loading, let sessionID, reported == sessionID else { return false }
    guard let reportedURL else { return true }
    return queue.contains(reportedURL)
  }

  /// Like `accept`, and remembers which item the receiver is on. A later item of the queue under
  /// a newer session id is followed, if the status carries our `nonce`: that session becomes
  /// the accepted one. After a load that completed on the replaced session, the first status of
  /// an item of the queue that carries our `nonce` locks its session. In the accepted session an
  /// item that isn't known yet is ours if it carries our `nonce`: it joins the queue.
  public mutating func observe(
    sessionID reported: Int, url reportedURL: URL?, nonce reportedNonce: String? = nil
  ) -> Bool {
    if accept(sessionID: reported, url: reportedURL) {
      if let reportedURL { url = reportedURL }
      return true
    }
    // The receiver lists only a part of a long queue, and after a rejoin that part is all we know
    // of ours: a later item in the accepted session is ours by its nonce.
    if !loading, let sessionID, reported == sessionID, let nonce, reportedNonce == nonce,
      let reportedURL
    {
      queue.append(reportedURL)
      url = reportedURL
      return true
    }
    if !loading, sessionID == nil, replaced != nil, let nonce, reportedNonce == nonce,
      let reportedURL, queue.contains(reportedURL)
    {
      sessionID = reported
      replaced = nil
      url = reportedURL
      return true
    }
    guard !loading, let locked = sessionID, reported > locked, let nonce, reportedNonce == nonce,
      let reportedURL,
      let at = queue.firstIndex(of: reportedURL),
      let from = url.flatMap({ queue.firstIndex(of: $0) }), at > from
    else { return false }
    sessionID = reported
    url = reportedURL
    return true
  }
}
