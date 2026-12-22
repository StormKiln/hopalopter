import Foundation
import Testing

@testable import MWPKit

@Suite struct RemoteSessionGateTests {
  let url = URL(string: "https://cdn.example.com/legends/s1/e01.m4a?k=a")!
  let rotated = URL(string: "https://cdn.example.com/legends/s1/e01.m4a?k=b")!

  @Test func nothingIsAcceptedBeforeALoad() {
    let gate = RemoteSessionGate()
    #expect(!gate.accept(sessionID: 1, url: url))
  }

  @Test func statusesWhileALoadIsInFlightAreDropped() {
    var gate = RemoteSessionGate()
    gate.onLoadSent(url: url)
    #expect(!gate.accept(sessionID: 7, url: url))
    #expect(!gate.accept(sessionID: 7, url: nil))
  }

  @Test func theLoadResponseLocksTheSession() {
    var gate = RemoteSessionGate()
    gate.onLoadSent(url: url)
    gate.onLoadFinished(sessionID: 8)
    #expect(gate.accept(sessionID: 8, url: url))
    #expect(gate.accept(sessionID: 8, url: nil))  // e.g. idle FINISHED without media
    #expect(!gate.accept(sessionID: 7, url: url))
    #expect(!gate.accept(sessionID: 8, url: rotated))
  }

  @Test func sameURLLoadedAgainOnlyAcceptsTheNewSession() {
    var gate = RemoteSessionGate()
    gate.onLoadSent(url: url)
    gate.onLoadFinished(sessionID: 5)
    // Resume reloads the same URL: the old session's late statuses carry the same URL.
    gate.onLoadSent(url: url)
    #expect(!gate.accept(sessionID: 5, url: url))
    gate.onLoadFinished(sessionID: 6)
    #expect(!gate.accept(sessionID: 5, url: url))
    #expect(gate.accept(sessionID: 6, url: url))
  }

  @Test func aFailedLoadOrUnknownSessionAcceptsNothing() {
    var gate = RemoteSessionGate()
    gate.onLoadSent(url: url)
    gate.onLoadFailed()
    #expect(!gate.accept(sessionID: 1, url: url))
    gate.onLoadSent(url: url)
    gate.onLoadFinished(sessionID: nil)
    #expect(!gate.accept(sessionID: 1, url: url))
  }

  @Test func adoptingLocksTheReceiversCurrentSession() {
    var gate = RemoteSessionGate()
    gate.onLoadSent(url: url)
    gate.onLoadFinished(sessionID: 3)
    gate.adopt(sessionID: 4, url: rotated)
    #expect(gate.accept(sessionID: 4, url: rotated))
    #expect(!gate.accept(sessionID: 3, url: url))
    gate.reset()
    #expect(!gate.accept(sessionID: 4, url: rotated))
  }

  @Test func aStatusWithoutMediaInfoTakesTheLockedSessionsURL() {
    var gate = RemoteSessionGate()
    #expect(gate.urlForStatus(sessionID: 3, reportedURL: nil) == nil)
    gate.onLoadSent(url: url)
    #expect(gate.urlForStatus(sessionID: 3, reportedURL: nil) == nil)  // still loading
    gate.onLoadFinished(sessionID: 3)
    #expect(gate.urlForStatus(sessionID: 3, reportedURL: nil) == url)
    #expect(gate.urlForStatus(sessionID: 4, reportedURL: nil) == nil)
    #expect(gate.urlForStatus(sessionID: 4, reportedURL: rotated) == rotated)
  }

  @Test func onlyOurQueuesNonceIsOurs() {
    var gate = RemoteSessionGate()
    #expect(!gate.carriesOurNonce("n1"))  // nothing loaded
    gate.onLoadSent(urls: [url], nonce: "n1")
    gate.onLoadFinished(sessionID: 3)
    #expect(gate.carriesOurNonce("n1"))
    #expect(!gate.carriesOurNonce("n2"))  // another sender's queue, even of the same stories
    #expect(!gate.carriesOurNonce(nil))  // an item that carries none
    gate.reset()
    #expect(!gate.carriesOurNonce("n1"))
  }
}

@Suite struct RemoteSessionGateQueueTests {
  func url(_ n: Int, key: String = "a") -> URL {
    URL(string: "https://cdn.example.com/s/e\(n).m4a?k=\(key)")!
  }

  @Test func everyItemOfTheLoadedQueueIsAcceptedInTheLockedSession() {
    var gate = RemoteSessionGate()
    gate.onLoadSent(urls: [url(1), url(2), url(3)])
    #expect(!gate.accept(sessionID: 4, url: url(2)))  // loading
    gate.onLoadFinished(sessionID: 4)
    for n in 1...3 { #expect(gate.accept(sessionID: 4, url: url(n))) }
    #expect(!gate.accept(sessionID: 4, url: url(9)))  // not in this queue
    #expect(!gate.accept(sessionID: 3, url: url(2)))
  }

  @Test func theReceiverGivingALaterQueueItemANewerSessionIsFollowedWithOurNonce() {
    var gate = RemoteSessionGate()
    gate.onLoadSent(urls: [url(1), url(2), url(3)], nonce: "ours")
    gate.onLoadFinished(sessionID: 4)
    let followed = gate.observe(sessionID: 5, url: url(2), nonce: "ours")
    #expect(followed)
    #expect(gate.sessionID == 5)
    #expect(gate.accept(sessionID: 5, url: url(2)))
    #expect(gate.accept(sessionID: 5, url: nil))
    #expect(gate.urlForStatus(sessionID: 5, reportedURL: nil) == url(2))
    // Late statuses of the session and item left behind stay out.
    let earlier = gate.observe(sessionID: 4, url: url(1), nonce: "ours")
    let same = gate.observe(sessionID: 4, url: url(2), nonce: "ours")
    #expect(!earlier)
    #expect(!same)
    #expect(gate.sessionID == 5)
  }

  /// After a rejoin the gate knows only the part of the queue the receiver listed; its nonce
  /// says the stories after that are ours too.
  @Test func anAdoptedQueueIsFollowedPastTheWindowTheReceiverListed() {
    var gate = RemoteSessionGate()
    gate.adopt(sessionID: 5, urls: [url(2), url(3)], current: url(3), nonce: "ours")
    let foreign = gate.observe(sessionID: 5, url: url(4), nonce: "theirs")
    let past = gate.observe(sessionID: 5, url: url(4), nonce: "ours")
    #expect(!foreign)
    #expect(past)
    #expect(gate.accept(sessionID: 5, url: url(4)))
  }

  @Test func anOlderSessionIsNeverFollowedEvenWithOurNonce() {
    var gate = RemoteSessionGate()
    gate.onLoadSent(urls: [url(1), url(2), url(3)], nonce: "ours")
    gate.onLoadFinished(sessionID: 8)
    let older = gate.observe(sessionID: 7, url: url(2), nonce: "ours")
    #expect(!older)
    #expect(gate.sessionID == 8)
  }

  @Test func aForeignQueueOfTheSameStoriesIsNeverFollowed() {
    var gate = RemoteSessionGate()
    gate.onLoadSent(urls: [url(1), url(2), url(3)], nonce: "ours")
    gate.onLoadFinished(sessionID: 4)
    // A sibling casting the same collection to the same speaker: same URLs, newer session.
    let foreign = gate.observe(sessionID: 9, url: url(2), nonce: "theirs")
    let untagged = gate.observe(sessionID: 9, url: url(2), nonce: nil)
    #expect(!foreign)
    #expect(!untagged)
    #expect(gate.sessionID == 4)
  }

  @Test func aGateWithoutANonceNeverFollows() {
    var gate = RemoteSessionGate()
    gate.onLoadSent(urls: [url(1), url(2)])
    gate.onLoadFinished(sessionID: 4)
    let followed = gate.observe(sessionID: 5, url: url(2), nonce: nil)
    #expect(!followed)
  }

  @Test func aSingleItemLoadNeverFollowsAnotherSession() {
    var gate = RemoteSessionGate()
    gate.onLoadSent(url: url(1))
    gate.onLoadFinished(sessionID: 6)
    let other = gate.observe(sessionID: 7, url: url(1), nonce: "x")
    #expect(!other)
    #expect(gate.sessionID == 6)
  }

  @Test func adoptingMergesTheReceiversWindowWithTheQueueWeLoaded() {
    var gate = RemoteSessionGate()
    gate.onLoadSent(urls: [url(1), url(2), url(3), url(4)], nonce: "ours")
    gate.onLoadFinished(sessionID: 4)
    // After a resume the receiver lists only part of the queue.
    gate.adopt(sessionID: 4, urls: [url(2), url(3)], current: url(2), nonce: "ours")
    for n in 1...4 { #expect(gate.accept(sessionID: 4, url: url(n))) }
    // Still tracked: the next advance, under a newer session.
    let followed = gate.observe(sessionID: 5, url: url(3), nonce: "ours")
    #expect(followed)
  }

  @Test func adoptingTheReceiversQueueAcceptsEveryItemInIt() {
    var gate = RemoteSessionGate()
    gate.adopt(
      sessionID: 9, urls: [url(1, key: "old"), url(2, key: "old")], current: url(2, key: "old"))
    #expect(gate.accept(sessionID: 9, url: url(1, key: "old")))
    #expect(gate.accept(sessionID: 9, url: url(2, key: "old")))
    #expect(!gate.accept(sessionID: 9, url: url(2, key: "new")))
    #expect(gate.urlForStatus(sessionID: 9, reportedURL: nil) == url(2, key: "old"))
  }

  @Test func adoptingNeverReplacesOurNonceWithTheReceiversButTakesOneWhenWeHaveNone() {
    var ours = RemoteSessionGate()
    ours.onLoadSent(urls: [url(1), url(2), url(3)], nonce: "ours")
    ours.onLoadFinished(sessionID: 4)
    ours.adopt(sessionID: 4, urls: [url(1), url(2), url(3)], current: url(1), nonce: "theirs")
    let theirs = ours.observe(sessionID: 5, url: url(2), nonce: "theirs")
    #expect(!theirs)
    let mine = ours.observe(sessionID: 5, url: url(2), nonce: "ours")
    #expect(mine)

    // A relaunch: nothing known, so the receiver's tag is taken.
    var relaunched = RemoteSessionGate()
    relaunched.adopt(
      sessionID: 4, urls: [url(1), url(2)], current: url(1), nonce: "from before")
    let followed = relaunched.observe(sessionID: 5, url: url(2), nonce: "from before")
    #expect(followed)
  }

  /// A reload (the sleep timer changed, the key rotated) can complete while the SDK still reports
  /// the media session it replaced, e.g. that session's last idle FINISHED. That session must not
  /// be taken for the new load's: its end would end the reloaded story here, and the new
  /// session's statuses would all be dropped.
  @Test func aLoadCompletingOnTheReplacedSessionWaitsForTheNewOne() {
    var gate = RemoteSessionGate()
    gate.onLoadSent(urls: [url(1), url(2)], nonce: "first")
    gate.onLoadFinished(sessionID: 5)
    let first = gate.observe(sessionID: 5, url: url(1), nonce: "first")
    #expect(first)

    gate.onLoadSent(urls: [url(1), url(2)], nonce: "reload")
    gate.onLoadFinished(sessionID: 5)  // the replaced session, still the SDK's current one
    #expect(gate.sessionID == nil)
    let stale = gate.observe(sessionID: 5, url: nil)
    #expect(!stale)
    #expect(gate.urlForStatus(sessionID: 5, reportedURL: nil) == nil)
    let staleWithMedia = gate.observe(sessionID: 5, url: url(1), nonce: "first")
    #expect(!staleWithMedia)
    // The reload's media session, recognised by its tag, is taken from its first status on.
    let fresh = gate.observe(sessionID: 6, url: url(1), nonce: "reload")
    #expect(fresh)
    #expect(gate.sessionID == 6)
    #expect(gate.accept(sessionID: 6, url: nil))
    #expect(!gate.accept(sessionID: 5, url: nil))
  }

  /// A receiver that kept the media session id for the reload is still followed: the status
  /// carries the reload's tag.
  @Test func aReloadUnderTheSameSessionIdIsTakenByItsTag() {
    var gate = RemoteSessionGate()
    gate.onLoadSent(urls: [url(1)], nonce: "first")
    gate.onLoadFinished(sessionID: 5)
    gate.onLoadSent(urls: [url(1)], nonce: "reload")
    gate.onLoadFinished(sessionID: 5)
    let tagged = gate.observe(sessionID: 5, url: url(1), nonce: "reload")
    #expect(tagged)
    #expect(gate.accept(sessionID: 5, url: nil))
  }

  /// A load that completes on a newer session locks it at once, as before.
  @Test func aLoadCompletingOnANewerSessionLocksItAtOnce() {
    var gate = RemoteSessionGate()
    gate.onLoadSent(urls: [url(1)], nonce: "first")
    gate.onLoadFinished(sessionID: 5)
    gate.onLoadSent(urls: [url(1)], nonce: "reload")
    gate.onLoadFinished(sessionID: 6)
    #expect(gate.accept(sessionID: 6, url: nil))
    #expect(!gate.accept(sessionID: 5, url: nil))
  }

  @Test func aFailedReloadStillKeepsTheReplacedSessionOutOfTheNextLoad() {
    var gate = RemoteSessionGate()
    gate.onLoadSent(urls: [url(1)], nonce: "first")
    gate.onLoadFinished(sessionID: 5)
    gate.onLoadSent(urls: [url(1)], nonce: "reload")
    gate.onLoadFailed()
    gate.onLoadSent(urls: [url(1)], nonce: "again")
    gate.onLoadFinished(sessionID: 5)
    #expect(!gate.accept(sessionID: 5, url: nil))
    let fresh = gate.observe(sessionID: 7, url: url(1), nonce: "again")
    #expect(fresh)
  }
}
