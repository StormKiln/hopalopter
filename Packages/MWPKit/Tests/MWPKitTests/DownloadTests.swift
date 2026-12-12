import CryptoKit
import Foundation
import MWPCore
import Testing

@testable import MWPKit

/// URLProtocol stub for downloads: per-path bodies, optional delay, tracks concurrency.
final class DownloadStub: URLProtocol, @unchecked Sendable {
  nonisolated(unsafe) static var bodies: [String: [Data]] = [:]  // per path: consecutive replies
  nonisolated(unsafe) static var hits: [String: Int] = [:]
  nonisolated(unsafe) static var order: [String] = []
  nonisolated(unsafe) static var active = 0
  nonisolated(unsafe) static var maxActive = 0
  nonisolated(unsafe) static var delay: TimeInterval = 0
  nonisolated(unsafe) static var statuses: [String: Int] = [:]  // per path; default 200
  /// The network permissions of the last request per path.
  nonisolated(unsafe) static var access:
    [String: (cellular: Bool, expensive: Bool, constrained: Bool)] =
      [:]
  private static let lock = NSLock()

  static func reset(
    _ bodies: [String: [Data]], delay: TimeInterval = 0, statuses: [String: Int] = [:]
  ) {
    lock.withLock {
      self.bodies = bodies
      self.statuses = statuses
      access = [:]
      hits = [:]
      order = []
      active = 0
      maxActive = 0
      self.delay = delay
    }
  }
  static func snapshot() -> (order: [String], maxActive: Int, hits: [String: Int]) {
    lock.withLock { (order, maxActive, hits) }
  }
  static func access(of path: String) -> (cellular: Bool, expensive: Bool, constrained: Bool)? {
    lock.withLock { access[path] }
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    let url = request.url!
    let (body, delay, status) = Self.lock.withLock { () -> (Data?, TimeInterval, Int) in
      let path = url.path
      let n = Self.hits[path, default: 0]
      Self.hits[path] = n + 1
      Self.order.append(path)
      Self.access[path] = (
        request.allowsCellularAccess, request.allowsExpensiveNetworkAccess,
        request.allowsConstrainedNetworkAccess
      )
      Self.active += 1
      Self.maxActive = max(Self.maxActive, Self.active)
      let list = Self.bodies[path]
      return (list.map { $0[min(n, $0.count - 1)] }, Self.delay, Self.statuses[path] ?? 200)
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
      Self.lock.withLock { Self.active -= 1 }
      guard let body else {
        self.client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        return
      }
      let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
      self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
      self.client?.urlProtocol(self, didLoad: body)
      self.client?.urlProtocolDidFinishLoading(self)
    }
  }
  override func stopLoading() {}
}

private func sha(_ d: Data) -> String {
  SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
}

private func body(_ s: String) -> Data { Data(s.utf8) }

private func episode(
  _ id: String, season: String = "s1", order: Int, body data: Data, sha override: String? = nil
) -> Episode {
  Episode(
    id: id, seasonId: season, number: order, title: id, durationSec: 10,
    audioPath: "audio/\(id).m4a", format: .m4a, sizeBytes: Int64(data.count),
    sha256: override ?? sha(data), order: order)
}

private func makeIndex(_ episodes: [Episode], seasons: [(String, Int)] = [("s1", 1)])
  -> CatalogIndex
{
  CatalogIndex(
    Catalog(
      version: 1,
      collections: [StoryCollection(id: "c1", title: "C", order: 1)],
      seasons: seasons.map {
        Season(id: $0.0, collectionId: "c1", number: $0.1, title: $0.0, order: $0.1, sizeBytes: 0)
      },
      episodes: episodes))
}

private func stubConfig() -> URLSessionConfiguration {
  let cfg = URLSessionConfiguration.default
  cfg.protocolClasses = [DownloadStub.self]
  return cfg
}

private let dlEndpoint = ContentEndpoint(
  cdnBase: URL(string: "https://cdn.example.com/")!, audioKey: "SECRETKEY")

private final class LogBox: @unchecked Sendable {
  private let lock = NSLock()
  private var lines: [String] = []
  func add(_ s: String) { lock.withLock { lines.append(s) } }
  var all: [String] { lock.withLock { lines } }
}

struct WaitTimeout: Error, CustomStringConvertible {
  var description: String
}

@MainActor private func waitFor(_ what: String = "", _ cond: () -> Bool) async throws {
  for _ in 0..<500 {
    if cond() { return }
    try await Task.sleep(for: .milliseconds(10))
  }
  throw WaitTimeout(description: "timed out waiting for \(what)")
}

/// Like `waitFor`, for conditions that read an actor.
@MainActor func waitUntil(_ what: String = "", _ cond: () async -> Bool) async throws {
  for _ in 0..<500 {
    if await cond() { return }
    try await Task.sleep(for: .milliseconds(10))
  }
  throw WaitTimeout(description: "timed out waiting for \(what)")
}

/// A throwaway defaults suite per test.
func freshDefaults() -> UserDefaults {
  let name = "mwp.tests.\(UUID().uuidString)"
  let d = UserDefaults(suiteName: name)!
  d.removePersistentDomain(forName: name)
  return d
}

@Suite(.serialized) @MainActor struct DownloadManagerTests {
  fileprivate func make(
    log: LogBox = LogBox(), files: FileStore? = nil, defaults: UserDefaults = freshDefaults(),
    removedStories: RemovedCollections? = nil
  ) -> (DownloadManager, FileStore, LogBox) {
    let files = files ?? FileStore(root: tempDir().appendingPathComponent("Audio"))
    let m = DownloadManager(
      files: files, endpoint: FixedProvider(endpoint: dlEndpoint), configuration: stubConfig(),
      removedCollections: RemovedCollections(defaults: defaults),
      removedStories: removedStories
        ?? RemovedCollections(defaults: defaults, key: RemovedCollections.storiesKey),
      log: { log.add($0) })
    return (m, files, log)
  }

  // MARK: Resuming (app became active / launch)

  @Test func resumeRetriesFailedDownloads() async throws {
    let good = body("good")
    let e = episode("e1", order: 1, body: good)
    DownloadStub.reset([:])
    let (m, _, _) = make()
    let index = makeIndex([e])
    m.ensureCollection("c1", index: index)
    try await waitFor("failed") { if case .failed = m.state["e1"] { true } else { false } }
    DownloadStub.reset(["/audio/e1.m4a": [good]])
    #expect(await m.resumeIfIncomplete("c1", index: index))
    try await waitFor("done") { m.state["e1"] == .done }
  }

  @Test func resumeFinishesPartiallyDownloadedCollectionAfterRelaunch() async throws {
    let one = body("one")
    let two = body("two")
    let e1 = episode("e1", order: 1, body: one)
    let e2 = episode("e2", order: 2, body: two)
    let index = makeIndex([e1, e2])
    let defaults = freshDefaults()
    DownloadStub.reset(["/audio/e1.m4a": [one]])
    let (first, files, _) = make(defaults: defaults)
    first.ensureCollection("c1", index: makeIndex([e1]))
    try await waitFor("e1") { first.state["e1"] == .done }
    // Relaunch: no in-memory state, one of two stories on disk.
    DownloadStub.reset(["/audio/e2.m4a": [two]])
    let (m, _, _) = make(files: files, defaults: defaults)
    #expect(await m.resumeIfIncomplete("c1", index: index))
    try await waitFor("e2") { m.state["e2"] == .done }
  }

  @Test func resumeLeavesCompleteAndUntouchedCollectionsAlone() async throws {
    let data = body("x")
    let e = episode("e1", order: 1, body: data)
    DownloadStub.reset(["/audio/e1.m4a": [data]])
    let (m, _, _) = make()
    let index = makeIndex([e])
    #expect(await !m.resumeIfIncomplete("c1", index: index))  // nothing downloaded, nothing failed
    #expect(DownloadStub.snapshot().hits.isEmpty)
    m.ensureCollection("c1", index: index)
    try await waitFor("done") { m.state["e1"] == .done }
    #expect(await !m.resumeIfIncomplete("c1", index: index))  // complete
  }

  @Test func removedCollectionIsNeverResumedEvenAfterRelaunch() async throws {
    let one = body("one")
    let two = body("two")
    let e1 = episode("e1", order: 1, body: one)
    let e2 = episode("e2", order: 2, body: two)
    let index = makeIndex([e1, e2])
    let defaults = freshDefaults()
    DownloadStub.reset(["/audio/e1.m4a": [one]])  // e2 fails
    let (m, files, _) = make(defaults: defaults)
    m.ensureCollection("c1", index: index)
    try await waitFor("e2 failed") { if case .failed = m.state["e2"] { true } else { false } }
    await m.remove(collectionId: "c1", index: index)
    DownloadStub.reset(["/audio/e1.m4a": [one], "/audio/e2.m4a": [two]])
    #expect(await !m.resumeIfIncomplete("c1", index: index))
    let (relaunched, _, _) = make(files: files, defaults: defaults)
    #expect(await !relaunched.resumeIfIncomplete("c1", index: index))
    try await Task.sleep(for: .milliseconds(100))
    #expect(DownloadStub.snapshot().hits.isEmpty)
  }

  @Test func playingAStoryUnRemovesTheCollection() async throws {
    let data = body("x")
    let e = episode("e1", order: 1, body: data)
    let index = makeIndex([e])
    let defaults = freshDefaults()
    DownloadStub.reset(["/audio/e1.m4a": [data]])
    let (m, _, _) = make(defaults: defaults)
    await m.remove(collectionId: "c1", index: index)
    #expect(RemovedCollections(defaults: defaults).ids == ["c1"])
    m.ensureCollection("c1", index: index)  // the engine's prefetch when a story plays
    try await waitFor("done") { m.state["e1"] == .done }
    #expect(RemovedCollections(defaults: defaults).ids.isEmpty)
  }

  /// Playback running on into a removed collection by itself must not re-download it or bring
  /// it back; choosing one of its stories does both.
  @Test func autoAdvanceIntoARemovedCollectionLeavesItRemovedButChoosingAStoryBringsItBack()
    async throws
  {
    let data = body("x")
    let e = episode("e1", order: 1, body: data)
    let index = makeIndex([e])
    let defaults = freshDefaults()
    DownloadStub.reset(["/audio/e1.m4a": [data]])
    let (m, _, _) = make(defaults: defaults)
    await m.remove(collectionId: "c1", index: index)

    m.prefetchUnlessRemoved("c1", index: index)  // the engine's prefetch on auto-advance
    try await Task.sleep(for: .milliseconds(150))
    #expect(DownloadStub.snapshot().hits.isEmpty)
    #expect(m.state["e1"] == nil)
    #expect(RemovedCollections(defaults: defaults).ids == ["c1"])

    m.ensureCollection("c1", index: index)  // the user chose a story in it
    try await waitFor("done") { m.state["e1"] == .done }
    #expect(RemovedCollections(defaults: defaults).ids.isEmpty)
  }

  @Test func autoAdvanceIntoACollectionThatWasNeverRemovedDownloadsIt() async throws {
    let data = body("x")
    let e = episode("e1", order: 1, body: data)
    DownloadStub.reset(["/audio/e1.m4a": [data]])
    let (m, _, _) = make()
    m.prefetchUnlessRemoved("c1", index: makeIndex([e]))
    try await waitFor("done") { m.state["e1"] == .done }
  }

  @Test func downloadEverythingUnRemovesEveryCollection() async throws {
    let data = body("x")
    let e = episode("e1", order: 1, body: data)
    let index = makeIndex([e])
    let defaults = freshDefaults()
    DownloadStub.reset(["/audio/e1.m4a": [data]])
    let (m, _, _) = make(defaults: defaults)
    await m.remove(collectionId: "c1", index: index)
    m.downloadEverything(index: index)
    try await waitFor("done") { m.state["e1"] == .done }
    #expect(RemovedCollections(defaults: defaults).ids.isEmpty)
  }

  @Test func downloadsInStoryOrderAndVerifies() async throws {
    let a = body("aaaa")
    let b = body("bbbb")
    let c = body("cccc")
    let eps = [
      episode("e3", season: "s2", order: 1, body: c),
      episode("e2", order: 2, body: b),
      episode("e1", order: 1, body: a),
    ]
    DownloadStub.reset(["/audio/e1.m4a": [a], "/audio/e2.m4a": [b], "/audio/e3.m4a": [c]])
    let (m, files, _) = make()
    let index = makeIndex(eps, seasons: [("s1", 1), ("s2", 2)])
    m.ensureCollection("c1", index: index)
    try await waitFor("done") { eps.allSatisfy { m.state[$0.id] == .done } }
    let snap = DownloadStub.snapshot()
    // Two run at once, so the first two requests are e1/e2 in some order, then e3 (season 2).
    #expect(snap.order.last == "/audio/e3.m4a")
    #expect(Set(snap.order.prefix(2)) == ["/audio/e1.m4a", "/audio/e2.m4a"])
    for e in eps {
      let url = try #require(await files.localURL(for: e))
      #expect(url.lastPathComponent == "\(e.id)-\(e.sha256.prefix(12)).m4a")
    }
  }

  @Test func neverMoreThanTwoInFlight() async throws {
    let bodies = (1...6).map { body("body-\($0)") }
    let eps = bodies.enumerated().map {
      episode("e\($0.offset + 1)", order: $0.offset + 1, body: $0.element)
    }
    DownloadStub.reset(
      Dictionary(
        uniqueKeysWithValues: eps.enumerated().map { ("/audio/\($1.id).m4a", [bodies[$0]]) }),
      delay: 0.1)
    let (m, _, _) = make()
    m.ensureCollection("c1", index: makeIndex(eps))
    try await waitFor("all done") { eps.allSatisfy { m.state[$0.id] == .done } }
    #expect(DownloadStub.snapshot().maxActive == 2)
  }

  @Test func checksumMismatchRetriesOnceThenSucceeds() async throws {
    let good = body("good")
    let e = episode("e1", order: 1, body: good)
    DownloadStub.reset(["/audio/e1.m4a": [body("bad!"), good]])
    let (m, files, _) = make()
    m.ensureCollection("c1", index: makeIndex([e]))
    try await waitFor("done") { m.state["e1"] == .done }
    #expect(DownloadStub.snapshot().hits["/audio/e1.m4a"] == 2)
    #expect(await files.localURL(for: e) != nil)
  }

  @Test func checksumMismatchTwiceFailsAndLeavesNothing() async throws {
    let e = episode("e1", order: 1, body: body("good"))
    DownloadStub.reset(["/audio/e1.m4a": [body("bad1"), body("bad2")]])
    let (m, files, _) = make()
    m.ensureCollection("c1", index: makeIndex([e]))
    try await waitFor("failed") { m.state["e1"] == .failed("checksum") }
    #expect(DownloadStub.snapshot().hits["/audio/e1.m4a"] == 2)
    #expect(await files.localURL(for: e) == nil)
    #expect(await files.usage() == 0)
    let leftovers = try FileManager.default.contentsOfDirectory(
      at: files.root.appendingPathComponent("Staging"), includingPropertiesForKeys: nil)
    #expect(leftovers.isEmpty)
  }

  @Test func networkFailureIsFailedAndRetryableByEnsureAgain() async throws {
    let good = body("good")
    let e = episode("e1", order: 1, body: good)
    DownloadStub.reset([:])
    let (m, _, _) = make()
    let index = makeIndex([e])
    m.ensureCollection("c1", index: index)
    try await waitFor("failed") { if case .failed = m.state["e1"] { true } else { false } }
    DownloadStub.reset(["/audio/e1.m4a": [good]])
    m.ensureCollection("c1", index: index)
    try await waitFor("done") { m.state["e1"] == .done }
  }

  @Test func alreadyDownloadedIsSkipped() async throws {
    let a = body("aaaa")
    let e = episode("e1", order: 1, body: a)
    DownloadStub.reset(["/audio/e1.m4a": [a]])
    let (m, _, _) = make()
    let index = makeIndex([e])
    m.ensureCollection("c1", index: index)
    try await waitFor("done") { m.state["e1"] == .done }
    m.ensureCollection("c1", index: index)
    try await Task.sleep(for: .milliseconds(150))
    #expect(DownloadStub.snapshot().hits["/audio/e1.m4a"] == 1)
  }

  @Test func changedShaTriggersRedownloadAndReplacesOldFile() async throws {
    let v1 = body("version1")
    let v2 = body("version2")
    let e1 = episode("e1", order: 1, body: v1)
    let e2 = episode("e1", order: 1, body: v2)
    DownloadStub.reset(["/audio/e1.m4a": [v1, v2]])
    let (m, files, _) = make()
    m.ensureCollection("c1", index: makeIndex([e1]))
    try await waitFor("v1") { m.state["e1"] == .done }
    let old = try #require(await files.localURL(for: e1))
    m.ensureCollection("c1", index: makeIndex([e2]))
    try await waitFor("hit twice") { DownloadStub.snapshot().hits["/audio/e1.m4a"] == 2 }
    try await waitFor("v2 installed") {
      // state flips to .downloading then .done; poll the store below
      m.state["e1"] == .done
    }
    try await Task.sleep(for: .milliseconds(100))
    let new = try #require(await files.localURL(for: e2))
    #expect(new != old)
    #expect(!FileManager.default.fileExists(atPath: old.path))
    #expect(await files.localURL(for: e1) == nil)
  }

  @Test func removeDeletesFilesAndState() async throws {
    let a = body("aaaa")
    let e = episode("e1", order: 1, body: a)
    DownloadStub.reset(["/audio/e1.m4a": [a]])
    let (m, files, _) = make()
    let index = makeIndex([e])
    m.ensureCollection("c1", index: index)
    try await waitFor("done") { m.state["e1"] == .done }
    await m.remove(collectionId: "c1", index: index)
    #expect(m.state["e1"] == nil)
    #expect(await files.localURL(for: e) == nil)
    #expect(await files.usage() == 0)
  }

  @Test func downloadEverythingCoversEveryCollection() async throws {
    let a = body("aaaa")
    let b = body("bbbb")
    let e1 = episode("e1", order: 1, body: a)
    let e2 = Episode(
      id: "x1", seasonId: "t1", number: 1, title: "x", durationSec: 1, audioPath: "audio/x1.m4a",
      format: .m4a, sizeBytes: 4, sha256: sha(b), order: 1)
    let index = CatalogIndex(
      Catalog(
        version: 1,
        collections: [
          StoryCollection(id: "c1", title: "C", order: 1),
          StoryCollection(id: "c2", title: "D", order: 2),
        ],
        seasons: [
          Season(id: "s1", collectionId: "c1", number: 1, title: "s", order: 1, sizeBytes: 0),
          Season(id: "t1", collectionId: "c2", number: 1, title: "t", order: 1, sizeBytes: 0),
        ], episodes: [e1, e2]))
    DownloadStub.reset(["/audio/e1.m4a": [a], "/audio/x1.m4a": [b]])
    let (m, _, _) = make()
    m.downloadEverything(index: index)
    try await waitFor("both") { m.state["e1"] == .done && m.state["x1"] == .done }
  }

  @Test func logsNeverContainTheKey() async throws {
    let a = body("aaaa")
    let e = episode("e1", order: 1, body: a)
    DownloadStub.reset(["/audio/e1.m4a": [a]])
    let (m, _, log) = make()
    m.ensureCollection("c1", index: makeIndex([e]))
    try await waitFor("done") { m.state["e1"] == .done }
    #expect(!log.all.isEmpty)
    #expect(log.all.allSatisfy { !$0.contains("SECRETKEY") && !$0.contains("k=") })
  }

  @Test func redactionStripsQuery() {
    let url = dlEndpoint.url(for: "a/b.m4a")
    #expect(url.absoluteString.contains("SECRETKEY"))
    #expect(DownloadLog.redacted(url) == "https://cdn.example.com/a/b.m4a")
  }

  @Test func backgroundCompletionFiresFromRealDelegateCallback() async throws {
    let (m, _, _) = make()
    var fired = 0
    m.handleEventsForBackgroundURLSession("mwp.downloads") { fired += 1 }
    #expect(fired == 0)
    let delegate = try #require(m.sessionDelegate)
    delegate.urlSessionDidFinishEvents?(forBackgroundURLSession: m.session)
    try await waitFor("completion") { fired == 1 }
    // Wrong identifier: completed immediately rather than stored.
    m.handleEventsForBackgroundURLSession("other") { fired += 10 }
    #expect(fired == 11)
  }

  /// The system may suspend the app once the completion handler runs, so it waits until every
  /// finished download has been verified and installed.
  @Test func backgroundCompletionWaitsForPendingVerifies() async throws {
    let data = body("bg")
    let e = episode("e1", order: 1, body: data)
    DownloadStub.reset([:])
    let (m, _, _) = make()
    let gate = Gate()
    m.afterInstall = { await gate.pass() }
    var stateWhenFired: DownloadState?
    var fired = 0
    m.handleEventsForBackgroundURLSession("mwp.downloads") {
      fired += 1
      stateWhenFired = m.state["e1"]
    }
    let delegate = try #require(m.sessionDelegate)
    let task = m.session.downloadTask(with: URL(string: "https://cdn.example.com/audio/e1.m4a")!)
    task.taskDescription = DownloadDescriptor(e).json
    let tmp = tempDir()
    try data.write(to: tmp)
    delegate.urlSession(m.session, downloadTask: task, didFinishDownloadingTo: tmp)
    delegate.urlSessionDidFinishEvents?(forBackgroundURLSession: m.session)
    await gate.arrived()  // verify is mid-install
    try await Task.sleep(for: .milliseconds(100))
    #expect(fired == 0)
    await gate.release()
    try await waitFor("completion") { fired == 1 }
    #expect(stateWhenFired == .done)
  }

  /// A download that finished while the app was not running: the task carries its own
  /// descriptor, so the manager installs it without any ensureCollection call.
  @Test func finishedTaskWithoutInMemoryStateIsInstalled() async throws {
    let data = body("relaunch")
    let e = episode("e1", order: 1, body: data)
    DownloadStub.reset([:])
    let (m, files, _) = make()
    let delegate = try #require(m.sessionDelegate)
    let task = m.session.downloadTask(with: URL(string: "https://cdn.example.com/audio/e1.m4a")!)
    task.taskDescription = DownloadDescriptor(e).json
    let tmp = tempDir()
    try data.write(to: tmp)
    delegate.urlSession(m.session, downloadTask: task, didFinishDownloadingTo: tmp)
    try await waitFor("done") { m.state["e1"] == .done }
    #expect(await files.localURL(for: e) != nil)
  }

  @Test func adoptedCancelledTaskIsIgnoredAndFreshDownloadStarts() async throws {
    let data = body("fresh")
    let e = episode("e1", order: 1, body: data)
    DownloadStub.reset(["/audio/e1.m4a": [data]], delay: 0.2)
    let (m, _, _) = make()
    let task = m.session.downloadTask(with: URL(string: "https://cdn.example.com/other.m4a")!)
    task.taskDescription = DownloadDescriptor(e).json
    task.resume()
    task.cancel()
    try await waitFor("cancelled") { task.state == .completed }
    await m.adoptExistingTasks()
    #expect(m.state["e1"] == nil)
    m.ensureCollection("c1", index: makeIndex([e]))
    try await waitFor("done") { m.state["e1"] == .done }
  }

  @Test func adoptedRunningTasksCountTowardTheCap() async throws {
    let bodies = (1...4).map { body("body-\($0)") }
    let eps = bodies.enumerated().map {
      episode("e\($0.offset + 1)", order: $0.offset + 1, body: $0.element)
    }
    DownloadStub.reset(
      Dictionary(
        uniqueKeysWithValues: eps.enumerated().map { ("/audio/\($1.id).m4a", [bodies[$0]]) }),
      delay: 0.3)
    let (m, _, _) = make()
    // Two downloads already running in the session (as after a relaunch).
    for e in eps.prefix(2) {
      let t = m.session.downloadTask(
        with: URL(string: "https://cdn.example.com/audio/\(e.id).m4a")!)
      t.taskDescription = DownloadDescriptor(e).json
      t.resume()
    }
    await m.adoptExistingTasks()
    #expect(m.state["e1"] == .downloading(0) && m.state["e2"] == .downloading(0))
    m.ensureCollection("c1", index: makeIndex(Array(eps.suffix(2))))
    try await Task.sleep(for: .milliseconds(100))
    #expect(DownloadStub.snapshot().hits["/audio/e3.m4a"] == nil)  // waiting for a free slot
    try await waitFor("all terminal") {
      eps.allSatisfy { if case .done = m.state[$0.id] { true } else { false } }
    }
    #expect(DownloadStub.snapshot().maxActive <= 2)
  }

  @Test func unsafeIdsAndShasAreRejectedWithoutTouchingDisk() async throws {
    let data = body("x")
    let evil = episode("../x", order: 1, body: data)
    let slashSha = episode("e2", order: 2, body: data, sha: String(repeating: "a/", count: 32))
    let upperSha = episode("e3", order: 3, body: data, sha: String(repeating: "A", count: 64))
    DownloadStub.reset(["/audio/e2.m4a": [data]])
    let (m, files, _) = make()
    m.ensureCollection("c1", index: makeIndex([evil, slashSha, upperSha]))
    try await waitFor("invalid") {
      m.state["../x"] == .failed("invalid") && m.state["e2"] == .failed("invalid")
    }
    // Uppercase hex is normalised to lowercase, so that one is valid and just fails to match.
    #expect(DownloadStub.snapshot().hits["/audio/e2.m4a"] == nil)
    #expect(await files.localURL(for: evil) == nil)
    #expect(await files.localURL(for: slashSha) == nil)
    let parent = files.root.deletingLastPathComponent()
    #expect(!FileManager.default.fileExists(atPath: parent.appendingPathComponent("x").path))
  }

  @Test func removalDuringInstallDeletesTheNewFile() async throws {
    let data = body("raced")
    let e = episode("e1", order: 1, body: data)
    DownloadStub.reset(["/audio/e1.m4a": [data]])
    let (m, files, _) = make()
    var fired = false
    let index = makeIndex([e])
    m.afterInstall = { [unowned m] in
      guard !fired else { return }
      fired = true
      await m.remove(collectionId: "c1", index: index)
    }
    m.ensureCollection("c1", index: makeIndex([e]))
    try await waitFor("hook") { fired }
    try await Task.sleep(for: .milliseconds(150))
    #expect(m.state["e1"] != .done)
    #expect(await files.localURL(for: e) == nil)
    #expect(await files.usage() == 0)
  }

  @Test func removeBeforeVerifyStartsDoesNotResurrect() async throws {
    let data = body("pending")
    let e = episode("e1", order: 1, body: data)
    DownloadStub.reset([:])
    let (m, files, _) = make()
    let index = makeIndex([e])
    let delegate = try #require(m.sessionDelegate)
    let task = m.session.downloadTask(with: URL(string: "https://cdn.example.com/audio/e1.m4a")!)
    task.taskDescription = DownloadDescriptor(e).json
    let tmp = tempDir()
    try data.write(to: tmp)
    // The finished event is queued, then the user removes the collection before it is handled.
    delegate.urlSession(m.session, downloadTask: task, didFinishDownloadingTo: tmp)
    await m.remove(collectionId: "c1", index: index)
    try await Task.sleep(for: .milliseconds(200))
    #expect(m.state["e1"] == nil)
    #expect(await files.localURL(for: e) == nil)
    #expect(await files.usage() == 0)
    // Asking for it again clears the removal.
    DownloadStub.reset(["/audio/e1.m4a": [data]])
    m.ensureCollection("c1", index: index)
    try await waitFor("done") { m.state["e1"] == .done }
  }

  @Test func staleEventFromSupersededTaskIsIgnored() async throws {
    let bodies = (1...3).map { body("task-\($0)") }
    let eps = bodies.enumerated().map {
      episode("e\($0.offset + 1)", order: $0.offset + 1, body: $0.element)
    }
    DownloadStub.reset(
      Dictionary(
        uniqueKeysWithValues: eps.enumerated().map { ("/audio/\($1.id).m4a", [bodies[$0]]) }),
      delay: 0.4)
    let (m, files, _) = make()
    m.ensureCollection("c1", index: makeIndex(eps))
    try await waitFor("e1 started") { DownloadStub.snapshot().hits["/audio/e1.m4a"] == 1 }
    // A different (older) task for e1 reports completion with a valid file.
    let delegate = try #require(m.sessionDelegate)
    let stale = m.session.downloadTask(with: URL(string: "https://cdn.example.com/old.m4a")!)
    stale.taskDescription = DownloadDescriptor(eps[0]).json
    let tmp = tempDir()
    try bodies[0].write(to: tmp)
    delegate.urlSession(m.session, downloadTask: stale, didFinishDownloadingTo: tmp)
    try await Task.sleep(for: .milliseconds(100))
    #expect(m.state["e1"] != .done)
    #expect(await files.localURL(for: eps[0]) == nil)
    try await waitFor("all done") { eps.allSatisfy { m.state[$0.id] == .done } }
    #expect(DownloadStub.snapshot().maxActive <= 2)
  }

  @Test func ensureCollectionMovesAlreadyQueuedItemsUp() async throws {
    let bodies = (1...5).map { body("q\($0)") }
    let all = bodies.enumerated().map {
      episode("e\($0.offset + 1)", order: $0.offset + 1, body: $0.element)
    }
    let x = Episode(
      id: "x1", seasonId: "t1", number: 1, title: "x", durationSec: 1, audioPath: "audio/x1.m4a",
      format: .m4a, sizeBytes: 1, sha256: sha(body("xx")), order: 1)
    var replies = Dictionary(
      uniqueKeysWithValues: all.enumerated().map { ("/audio/\($1.id).m4a", [bodies[$0]]) })
    replies["/audio/x1.m4a"] = [body("xx")]
    DownloadStub.reset(replies, delay: 0.15)
    let index = CatalogIndex(
      Catalog(
        version: 1,
        collections: [
          StoryCollection(id: "c1", title: "C", order: 1),
          StoryCollection(id: "c2", title: "D", order: 2),
        ],
        seasons: [
          Season(id: "s1", collectionId: "c1", number: 1, title: "s", order: 1, sizeBytes: 0),
          Season(id: "t1", collectionId: "c2", number: 1, title: "t", order: 1, sizeBytes: 0),
        ], episodes: all + [x]))
    let (m, _, _) = make()
    m.downloadEverything(index: index)
    try await Task.sleep(for: .milliseconds(50))  // e1, e2 running; e3...e5, x1 queued
    m.ensureCollection("c2", index: index)
    try await waitFor("done") { m.state["x1"] == .done && m.state["e5"] == .done }
    let order = DownloadStub.snapshot().order
    let ix = try #require(order.firstIndex(of: "/audio/x1.m4a"))
    #expect(ix < order.firstIndex(of: "/audio/e3.m4a")!)
  }

  @Test func storageErrorFailsWithoutRetryLoop() async throws {
    let data = body("nospace")
    let e = episode("e1", order: 1, body: data)
    DownloadStub.reset(["/audio/e1.m4a": [data]])
    let (m, files, _) = make()
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: files.root.path)
    defer {
      try? FileManager.default.setAttributes(
        [.posixPermissions: 0o700], ofItemAtPath: files.root.path)
    }
    m.ensureCollection("c1", index: makeIndex([e]))
    try await waitFor("failed") { m.state["e1"] == .failed("storage") }
    try await Task.sleep(for: .milliseconds(100))
    #expect(DownloadStub.snapshot().hits["/audio/e1.m4a"] == 1)
  }

  @Test func ensureCollectionJumpsAheadOfQueuedEverything() async throws {
    let bodies = (1...5).map { body("b\($0)") }
    let all = bodies.enumerated().map {
      episode("e\($0.offset + 1)", order: $0.offset + 1, body: $0.element)
    }
    DownloadStub.reset(
      Dictionary(
        uniqueKeysWithValues: all.enumerated().map { ("/audio/\($1.id).m4a", [bodies[$0]]) }),
      delay: 0.1)
    let (m, _, _) = make()
    let first = makeIndex(Array(all.prefix(4)))
    m.downloadEverything(index: first)
    try await Task.sleep(for: .milliseconds(30))
    let second = CatalogIndex(
      Catalog(
        version: 1, collections: [StoryCollection(id: "c9", title: "N", order: 9)],
        seasons: [
          Season(id: "n1", collectionId: "c9", number: 1, title: "n", order: 1, sizeBytes: 0)
        ],
        episodes: [episode("e5", season: "n1", order: 1, body: bodies[4])]))
    m.ensureCollection("c9", index: second)
    try await waitFor("done") { all.allSatisfy { m.state[$0.id] == .done } }
    let order = DownloadStub.snapshot().order
    let i5 = try #require(order.firstIndex(of: "/audio/e5.m4a"))
    #expect(i5 < order.firstIndex(of: "/audio/e4.m4a")!)
  }
}

@Suite(.serialized) struct FileStoreTests {
  fileprivate func store() -> FileStore {
    FileStore(root: tempDir().appendingPathComponent("Audio"))
  }

  @Test func installVerifiesAndLookupDoesNotRehash() async throws {
    let fs = store()
    let data = body("hello")
    let e = episode("e1", order: 1, body: data)
    let staged = fs.stagingURL(for: "e1")
    try data.write(to: staged)
    #expect(await fs.install(staged: staged, for: e) == .installed)
    let url = try #require(await fs.localURL(for: e))
    // Corrupt on disk: manifest says verified, so lookup still answers without re-hashing.
    try body("HELLO").write(to: url)
    #expect(await fs.localURL(for: e) != nil)
  }

  @Test func manifestSurvivesNewInstance() async throws {
    let fs = store()
    let data = body("hello")
    let e = episode("e1", order: 1, body: data)
    let staged = fs.stagingURL(for: "e1")
    try data.write(to: staged)
    #expect(await fs.install(staged: staged, for: e) == .installed)
    let again = FileStore(root: fs.root)
    #expect(await again.localURL(for: e) != nil)
  }

  @Test func manifestEntryWithMissingFileReturnsNilAndDropsEntry() async throws {
    let fs = store()
    let data = body("hello")
    let e = episode("e1", order: 1, body: data)
    let staged = fs.stagingURL(for: "e1")
    try data.write(to: staged)
    #expect(await fs.install(staged: staged, for: e) == .installed)
    let url = try #require(await fs.localURL(for: e))
    try FileManager.default.removeItem(at: url)
    #expect(await fs.localURL(for: e) == nil)
    #expect(await fs.usage() == 0)
    let manifest = try Data(contentsOf: fs.root.appendingPathComponent("manifest.json"))
    #expect(!String(decoding: manifest, as: UTF8.self).contains(url.lastPathComponent))
  }

  @Test func unverifiedFileOnDiskIsNotServed() async throws {
    let fs = store()
    let e = episode("e1", order: 1, body: body("hello"))
    try body("hello").write(to: fs.root.appendingPathComponent(FileStore.fileName(for: e)))
    #expect(await fs.localURL(for: e) == nil)
  }

  @Test func usageSumsSizesAndRemoveClears() async throws {
    let fs = store()
    let a = body("aaaa")
    let b = body("bbbbbb")
    let e1 = episode("e1", order: 1, body: a)
    let e2 = episode("e2", order: 2, body: b)
    for (e, d) in [(e1, a), (e2, b)] {
      let staged = fs.stagingURL(for: e.id)
      try d.write(to: staged)
      #expect(await fs.install(staged: staged, for: e) == .installed)
    }
    #expect(await fs.usage() == 10)
    await fs.remove(collectionId: "c1", index: makeIndex([e1, e2]))
    #expect(await fs.usage() == 0)
    #expect(await fs.localURL(for: e1) == nil)
  }

  @Test func directoryExcludedFromBackup() throws {
    let fs = store()
    let values = try fs.root.resourceValues(forKeys: [.isExcludedFromBackupKey])
    #expect(values.isExcludedFromBackup == true)
  }

  @Test func shaMismatchDeletesStaged() async throws {
    let fs = store()
    let e = episode("e1", order: 1, body: body("good"))
    let staged = fs.stagingURL(for: "e1")
    try body("evil").write(to: staged)
    #expect(await fs.install(staged: staged, for: e) == .checksumMismatch)
    #expect(!FileManager.default.fileExists(atPath: staged.path))
  }

  @Test func sweepClearsStagingAndUnknownFilesAndStaleEntries() async throws {
    let fs = store()
    let data = body("keep")
    let kept = episode("e1", order: 1, body: data)
    let gone = episode("e2", order: 2, body: body("gone"))
    for (e, d) in [(kept, data), (gone, body("gone"))] {
      let staged = fs.stagingURL(for: e.id)
      try d.write(to: staged)
      #expect(await fs.install(staged: staged, for: e) == .installed)
    }
    try FileManager.default.removeItem(
      at: fs.root.appendingPathComponent(FileStore.fileName(for: gone)))
    try body("junk").write(to: fs.root.appendingPathComponent("e9-deadbeefdead.m4a"))
    try body("partial").write(to: fs.stagingURL(for: "e3"))

    let reopened = FileStore(root: fs.root)
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: reopened.stagingDirectory.path).isEmpty)
    #expect(await reopened.localURL(for: kept) != nil)
    #expect(
      !FileManager.default.fileExists(
        atPath: fs.root.appendingPathComponent("e9-deadbeefdead.m4a").path))
    #expect(await reopened.usage() == 4)
    let manifest = try String(
      contentsOf: fs.root.appendingPathComponent("manifest.json"), encoding: .utf8)
    #expect(!manifest.contains(FileStore.fileName(for: gone)))
  }

  @Test func manifestWriteFailureRollsBack() async throws {
    let fs = store()
    let data = body("nomanifest")
    let e = episode("e1", order: 1, body: data)
    // A directory where the manifest should be makes every save fail.
    try FileManager.default.createDirectory(
      at: fs.root.appendingPathComponent("manifest.json"), withIntermediateDirectories: false)
    let staged = fs.stagingURL(for: "e1")
    try data.write(to: staged)
    guard case .ioError = await fs.install(staged: staged, for: e) else {
      Issue.record("expected ioError")
      return
    }
    #expect(await fs.localURL(for: e) == nil)
    #expect(
      !FileManager.default.fileExists(
        atPath: fs.root.appendingPathComponent(FileStore.fileName(for: e)).path))
  }

  @Test func unsafeDescriptorIsNeverInstalled() async throws {
    let fs = store()
    let data = body("x")
    let d = DownloadDescriptor(
      episodeId: "../evil", sha256: String(repeating: "a", count: 64), ext: "m4a", size: 1)
    let staged = fs.stagingURL(for: "ok")
    try data.write(to: staged)
    #expect(await fs.install(staged: staged, descriptor: d) == .ioError("invalid"))
    #expect(!DownloadDescriptor.isValidId("a/b"))
    #expect(!DownloadDescriptor.isValidId("-a"))
    #expect(!DownloadDescriptor.isValidId("A"))
    #expect(DownloadDescriptor.isValidId("legends-s1-e01"))
  }

  @Test func reinstallRestoresPreviousFileWhenManifestSaveFails() async throws {
    let fs = store()
    let data = body("sameness")
    let e = episode("e1", order: 1, body: data)
    let staged = fs.stagingURL(for: "e1")
    try data.write(to: staged)
    #expect(await fs.install(staged: staged, for: e) == .installed)
    let url = try #require(await fs.localURL(for: e))
    try body("TAMPERED").write(to: url)  // same length, so it still looks installed

    let manifest = fs.root.appendingPathComponent("manifest.json")
    try FileManager.default.removeItem(at: manifest)
    try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: false)
    let again = fs.stagingURL(for: "e1")
    try data.write(to: again)
    guard case .ioError = await fs.install(staged: again, for: e) else {
      Issue.record("expected ioError")
      return
    }
    #expect(try String(contentsOf: url, encoding: .utf8) == "TAMPERED")
    #expect(!FileManager.default.fileExists(atPath: url.appendingPathExtension("old").path))
  }
}

/// Single-story downloads and removal, failures that survive a relaunch, and the Wi-Fi rule.
// An extension, not a suite of its own: suites run in parallel and share `DownloadStub`.
extension DownloadManagerTests {
  fileprivate func makeSingle(files: FileStore? = nil) -> (DownloadManager, FileStore) {
    let (m, files, _) = make(files: files)
    return (m, files)
  }

  private func stories(_ n: Int) -> (episodes: [Episode], bodies: [String: [Data]]) {
    let datas = (1...n).map { body("story-\($0)") }
    let eps = datas.enumerated().map {
      episode("e\($0.offset + 1)", order: $0.offset + 1, body: $0.element)
    }
    let bodies = Dictionary(
      uniqueKeysWithValues: eps.enumerated().map { ("/audio/\($1.id).m4a", [datas[$0]]) })
    return (eps, bodies)
  }

  private func isFailed(_ s: DownloadState?) -> Bool {
    if case .failed = s { true } else { false }
  }

  // MARK: Download

  @Test func downloadsTheGivenStoriesInOrderTwoAtATimeAndVerifiesThem() async throws {
    let (eps, bodies) = stories(4)
    DownloadStub.reset(bodies, delay: 0.1)
    let (m, files) = makeSingle()
    m.download(episodes: eps, priority: .normal)
    try await waitFor("done") { eps.allSatisfy { m.state[$0.id] == .done } }
    let snap = DownloadStub.snapshot()
    #expect(snap.maxActive == 2)
    #expect(Set(snap.order.prefix(2)) == ["/audio/e1.m4a", "/audio/e2.m4a"])
    #expect(Set(snap.order.suffix(2)) == ["/audio/e3.m4a", "/audio/e4.m4a"])
    for e in eps { #expect(await files.localURL(for: e) != nil) }
    #expect(await files.usage() == eps.reduce(0) { $0 + $1.sizeBytes })
  }

  @Test func aStoryThatIsAlreadyDownloadedIsNotFetchedAgain() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies)
    let (m, _) = makeSingle()
    m.download(episodes: eps, priority: .normal)
    try await waitFor("done") { m.state["e1"] == .done }
    m.download(episodes: eps, priority: .high)
    try await Task.sleep(for: .milliseconds(100))
    #expect(DownloadStub.snapshot().hits["/audio/e1.m4a"] == 1)
  }

  @Test func highPriorityJumpsAheadOfWhatIsQueued() async throws {
    let (eps, bodies) = stories(5)
    DownloadStub.reset(bodies, delay: 0.1)
    let (m, _) = makeSingle()
    m.download(episodes: Array(eps.prefix(4)), priority: .normal)
    try await Task.sleep(for: .milliseconds(30))  // e1, e2 running; e3, e4 queued
    m.download(episodes: [eps[4]], priority: .high)
    try await waitFor("done") { eps.allSatisfy { m.state[$0.id] == .done } }
    let order = DownloadStub.snapshot().order
    let i5 = try #require(order.firstIndex(of: "/audio/e5.m4a"))
    #expect(i5 < order.firstIndex(of: "/audio/e3.m4a")!)
  }

  @Test func collectionCallsGoThroughTheSingleStoryQueue() async throws {
    let (eps, bodies) = stories(2)
    DownloadStub.reset(bodies)
    let (m, files) = makeSingle()
    let index = makeIndex(eps)
    m.ensureCollection("c1", index: index)
    try await waitFor("done") { eps.allSatisfy { m.state[$0.id] == .done } }
    await m.remove(collectionId: "c1", index: index)
    #expect(await files.usage() == 0)
    #expect(await files.pendingDownloads().isEmpty)
  }

  // MARK: Remove

  @Test func removeDeletesTheFileTheManifestEntryTheStateAndTheUsage() async throws {
    let (eps, bodies) = stories(2)
    DownloadStub.reset(bodies)
    let (m, files) = makeSingle()
    m.download(episodes: eps, priority: .normal)
    try await waitFor("done") { eps.allSatisfy { m.state[$0.id] == .done } }
    let before = await files.usage()
    let url = try #require(await files.localURL(for: eps[0]))

    let outcome = await m.remove(episodeId: "e1")

    #expect(outcome == .removed)
    #expect(!FileManager.default.fileExists(atPath: url.path))
    #expect(await files.localURL(for: eps[0]) == nil)
    #expect(m.state["e1"] == nil)
    #expect(await files.usage() == before - eps[0].sizeBytes)
    #expect(await files.localURL(for: eps[1]) != nil)  // the other story is untouched
    #expect(m.state["e2"] == .done)
  }

  @Test func removeIsRefusedForTheStoryThatIsPlaying() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies)
    let (m, files) = makeSingle()
    m.download(episodes: eps, priority: .normal)
    try await waitFor("done") { m.state["e1"] == .done }
    m.isInUse = { $0 == "e1" }

    #expect(await m.remove(episodeId: "e1") == .inUse)
    #expect(await files.localURL(for: eps[0]) != nil)
    #expect(m.state["e1"] == .done)

    m.isInUse = { _ in false }
    #expect(await m.remove(episodeId: "e1") == .removed)
    #expect(await files.localURL(for: eps[0]) == nil)
  }

  @Test func removeCancelsARunningDownloadAndItDoesNotComeBack() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies, delay: 0.3)
    let (m, files) = makeSingle()
    m.download(episodes: eps, priority: .normal)
    try await waitFor("downloading") {
      if case .downloading = m.state["e1"] { true } else { false }
    }
    #expect(await m.remove(episodeId: "e1") == .removed)
    try await Task.sleep(for: .milliseconds(500))
    #expect(m.state["e1"] == nil)
    #expect(await files.localURL(for: eps[0]) == nil)
    #expect(await files.pendingDownloads().isEmpty)
  }

  @Test func removeDropsAQueuedStoryWithoutStartingIt() async throws {
    let (eps, bodies) = stories(3)
    DownloadStub.reset(bodies, delay: 0.2)
    let (m, _) = makeSingle()
    m.download(episodes: eps, priority: .normal)
    try await waitFor("e3 waiting") { m.state["e3"] == .queued }
    #expect(await m.remove(episodeId: "e3") == .removed)
    try await waitFor("others done") { m.state["e1"] == .done && m.state["e2"] == .done }
    #expect(DownloadStub.snapshot().hits["/audio/e3.m4a"] == nil)
    #expect(m.state["e3"] == nil)
  }

  @Test func aRemovedStoryCanBeDownloadedAgain() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies)
    let (m, files) = makeSingle()
    m.download(episodes: eps, priority: .normal)
    try await waitFor("done") { m.state["e1"] == .done }
    await m.remove(episodeId: "e1")
    m.download(episodes: eps, priority: .high)
    try await waitFor("done again") { m.state["e1"] == .done }
    #expect(await files.localURL(for: eps[0]) != nil)
  }

  // MARK: Failures are remembered

  @Test func aFailureIsSavedAndClearedWhenTheStoryInstalls() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset([:])
    let (m, files) = makeSingle()
    m.download(episodes: eps, priority: .normal)
    try await waitFor("failed") { isFailed(m.state["e1"]) }
    try await waitUntil("saved") { await files.pendingDownloads().first?.failure != nil }
    #expect(await files.pendingDownloads().map(\.episodeId) == ["e1"])

    DownloadStub.reset(bodies)
    let index = makeIndex(eps)
    await m.resumePending(index: index)
    try await waitFor("done") { m.state["e1"] == .done }
    try await waitUntil("cleared") { await files.pendingDownloads().isEmpty }
  }

  @Test func aStoryThatWasNeverFinishedIsQueuedAgainAfterARelaunch() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies, delay: 0.4)
    let (first, files) = makeSingle()
    first.download(episodes: eps, priority: .normal)
    try await waitUntil("saved") {
      await files.pendingDownloads().map(\.episodeId) == ["e1"]
    }
    #expect(await files.localURL(for: eps[0]) == nil)  // force-quit here: nothing installed

    // Relaunch: a new manager over the same folder, no in-memory state.
    DownloadStub.reset(bodies)
    let (relaunched, _) = makeSingle(files: files)
    await relaunched.resumePending(index: makeIndex(eps))
    try await waitFor("done") { relaunched.state["e1"] == .done }
    #expect(await files.localURL(for: eps[0]) != nil)
  }

  @Test func aFailureSurvivesARelaunchAndIsRetried() async throws {
    let (eps, bodies) = stories(2)
    DownloadStub.reset(["/audio/e1.m4a": bodies["/audio/e1.m4a"]!])  // e2 fails
    let (first, files) = makeSingle()
    first.download(episodes: eps, priority: .normal)
    try await waitFor("e1 done, e2 failed") {
      first.state["e1"] == .done && isFailed(first.state["e2"])
    }
    try await waitUntil("saved") {
      await files.pendingDownloads().first?.failure != nil
    }

    DownloadStub.reset(bodies)
    let (relaunched, _) = makeSingle(files: files)
    await relaunched.resumePending(index: makeIndex(eps))
    try await waitFor("e2 done") { relaunched.state["e2"] == .done }
    #expect(DownloadStub.snapshot().hits["/audio/e1.m4a"] == nil)  // e1 was not fetched again
  }

  @Test func aStoryThatLeftTheCatalogIsForgottenInsteadOfRetried() async throws {
    let (eps, bodies) = stories(2)
    DownloadStub.reset([:])
    let (m, files) = makeSingle()
    m.download(episodes: eps, priority: .normal)
    try await waitFor("failed") { isFailed(m.state["e1"]) && isFailed(m.state["e2"]) }

    DownloadStub.reset(bodies)
    await m.resumePending(index: makeIndex([eps[0]]))  // e2 is gone
    try await waitFor("e1 done") { m.state["e1"] == .done }
    try await waitUntil("forgotten") {
      await files.pendingDownloads().isEmpty
    }
    #expect(DownloadStub.snapshot().hits["/audio/e2.m4a"] == nil)
  }

  @Test func aStoryRemovedByTheUserIsNotRetriedAfterARelaunch() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset([:])
    let (first, files) = makeSingle()
    first.download(episodes: eps, priority: .normal)
    try await waitFor("failed") { isFailed(first.state["e1"]) }
    await first.remove(episodeId: "e1")

    DownloadStub.reset(bodies)
    let (relaunched, _) = makeSingle(files: files)
    await relaunched.resumePending(index: makeIndex(eps))
    try await Task.sleep(for: .milliseconds(100))
    #expect(DownloadStub.snapshot().hits.isEmpty)
    #expect(relaunched.state["e1"] == nil)
  }

  @Test func aRejectedAudioKeyIsRetriedOnceTheKeyIsRefreshed() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies, statuses: ["/audio/e1.m4a": 403])
    let (m, files) = makeSingle()
    m.download(episodes: eps, priority: .normal)
    try await waitFor("failed") { m.state["e1"] == .failed("HTTP 403") }
    #expect(await files.localURL(for: eps[0]) == nil)

    // The app refreshes the key and asks the resumer to run again.
    DownloadStub.reset(bodies)
    await m.resumePending(index: makeIndex(eps))
    try await waitFor("done") { m.state["e1"] == .done }
    #expect(await files.localURL(for: eps[0]) != nil)
  }

  @Test func unsafeStoriesAreNeverRemembered() async throws {
    let data = body("x")
    let bad = episode("../etc", order: 1, body: data)
    DownloadStub.reset([:])
    let (m, files) = makeSingle()
    m.download(episodes: [bad], priority: .normal)
    try await waitFor("invalid") { m.state["../etc"] == .failed("invalid") }
    #expect(await files.pendingDownloads().isEmpty)
  }

  // MARK: Wi-Fi only

  @Test func withoutWiFiAndCellularOffTheStoryIsQueuedAndNotStarted() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies)
    let (m, _) = makeSingle()
    m.allowCellular = false
    m.link = { .cellular }
    m.download(episodes: eps, priority: .normal)
    try await Task.sleep(for: .milliseconds(150))
    #expect(m.state["e1"] == .queued)
    #expect(DownloadStub.snapshot().hits.isEmpty)

    m.link = { .wifi }  // Wi-Fi arrives
    m.networkChanged()
    try await waitFor("done") { m.state["e1"] == .done }
  }

  @Test func withCellularOnTheStoryStartsOverCellular() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies)
    let (m, _) = makeSingle()
    m.allowCellular = true
    m.link = { .cellular }
    m.download(episodes: eps, priority: .normal)
    try await waitFor("done") { m.state["e1"] == .done }
  }

  @Test func turningCellularOnStartsWhatWasWaiting() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies)
    let (m, _) = makeSingle()
    m.link = { .cellular }
    m.download(episodes: eps, priority: .normal)
    try await Task.sleep(for: .milliseconds(100))
    #expect(m.state["e1"] == .queued)
    m.allowCellular = true
    try await waitFor("done") { m.state["e1"] == .done }
  }

  @Test func offlineKeepsTheStoryQueued() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies)
    let (m, _) = makeSingle()
    m.allowCellular = true
    m.link = { .offline }
    m.download(episodes: eps, priority: .normal)
    try await Task.sleep(for: .milliseconds(100))
    #expect(m.state["e1"] == .queued)
    #expect(DownloadStub.snapshot().hits.isEmpty)
  }

  // MARK: Removal is ordered with requests

  @Test func removeRightAfterDownloadWinsEvenBeforeTheRequestWasProcessed() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies)
    let (m, files) = makeSingle()
    m.download(episodes: eps, priority: .normal)
    let outcome = await m.remove(episodeId: "e1")  // no wait: the request is still on the chain
    #expect(outcome == .removed)
    try await Task.sleep(for: .milliseconds(300))
    #expect(m.state["e1"] == nil)
    #expect(await files.localURL(for: eps[0]) == nil)
    #expect(await files.pendingDownloads().isEmpty)
    #expect(DownloadStub.snapshot().hits.isEmpty)
  }

  @Test func downloadingAgainAfterARemovalIsNotCancelledByIt() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies)
    let (m, files) = makeSingle()
    m.download(episodes: eps, priority: .normal)
    await m.remove(episodeId: "e1")
    m.download(episodes: eps, priority: .high)  // asked for again after the removal
    try await waitFor("done") { m.state["e1"] == .done }
    #expect(await files.localURL(for: eps[0]) != nil)
  }

  @Test func resumingDoesNotBringBackAStoryRemovedWhileItRuns() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset([:])
    let (m, files) = makeSingle()
    let gate = WriteGate()
    m.beforePendingWrite = { await gate.wait() }
    m.download(episodes: eps, priority: .normal)
    try await waitFor("failed") { isFailed(m.state["e1"]) }
    DownloadStub.reset(bodies)
    let resuming = Task { await m.resumePending(index: makeIndex(eps)) }
    try await Task.sleep(for: .milliseconds(100))  // it has started, and waits on the writes
    let removal = Task { await m.remove(episodeId: "e1") }
    try await Task.sleep(for: .milliseconds(100))
    gate.open()
    await removal.value
    await resuming.value
    try await Task.sleep(for: .milliseconds(200))
    #expect(await files.localURL(for: eps[0]) == nil)
    #expect(await files.pendingDownloads().isEmpty)
    #expect(DownloadStub.snapshot().hits.isEmpty)
  }

  /// Holds back the manager's writes of the pending list until `open()`.
  private final class WriteGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    func open() { lock.withLock { isOpen = true } }
    func wait() async {
      while !lock.withLock({ isOpen }) { try? await Task.sleep(for: .milliseconds(5)) }
    }
  }

  @Test func aWriteStillWaitingCannotRecordAStoryThatWasRemoved() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies, delay: 0.3)
    let (m, files) = makeSingle()
    let gate = WriteGate()
    m.beforePendingWrite = { await gate.wait() }
    m.download(episodes: eps, priority: .normal)
    try await waitFor("started") { m.state["e1"] != nil }
    let removal = Task { await m.remove(episodeId: "e1") }
    try await Task.sleep(for: .milliseconds(100))  // the "wanted" write is still held back
    gate.open()
    await removal.value
    try await Task.sleep(for: .milliseconds(100))
    #expect(await files.pendingDownloads().isEmpty)
  }

  @Test func anInstallWaitsForTheWritesBeforeItSoNothingIsLeftPending() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies)
    let (m, files) = makeSingle()
    let gate = WriteGate()
    m.beforePendingWrite = { await gate.wait() }
    m.download(episodes: eps, priority: .normal)
    try await Task.sleep(for: .milliseconds(200))  // the file arrived; the write is held back
    gate.open()
    try await waitFor("done") { m.state["e1"] == .done }
    try await waitUntil("nothing pending") { await files.pendingDownloads().isEmpty }
    try await Task.sleep(for: .milliseconds(100))
    #expect(await files.pendingDownloads().isEmpty)
  }

  // MARK: Failures that trying again can't fix

  @Test func aBadChecksumIsNotRetriedOnResumeUntilTheCatalogShaChanges() async throws {
    let good = body("good")
    let e = episode("e1", order: 1, body: good)
    DownloadStub.reset(["/audio/e1.m4a": [body("bad1"), body("bad2")]])
    let (m, files) = makeSingle()
    m.download(episodes: [e], priority: .normal)
    try await waitFor("failed") { m.state["e1"] == .failed("checksum") }
    #expect(DownloadStub.snapshot().hits["/audio/e1.m4a"] == 2)

    await m.resumePending(index: makeIndex([e]))
    await m.resumePending(index: makeIndex([e]))
    try await Task.sleep(for: .milliseconds(150))
    #expect(DownloadStub.snapshot().hits["/audio/e1.m4a"] == 2)  // not fetched again
    #expect(await files.pendingDownloads().first?.failure == "checksum")  // and still remembered

    // The catalog now lists a different file for the story.
    let fixed = body("fixed")
    DownloadStub.reset(["/audio/e1.m4a": [fixed]])
    let republished = episode("e1", order: 1, body: fixed)
    await m.resumePending(index: makeIndex([republished]))
    try await waitFor("done") { m.state["e1"] == .done }
    #expect(await files.localURL(for: republished) != nil)
  }

  @Test func aStorageFailureIsNotRetriedUntilTheNextLaunch() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies)
    let (first, files) = makeSingle()
    // No staging folder: the finished download has nowhere to go.
    try FileManager.default.removeItem(at: files.root.appendingPathComponent("Staging"))
    first.download(episodes: eps, priority: .normal)
    try await waitFor("failed") { first.state["e1"] == .failed("storage") }
    #expect(DownloadStub.snapshot().hits["/audio/e1.m4a"] == 1)

    try FileManager.default.createDirectory(
      at: files.root.appendingPathComponent("Staging"), withIntermediateDirectories: true)
    await first.resumePending(index: makeIndex(eps))  // same launch
    try await Task.sleep(for: .milliseconds(150))
    #expect(DownloadStub.snapshot().hits["/audio/e1.m4a"] == 1)

    let (relaunched, _) = makeSingle(files: files)  // next launch
    await relaunched.resumePending(index: makeIndex(eps))
    try await waitFor("done") { relaunched.state["e1"] == .done }
  }

  @Test func networkFailuresAreRetriedOnEveryResume() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset([:])
    let (m, files) = makeSingle()
    m.download(episodes: eps, priority: .normal)
    try await waitFor("failed") { isFailed(m.state["e1"]) }
    await m.resumePending(index: makeIndex(eps))  // still no network
    try await waitFor("failed again") { DownloadStub.snapshot().hits["/audio/e1.m4a"] == 2 }
    try await waitFor("settled") { isFailed(m.state["e1"]) }
    DownloadStub.reset(bodies)
    await m.resumePending(index: makeIndex(eps))
    try await waitFor("done") { m.state["e1"] == .done }
    #expect(await files.localURL(for: eps[0]) != nil)
  }

  // MARK: A removed story stays removed

  /// Downloads e1 and e2, then removes e1.
  private func twoStoriesOneRemoved(defaults: UserDefaults = freshDefaults()) async throws -> (
    DownloadManager, FileStore, [Episode], [String: [Data]]
  ) {
    let (eps, bodies) = stories(2)
    DownloadStub.reset(bodies)
    let (m, files, _) = make(defaults: defaults)
    m.download(episodes: eps, priority: .normal)
    try await waitFor("done") { eps.allSatisfy { m.state[$0.id] == .done } }
    await m.remove(episodeId: "e1")
    DownloadStub.reset(bodies)
    return (m, files, eps, bodies)
  }

  @Test func resumingACollectionLeavesARemovedStoryRemoved() async throws {
    let (m, files, eps, _) = try await twoStoriesOneRemoved()
    // e2 is on the device and e1 is not, but e1 was removed on purpose: the collection is whole.
    #expect(await m.resumeIfIncomplete("c1", index: makeIndex(eps)) == false)
    try await Task.sleep(for: .milliseconds(150))
    #expect(await files.localURL(for: eps[0]) == nil)
    #expect(DownloadStub.snapshot().hits.isEmpty)
  }

  @Test func aRemovedStoryStaysRemovedAfterARelaunchAndTheResumer() async throws {
    let defaults = freshDefaults()
    let (_, files, eps, _) = try await twoStoriesOneRemoved(defaults: defaults)
    let (relaunched, _, _) = make(files: files, defaults: defaults)
    await DownloadResumer(downloads: relaunched).resume(index: makeIndex(eps))
    try await Task.sleep(for: .milliseconds(150))
    #expect(await files.localURL(for: eps[0]) == nil)
    #expect(DownloadStub.snapshot().hits.isEmpty)
  }

  @Test func playbackPrefetchLeavesARemovedStoryToStream() async throws {
    let (m, files, eps, _) = try await twoStoriesOneRemoved()
    let index = makeIndex(eps)
    m.prefetchUnlessRemoved("c1", index: index)  // auto-advance into the collection
    m.ensureCollection("c1", index: index)  // the user chose a story in it
    try await Task.sleep(for: .milliseconds(150))
    #expect(await files.localURL(for: eps[0]) == nil)
    #expect(m.state["e1"] == nil)
    #expect(DownloadStub.snapshot().hits["/audio/e1.m4a"] == nil)
  }

  /// The stories the user removed one by one, as saved in `defaults`.
  private func removedMarks(_ defaults: UserDefaults) -> Set<String> {
    RemovedCollections(defaults: defaults, key: RemovedCollections.storiesKey).ids
  }

  @Test func askingForTheStoryAgainBringsItBack() async throws {
    let defaults = freshDefaults()
    let (m, files, eps, _) = try await twoStoriesOneRemoved(defaults: defaults)
    #expect(removedMarks(defaults) == ["e1"])
    m.download(episodes: [eps[0]], priority: .high)
    #expect(removedMarks(defaults).isEmpty)  // the mark goes as soon as it is asked for
    try await waitFor("done") { m.state["e1"] == .done }
    #expect(await files.localURL(for: eps[0]) != nil)
    // It is an ordinary story again: removing and resuming no longer treat it specially.
    await m.remove(episodeId: "e2")
    #expect(await m.resumeIfIncomplete("c1", index: makeIndex(eps)) == false)
  }

  @Test func downloadEverythingBringsBackRemovedStories() async throws {
    let defaults = freshDefaults()
    let (m, files, eps, _) = try await twoStoriesOneRemoved(defaults: defaults)
    #expect(removedMarks(defaults) == ["e1"])
    m.downloadEverything(index: makeIndex(eps))
    #expect(removedMarks(defaults).isEmpty)
    try await waitFor("done") { m.state["e1"] == .done }
    #expect(await files.localURL(for: eps[0]) != nil)
  }

  // MARK: The collection pass follows the same retry rules

  @Test func resumingACollectionDoesNotRefetchABadChecksumOrAStorageFailure() async throws {
    let good = body("good")
    let e = episode("e1", order: 1, body: good)
    DownloadStub.reset(["/audio/e1.m4a": [body("bad1"), body("bad2")]])
    let (m, _) = makeSingle()
    m.download(episodes: [e], priority: .normal)
    try await waitFor("failed") { m.state["e1"] == .failed("checksum") }
    #expect(DownloadStub.snapshot().hits["/audio/e1.m4a"] == 2)

    await DownloadResumer(downloads: m).resume(index: makeIndex([e]))
    try await Task.sleep(for: .milliseconds(150))
    #expect(DownloadStub.snapshot().hits["/audio/e1.m4a"] == 2)
  }

  @Test func resumingACollectionDoesNotRefetchAStorageFailureInTheSameLaunch() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies)
    let (m, files) = makeSingle()
    try FileManager.default.removeItem(at: files.root.appendingPathComponent("Staging"))
    m.download(episodes: eps, priority: .normal)
    try await waitFor("failed") { m.state["e1"] == .failed("storage") }
    try FileManager.default.createDirectory(
      at: files.root.appendingPathComponent("Staging"), withIntermediateDirectories: true)

    await DownloadResumer(downloads: m).resume(index: makeIndex(eps))
    try await Task.sleep(for: .milliseconds(150))
    #expect(DownloadStub.snapshot().hits["/audio/e1.m4a"] == 1)
  }

  @Test func aBlockedOrRemovedStoryDoesNotMakeTheCollectionLookIncomplete() async throws {
    let good = body("good")
    let other = body("other")
    let e1 = episode("e1", order: 1, body: good)
    let e2 = episode("e2", order: 2, body: other)
    DownloadStub.reset([
      "/audio/e1.m4a": [body("bad1"), body("bad2")],
      "/audio/e2.m4a": [other],
    ])
    let (m, _) = makeSingle()
    m.download(episodes: [e1], priority: .normal)
    try await waitFor("failed") { m.state["e1"] == .failed("checksum") }
    #expect(await m.resumeIfIncomplete("c1", index: makeIndex([e1, e2])) == false)  // nothing else

    DownloadStub.reset(["/audio/e2.m4a": [other]])
    m.download(episodes: [e2], priority: .normal)
    try await waitFor("e2 done") { m.state["e2"] == .done }
    await m.remove(episodeId: "e2")
    DownloadStub.reset(["/audio/e1.m4a": [good], "/audio/e2.m4a": [other]])
    #expect(await m.resumeIfIncomplete("c1", index: makeIndex([e1, e2])) == false)
    try await Task.sleep(for: .milliseconds(100))
    #expect(DownloadStub.snapshot().hits.isEmpty)  // e1 blocked, e2 removed
  }

  // MARK: Races pinned with seams

  @Test func resumingTakesItsPlaceInLineBeforeReadingThePendingList() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset([:])
    let (m, files) = makeSingle()
    m.download(episodes: eps, priority: .normal)
    try await waitFor("failed") { isFailed(m.state["e1"]) }
    DownloadStub.reset(bodies)
    let gate = WriteGate()
    m.afterPendingRead = { await gate.wait() }
    let resuming = Task { await m.resumePending(index: makeIndex(eps)) }
    try await Task.sleep(for: .milliseconds(100))  // it has read e1 and waits
    #expect(await m.remove(episodeId: "e1") == .removed)
    gate.open()
    await resuming.value
    try await Task.sleep(for: .milliseconds(200))
    #expect(await files.localURL(for: eps[0]) == nil)
    #expect(DownloadStub.snapshot().hits.isEmpty)
  }

  @Test func aRemovalDuringTheFileLookupStopsTheRequest() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies)
    let (m, files) = makeSingle()
    let gate = WriteGate()
    m.afterLocalLookup = { _ in await gate.wait() }
    m.download(episodes: eps, priority: .normal)
    try await Task.sleep(for: .milliseconds(100))  // the request waits, holding a stale answer
    #expect(await m.remove(episodeId: "e1") == .removed)
    gate.open()
    try await Task.sleep(for: .milliseconds(250))
    #expect(m.state["e1"] == nil)
    #expect(DownloadStub.snapshot().hits.isEmpty)
    #expect(await files.pendingDownloads().isEmpty)
  }

  @Test func aStoryRemovedWhileALaterStoryOfTheSameRequestIsLookedUpIsNotFetched() async throws {
    let (eps, bodies) = stories(2)
    DownloadStub.reset(bodies)
    let (m, files) = makeSingle()
    let gate = WriteGate()
    m.afterLocalLookup = { id in if id == "e2" { await gate.wait() } }
    m.download(episodes: eps, priority: .normal)
    try await Task.sleep(for: .milliseconds(100))  // e1 is accepted, e2's lookup waits
    #expect(await m.remove(episodeId: "e1") == .removed)
    gate.open()
    try await waitFor("e2 done") { m.state["e2"] == .done }
    #expect(DownloadStub.snapshot().hits["/audio/e1.m4a"] == nil)
    #expect(m.state["e1"] == nil)
    #expect(await files.localURL(for: eps[0]) == nil)
    #expect(await files.pendingDownloads().isEmpty)
  }

  @Test func aStoryThatStartsPlayingDuringARemovalIsKept() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies)
    let defaults = freshDefaults()
    let (m, files, _) = make(defaults: defaults)
    m.download(episodes: eps, priority: .normal)
    try await waitFor("done") { m.state["e1"] == .done }
    var asked = 0
    m.isInUse = { _ in
      asked += 1
      return asked > 1  // free at the start of the removal, playing by the end of it
    }
    #expect(await m.remove(episodeId: "e1") == .inUse)
    #expect(await files.localURL(for: eps[0]) != nil)
    #expect(m.state["e1"] == .done)
    #expect(removedMarks(defaults).isEmpty)  // our own mark is taken back
    m.isInUse = { _ in false }
    #expect(await m.resumeIfIncomplete("c1", index: makeIndex(eps)) == false)
    #expect(await m.remove(episodeId: "e1") == .removed)
    #expect(removedMarks(defaults) == ["e1"])
  }

  @Test func aStoryStillDownloadingWhenItStartsPlayingIsStillRemoved() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies, delay: 0.3)
    let defaults = freshDefaults()
    let (m, files, _) = make(defaults: defaults)
    m.download(episodes: eps, priority: .normal)
    try await waitFor("downloading") {
      if case .downloading = m.state["e1"] { true } else { false }
    }
    var asked = 0
    m.isInUse = { _ in
      asked += 1
      return asked > 1
    }
    #expect(await m.remove(episodeId: "e1") == .removed)  // no file to keep: the removal completes
    try await Task.sleep(for: .milliseconds(400))
    #expect(await files.localURL(for: eps[0]) == nil)
    #expect(removedMarks(defaults) == ["e1"])
  }

  // MARK: Marks and the pending list

  @Test func resumingPendingForgetsMarkedStoriesAndMarksOfStoriesThatLeftTheCatalog() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies)
    let defaults = freshDefaults()
    let marks = RemovedCollections(defaults: defaults, key: RemovedCollections.storiesKey)
    marks.insert("e1")  // removed on purpose...
    marks.insert("left-the-catalog")
    let (m, files, _) = make(defaults: defaults)
    await files.markPending([DownloadDescriptor(eps[0])])  // ...but a record outlived the removal
    await m.resumePending(index: makeIndex(eps))
    try await Task.sleep(for: .milliseconds(150))
    #expect(DownloadStub.snapshot().hits.isEmpty)
    #expect(await files.pendingDownloads().isEmpty)
    #expect(removedMarks(defaults) == ["e1"])  // the other mark has nothing left to guard
  }

  @Test func aRunningDownloadOfARemovedStoryIsCancelledWhenAdopted() async throws {
    let data = body("x")
    let e = episode("e1", order: 1, body: data)
    DownloadStub.reset(["/audio/e1.m4a": [data]], delay: 0.3)
    let defaults = freshDefaults()
    let marks = RemovedCollections(defaults: defaults, key: RemovedCollections.storiesKey)
    marks.insert("e1")
    let (m, files, _) = make(defaults: defaults)
    let task = m.session.downloadTask(
      with: URL(string: "https://cdn.example.com/audio/e1.m4a")!)
    task.taskDescription = DownloadDescriptor(e).json
    task.resume()
    await m.adoptExistingTasks()
    #expect(m.state["e1"] == nil)
    try await waitFor("cancelled") { task.state == .completed }
    try await Task.sleep(for: .milliseconds(400))
    #expect(await files.localURL(for: e) == nil)
  }

  // MARK: Wi-Fi only requests

  @Test func requestsFollowTheCellularSetting() async throws {
    let (eps, bodies) = stories(2)
    DownloadStub.reset(bodies)
    let (m, _) = makeSingle()
    m.download(episodes: [eps[0]], priority: .normal)
    try await waitFor("e1") { m.state["e1"] == .done }
    #expect(DownloadStub.access(of: "/audio/e1.m4a")?.cellular == false)
    #expect(DownloadStub.access(of: "/audio/e1.m4a")?.expensive == false)

    m.allowCellular = true
    m.download(episodes: [eps[1]], priority: .normal)
    try await waitFor("e2") { m.state["e2"] == .done }
    #expect(DownloadStub.access(of: "/audio/e2.m4a")?.cellular == true)
    #expect(DownloadStub.access(of: "/audio/e2.m4a")?.expensive == true)
  }

  // MARK: Pending file

  @Test func aPendingListSavedWithoutShasStillLoads() async throws {
    let root = tempDir().appendingPathComponent("Audio")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data(#"[{"episodeId":"e1","failure":"checksum"},{"episodeId":"e2"}]"#.utf8)
      .write(to: root.appendingPathComponent("pending.json"))
    let store = FileStore(root: root)
    #expect(
      await store.pendingDownloads()
        == [
          PendingDownload(episodeId: "e1", sha256: "", failure: "checksum"),
          PendingDownload(episodeId: "e2", sha256: "", failure: nil),
        ])
  }

  @Test func pendingSurvivesANewFileStoreAndTheSweep() async throws {
    let root = tempDir().appendingPathComponent("Audio")
    let a = FileStore(root: root)
    let d1 = DownloadDescriptor(episode("e1", order: 1, body: body("one")))
    let d2 = DownloadDescriptor(episode("e2", order: 2, body: body("two")))
    await a.markPending([d1, d2])
    await a.recordFailure(episodeId: "e2", message: "network")
    let b = FileStore(root: root)
    _ = await b.usage()  // runs the sweep
    #expect(
      await b.pendingDownloads()
        == [
          PendingDownload(episodeId: "e1", sha256: d1.sha256, failure: nil),
          PendingDownload(episodeId: "e2", sha256: d2.sha256, failure: "network"),
        ])
    var d2New = d2
    d2New.sha256 = String(repeating: "a", count: 64)
    await b.markPending([d2New])  // queued again: the old failure is forgotten, the sha is new
    #expect(
      await b.pendingDownloads().last
        == PendingDownload(episodeId: "e2", sha256: d2New.sha256, failure: nil))
    await b.recordFailure(episodeId: "gone", message: "x")  // never queued: not added
    #expect(await b.pendingDownloads().count == 2)
  }
}

/// Automatic downloads (#73): the non-clearing path, the retry rules and the cellular switch.
extension DownloadManagerTests {
  private func marks(_ defaults: UserDefaults) -> RemovedCollections {
    RemovedCollections(defaults: defaults, key: RemovedCollections.storiesKey)
  }

  // MARK: The automatic request

  @Test func anAutomaticRequestSkipsAStoryTheUserRemovedAndKeepsTheMark() async throws {
    let (eps, bodies) = stories(3)
    DownloadStub.reset(bodies)
    let defaults = freshDefaults()
    marks(defaults).insert("e2")
    let (m, _, _) = make(defaults: defaults)
    await m.downloadAutomatically(episodes: eps)
    try await waitFor("done") { m.state["e1"] == .done && m.state["e3"] == .done }
    #expect(DownloadStub.snapshot().hits["/audio/e2.m4a"] == nil)
    #expect(m.state["e2"] == nil)
    #expect(removedMarks(defaults) == ["e2"])  // `download(episodes:)` would have cleared it
  }

  @Test func anAutomaticRequestLeavesARemovedCollectionRemoved() async throws {
    let (eps, bodies) = stories(2)
    DownloadStub.reset(bodies)
    let defaults = freshDefaults()
    RemovedCollections(defaults: defaults).insert("c1")
    let (m, _, _) = make(defaults: defaults)
    await m.downloadAutomatically(episodes: [eps[0]])  // a story about to be heard wins...
    try await waitFor("done") { m.state["e1"] == .done }
    #expect(RemovedCollections(defaults: defaults).ids == ["c1"])  // ...the rest stays removed
    #expect(await m.resumeIfIncomplete("c1", index: makeIndex(eps)) == false)
    try await Task.sleep(for: .milliseconds(100))
    #expect(DownloadStub.snapshot().hits["/audio/e2.m4a"] == nil)
  }

  @Test func anAutomaticRequestQueuesStoriesAheadOfWhatIsWaiting() async throws {
    let (eps, bodies) = stories(5)
    DownloadStub.reset(bodies, delay: 0.1)
    let (m, _) = makeSingle()
    m.download(episodes: Array(eps.prefix(4)), priority: .normal)
    try await Task.sleep(for: .milliseconds(30))  // e1, e2 running; e3, e4 queued
    await m.downloadAutomatically(episodes: [eps[4]])
    try await waitFor("done") { eps.allSatisfy { m.state[$0.id] == .done } }
    let order = DownloadStub.snapshot().order
    let i5 = try #require(order.firstIndex(of: "/audio/e5.m4a"))
    #expect(i5 < order.firstIndex(of: "/audio/e3.m4a")!)
  }

  @Test func anAutomaticRequestDoesNotRefetchABadChecksumUntilTheShaChanges() async throws {
    let good = body("good")
    let e = episode("e1", order: 1, body: good)
    DownloadStub.reset(["/audio/e1.m4a": [body("bad1"), body("bad2")]])
    let (m, _) = makeSingle()
    m.download(episodes: [e], priority: .normal)
    try await waitFor("failed") { m.state["e1"] == .failed("checksum") }
    await m.downloadAutomatically(episodes: [e])
    await m.downloadAutomatically(episodes: [e])
    try await Task.sleep(for: .milliseconds(150))
    #expect(DownloadStub.snapshot().hits["/audio/e1.m4a"] == 2)

    let fixed = body("fixed")
    DownloadStub.reset(["/audio/e1.m4a": [fixed]])
    await m.downloadAutomatically(episodes: [episode("e1", order: 1, body: fixed)])
    try await waitFor("done") { m.state["e1"] == .done }
  }

  @Test func anAutomaticRequestRetriesANetworkFailure() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset([:])
    let (m, _) = makeSingle()
    await m.downloadAutomatically(episodes: eps)
    try await waitFor("failed") { isFailed(m.state["e1"]) }
    DownloadStub.reset(bodies)
    await m.downloadAutomatically(episodes: eps)
    try await waitFor("done") { m.state["e1"] == .done }
  }

  // MARK: Hardening from the single-download review

  @Test func anEmptyCatalogDoesNotWipeTheMarksOrThePendingList() async throws {
    let (eps, _) = stories(1)
    let defaults = freshDefaults()
    marks(defaults).insert("e9")
    let (m, files, _) = make(defaults: defaults)
    await files.markPending([DownloadDescriptor(eps[0])])
    await m.resumePending(index: makeIndex([]))
    #expect(removedMarks(defaults) == ["e9"])
    #expect(await files.pendingDownloads().map(\.episodeId) == ["e1"])
  }

  @Test func aStoryRemovedWhileTheAppWasDeadIsNotInstalledWhenItsDownloadIsDelivered() async throws
  {
    let data = body("late")
    let e = episode("e1", order: 1, body: data)
    DownloadStub.reset([:])
    let defaults = freshDefaults()
    marks(defaults).insert("e1")
    let (m, files, _) = make(defaults: defaults)
    let delegate = try #require(m.sessionDelegate)
    let task = m.session.downloadTask(with: URL(string: "https://cdn.example.com/audio/e1.m4a")!)
    task.taskDescription = DownloadDescriptor(e).json
    let tmp = tempDir()
    try data.write(to: tmp)
    delegate.urlSession(m.session, downloadTask: task, didFinishDownloadingTo: tmp)
    try await Task.sleep(for: .milliseconds(200))
    #expect(m.state["e1"] != .done)
    #expect(await files.localURL(for: e) == nil)
    #expect(await files.usage() == 0)
  }

  @Test func theRollbackOfARemovalKeepsAMarkTheStoryAlreadyHad() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies)
    let defaults = freshDefaults()
    let shared = marks(defaults)
    let (m, files, _) = make(defaults: defaults, removedStories: shared)
    m.download(episodes: eps, priority: .normal)
    try await waitFor("done") { m.state["e1"] == .done }
    shared.insert("e1")  // marked before this removal started
    var asked = 0
    m.isInUse = { _ in
      asked += 1
      return asked > 1  // free at the start of the removal, playing by the end of it
    }
    #expect(await m.remove(episodeId: "e1") == .inUse)
    #expect(await files.localURL(for: eps[0]) != nil)
    #expect(removedMarks(defaults) == ["e1"])  // not ours to take back
  }

  // MARK: Free space

  @Test func aStorageFailureIsRetriedOnceFreeSpaceHasGrownByTheStorySize() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies)
    let (m, files) = makeSingle()
    var free: Int64 = 100
    m.freeSpace = { free }
    try FileManager.default.removeItem(at: files.root.appendingPathComponent("Staging"))
    m.download(episodes: eps, priority: .normal)
    try await waitFor("failed") { m.state["e1"] == .failed("storage") }
    try FileManager.default.createDirectory(
      at: files.root.appendingPathComponent("Staging"), withIntermediateDirectories: true)

    free = 100 + eps[0].sizeBytes - 1  // not enough more yet
    await m.resumePending(index: makeIndex(eps))
    try await Task.sleep(for: .milliseconds(150))
    #expect(DownloadStub.snapshot().hits["/audio/e1.m4a"] == 1)

    free = 100 + eps[0].sizeBytes
    await m.resumePending(index: makeIndex(eps))
    try await waitFor("done") { m.state["e1"] == .done }
    #expect(DownloadStub.snapshot().hits["/audio/e1.m4a"] == 2)
  }

  @Test func anAutomaticRequestFollowsTheSameStorageRule() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies)
    let (m, files) = makeSingle()
    var free: Int64 = 100
    m.freeSpace = { free }
    try FileManager.default.removeItem(at: files.root.appendingPathComponent("Staging"))
    m.download(episodes: eps, priority: .normal)
    try await waitFor("failed") { m.state["e1"] == .failed("storage") }
    try FileManager.default.createDirectory(
      at: files.root.appendingPathComponent("Staging"), withIntermediateDirectories: true)
    await m.downloadAutomatically(episodes: eps)
    try await Task.sleep(for: .milliseconds(150))
    #expect(DownloadStub.snapshot().hits["/audio/e1.m4a"] == 1)
    free += 1_000
    await m.downloadAutomatically(episodes: eps)
    try await waitFor("done") { m.state["e1"] == .done }
  }

  // MARK: Cellular switch

  @Test func turningCellularOnRestartsAWiFiOnlyDownloadThatIsRunning() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies, delay: 0.3)
    let (m, files) = makeSingle()
    m.download(episodes: eps, priority: .normal)
    try await waitFor("downloading") {
      if case .downloading = m.state["e1"] { true } else { false }
    }
    #expect(DownloadStub.access(of: "/audio/e1.m4a")?.cellular == false)

    m.allowCellular = true
    try await waitFor("done") { m.state["e1"] == .done }
    #expect(DownloadStub.snapshot().hits["/audio/e1.m4a"] == 2)
    #expect(DownloadStub.access(of: "/audio/e1.m4a")?.cellular == true)  // the second request
    #expect(await files.localURL(for: eps[0]) != nil)
  }

  @Test func turningCellularOffStopsADownloadRunningOverCellularUntilWiFi() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies, delay: 0.3)
    let (m, _) = makeSingle()
    var link = DownloadLink.cellular
    m.link = { link }
    m.allowCellular = true
    m.download(episodes: eps, priority: .normal)
    try await waitFor("downloading") {
      if case .downloading = m.state["e1"] { true } else { false }
    }

    m.allowCellular = false
    #expect(m.state["e1"] == .queued)  // not started again over cellular
    try await Task.sleep(for: .milliseconds(400))
    #expect(DownloadStub.snapshot().hits["/audio/e1.m4a"] == 1)
    #expect(m.state["e1"] == .queued)

    link = .wifi
    m.networkChanged()
    try await waitFor("done") { m.state["e1"] == .done }
    #expect(DownloadStub.access(of: "/audio/e1.m4a")?.cellular == false)
  }

  @Test func aDownloadThatMatchesTheNewCellularSettingIsLeftRunning() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies, delay: 0.2)
    let (m, _) = makeSingle()
    m.allowCellular = true
    m.download(episodes: eps, priority: .normal)
    try await waitFor("downloading") {
      if case .downloading = m.state["e1"] { true } else { false }
    }
    m.allowCellular = true  // no change
    try await waitFor("done") { m.state["e1"] == .done }
    #expect(DownloadStub.snapshot().hits["/audio/e1.m4a"] == 1)
  }

  // MARK: Taking automatic downloads back

  private func pendingIds(_ files: FileStore) async -> [String] {
    await files.pendingDownloads().map(\.episodeId)
  }

  /// A manager that is offline: whatever is asked for waits queued.
  private func makeOffline() -> (DownloadManager, FileStore, link: LinkBox) {
    let (m, files) = makeSingle()
    let box = LinkBox()
    m.link = { box.link }
    return (m, files, box)
  }

  @Test func automaticStoriesStillWaitingAreDroppedWhenTheyAreNoLongerWanted() async throws {
    let (eps, bodies) = stories(3)
    DownloadStub.reset(bodies)
    let (m, files, link) = makeOffline()
    await m.downloadAutomatically(episodes: eps)
    try await waitFor("queued") { eps.allSatisfy { m.state[$0.id] == .queued } }

    await m.reconcileAutomatic(keeping: [], stopRunning: true)
    #expect(eps.allSatisfy { m.state[$0.id] == nil })
    #expect(await pendingIds(files).isEmpty)

    link.link = .wifi
    m.networkChanged()
    try await Task.sleep(for: .milliseconds(150))
    #expect(DownloadStub.snapshot().hits.isEmpty)  // nothing came back
  }

  @Test func theQueueKeepsOnlyTheStoriesStillInTheWindow() async throws {
    let (eps, bodies) = stories(6)
    DownloadStub.reset(bodies)
    let (m, files, _) = makeOffline()
    await m.downloadAutomatically(episodes: Array(eps.prefix(3)))
    try await waitFor("queued") { eps.prefix(3).allSatisfy { m.state[$0.id] == .queued } }
    await m.reconcileAutomatic(keeping: ["e4", "e5", "e6"], stopRunning: false)
    await m.downloadAutomatically(episodes: Array(eps.suffix(3)))
    try await waitFor("queued") { eps.suffix(3).allSatisfy { m.state[$0.id] == .queued } }
    #expect(eps.prefix(3).allSatisfy { m.state[$0.id] == nil })
    #expect(await pendingIds(files) == ["e4", "e5", "e6"])
  }

  @Test func storiesTheUserAskedForAreNeverTakenBack() async throws {
    let (eps, bodies) = stories(2)
    DownloadStub.reset(bodies)
    let (m, files, _) = makeOffline()
    m.download(episodes: [eps[0]], priority: .normal)
    await m.downloadAutomatically(episodes: [eps[1]])
    try await waitFor("queued") { eps.allSatisfy { m.state[$0.id] == .queued } }

    await m.reconcileAutomatic(keeping: [], stopRunning: true)
    #expect(m.state["e1"] == .queued)
    #expect(m.state["e2"] == nil)
    #expect(await pendingIds(files) == ["e1"])
  }

  @Test func askingForAStoryTheAutomaticDownloaderQueuedMakesItTheUsers() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies)
    let (m, files, link) = makeOffline()
    await m.downloadAutomatically(episodes: eps)
    try await waitFor("queued") { m.state["e1"] == .queued }
    #expect(await files.pendingDownloads().first?.automatic == true)

    m.download(episodes: eps, priority: .normal)  // "Download everything", a tap on a story
    try await waitUntil("promoted") { await files.pendingDownloads().first?.automatic == false }
    await m.reconcileAutomatic(keeping: [], stopRunning: true)
    #expect(m.state["e1"] == .queued)
    #expect(m.automaticBytesRemaining == 0)

    link.link = .wifi
    m.networkChanged()
    try await waitFor("done") { m.state["e1"] == .done }
  }

  @Test func askingForARunningAutomaticStoryMakesItTheUsersToo() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies, delay: 0.3)
    let (m, _) = makeSingle()
    await m.downloadAutomatically(episodes: eps)
    try await waitFor("downloading") {
      if case .downloading = m.state["e1"] { true } else { false }
    }
    m.download(episodes: eps, priority: .normal)
    try await Task.sleep(for: .milliseconds(30))
    await m.reconcileAutomatic(keeping: [], stopRunning: true)
    try await waitFor("done") { m.state["e1"] == .done }
  }

  @Test func aRunningAutomaticDownloadThatLeftTheWindowIsLeftToFinish() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies, delay: 0.2)
    let (m, _) = makeSingle()
    await m.downloadAutomatically(episodes: eps)
    try await waitFor("downloading") {
      if case .downloading = m.state["e1"] { true } else { false }
    }
    await m.reconcileAutomatic(keeping: [], stopRunning: false)
    try await waitFor("done") { m.state["e1"] == .done }
  }

  @Test func aRunningAutomaticDownloadIsCancelledWhenAutomaticDownloadsAreBlocked() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies, delay: 0.3)
    let (m, files) = makeSingle()
    await m.downloadAutomatically(episodes: eps)
    try await waitFor("downloading") {
      if case .downloading = m.state["e1"] { true } else { false }
    }
    await m.reconcileAutomatic(keeping: [], stopRunning: true)
    #expect(m.state["e1"] == nil)
    try await Task.sleep(for: .milliseconds(450))
    #expect(await files.localURL(for: eps[0]) == nil)
    #expect(await files.pendingDownloads().isEmpty)

    // It can be fetched again later.
    await m.downloadAutomatically(episodes: eps)
    try await waitFor("done") { m.state["e1"] == .done }
  }

  @Test func theBytesStillToComeOfAutomaticStoriesAreCounted() async throws {
    let (eps, bodies) = stories(2)
    DownloadStub.reset(bodies)
    let (m, _, _) = makeOffline()
    #expect(m.automaticBytesRemaining == 0)
    m.download(episodes: [eps[0]], priority: .normal)  // the user's are not counted
    await m.downloadAutomatically(episodes: [eps[1]])
    try await waitFor("queued") { eps.allSatisfy { m.state[$0.id] == .queued } }
    #expect(m.automaticBytesRemaining == eps[1].sizeBytes)
  }

  @Test func theResumerLeavesAutomaticRecordsToTheAutomaticDownloader() async throws {
    let (eps, bodies) = stories(2)
    DownloadStub.reset(bodies)
    let (first, files, _) = makeOffline()
    first.download(episodes: [eps[0]], priority: .normal)
    await first.downloadAutomatically(episodes: [eps[1]])
    try await waitUntil("saved") { await files.pendingDownloads().count == 2 }

    let (relaunched, _) = makeSingle(files: files)  // the next launch
    await relaunched.resumePending(index: makeIndex(eps))
    try await waitFor("e1") { relaunched.state["e1"] == .done }
    try await Task.sleep(for: .milliseconds(150))
    #expect(DownloadStub.snapshot().hits["/audio/e2.m4a"] == nil)  // not the resumer's

    // The automatic downloader no longer wants it: the record goes.
    await relaunched.reconcileAutomatic(keeping: [], stopRunning: false)
    #expect(await pendingIds(files).isEmpty)
  }

  @Test func aTaskFromAnEarlierLaunchForAnAutomaticStoryIsCancelledWhenBlocked() async throws {
    let data = body("x")
    let e = episode("e1", order: 1, body: data)
    DownloadStub.reset(["/audio/e1.m4a": [data]], delay: 0.3)
    let (m, files, _) = make()
    await files.markPending([DownloadDescriptor(e)], automatic: true)
    let task = m.session.downloadTask(
      with: URL(string: "https://cdn.example.com/audio/e1.m4a")!)
    task.taskDescription = DownloadDescriptor(e).json
    task.resume()
    await m.adoptExistingTasks()
    #expect(m.state["e1"] == .downloading(0))
    await m.reconcileAutomatic(keeping: [], stopRunning: true)
    #expect(m.state["e1"] == nil)
    try await waitFor("cancelled") { task.state == .completed }
  }

  // MARK: Cellular switch, tasks from an earlier launch

  @Test func anAdoptedTaskMadeUnderTheOtherCellularSettingIsStoppedAndFetchedAgain() async throws {
    let data = body("adopted")
    let e = episode("e1", order: 1, body: data)
    DownloadStub.reset(["/audio/e1.m4a": [data]], delay: 0.4)
    let (m, files, _) = make()
    await files.markPending([DownloadDescriptor(e)])
    var request = URLRequest(url: URL(string: "https://cdn.example.com/audio/e1.m4a")!)
    request.allowsCellularAccess = false
    request.allowsExpensiveNetworkAccess = false
    let task = m.session.downloadTask(with: request)
    task.taskDescription = DownloadDescriptor(e).json
    task.resume()
    await m.adoptExistingTasks()
    #expect(m.state["e1"] == .downloading(0))

    m.allowCellular = true
    try await waitFor("stopped") { task.state == .completed || task.state == .canceling }
    #expect(m.state["e1"] == nil)
    await m.resumePending(index: makeIndex([e]))  // the record is still there
    try await waitFor("done") { m.state["e1"] == .done }
    #expect(DownloadStub.access(of: "/audio/e1.m4a")?.cellular == true)
  }

  @Test func automaticDownloadsRespectLowDataMode() async throws {
    let (eps, bodies) = stories(2)
    DownloadStub.reset(bodies)
    let (m, _) = makeSingle()
    await m.downloadAutomatically(episodes: [eps[0]])
    m.download(episodes: [eps[1]], priority: .normal)
    try await waitFor("done") { eps.allSatisfy { m.state[$0.id] == .done } }
    #expect(DownloadStub.access(of: "/audio/e1.m4a")?.constrained == false)
    #expect(DownloadStub.access(of: "/audio/e2.m4a")?.constrained == true)
  }
}

/// A switchable connection for `DownloadManager.link`.
@MainActor final class LinkBox {
  var link = DownloadLink.offline
}

extension DownloadManagerTests {
  // MARK: The automatic downloader on a real manager

  @MainActor private final class Device {
    var lowPower = false
    var available: Int64 = 100_000_000_000
    var total: Int64 = 200_000_000_000
  }

  private func makeAuto(
    _ eps: [Episode], manager m: DownloadManager, files: FileStore, device: Device
  ) async throws -> (AutoDownloader, InMemoryFamilyStore) {
    let store = InMemoryFamilyStore()
    try await store.upsert(
      Profile(
        id: "ivy", name: "Ivy", avatar: Avatar(symbol: "star", colorHex: "#FFFFFF"), sortOrder: 0,
        updatedAt: Date(timeIntervalSince1970: 1), deviceId: "d", deleted: false))
    let index = makeIndex(eps)
    let auto = AutoDownloader(
      queue: m, files: files, store: store, defaults: freshDefaults(), index: { index },
      isLowPowerMode: { device.lowPower },
      space: { VolumeSpace(available: device.available, total: device.total) },
      log: { _ in })
    auto.syncFinished()
    try await waitUntil("the first run") { !auto.isBusy }
    return (auto, store)
  }

  @Test func switchingOffAndLowPowerModeLeaveNothingToStartWhenWiFiArrives() async throws {
    let (eps, bodies) = stories(6)
    DownloadStub.reset(bodies)
    for lowPowerInstead in [false, true] {
      let (m, files, link) = makeOffline()
      let device = Device()
      let (auto, _) = try await makeAuto(eps, manager: m, files: files, device: device)
      try await waitFor("queued") { ["e1", "e2", "e3"].allSatisfy { m.state[$0] == .queued } }

      if lowPowerInstead {
        device.lowPower = true
      } else {
        auto.isEnabled = false
      }
      await auto.run()
      try await waitUntil("idle") { !auto.isBusy }
      #expect(["e1", "e2", "e3"].allSatisfy { m.state[$0] == nil })

      link.link = .wifi
      m.networkChanged()
      try await Task.sleep(for: .milliseconds(150))
      #expect(DownloadStub.snapshot().hits.isEmpty)
      #expect(await files.pendingDownloads().isEmpty)
    }
  }

  @Test func theQueueDoesNotGrowPastTheWindowAsThePlaceMoves() async throws {
    let (eps, bodies) = stories(8)
    DownloadStub.reset(bodies)
    let (m, files, _) = makeOffline()
    let (auto, store) = try await makeAuto(eps, manager: m, files: files, device: Device())
    try await waitFor("queued") { ["e1", "e2", "e3"].allSatisfy { m.state[$0] == .queued } }

    try await store.upsert(
      ProfileState(
        profileId: "ivy", lastEpisodeId: "e4", updatedAt: Date(timeIntervalSince1970: 9),
        deviceId: "d"))
    await auto.run()
    try await waitFor("moved") { ["e4", "e5", "e6"].allSatisfy { m.state[$0] == .queued } }
    #expect(["e1", "e2", "e3"].allSatisfy { m.state[$0] == nil })
    #expect(await pendingIds(files) == ["e4", "e5", "e6"])
  }

  @Test func whatIsAlreadyQueuedCountsWhenTheWindowGrows() async throws {
    // Four stories of 400 MB: 1.2 GB queued fits with 2.5 GB free (1.3 GB would be left), but
    // the fourth makes it 1.6 GB (0.9 GB left, under the 1 GB floor): all of it is taken back.
    let (small, _) = stories(4)
    let eps = small.map { e -> Episode in
      var big = e
      big.sizeBytes = 400_000_000
      return big
    }
    let (m, files, _) = makeOffline()
    let device = Device()
    device.available = 2_500_000_000
    device.total = 8_000_000_000
    let (auto, _) = try await makeAuto(eps, manager: m, files: files, device: device)
    try await waitFor("queued") { ["e1", "e2", "e3"].allSatisfy { m.state[$0] == .queued } }

    auto.window = 4
    try await waitUntil("idle") { !auto.isBusy }
    #expect(["e1", "e2", "e3", "e4"].allSatisfy { m.state[$0] == nil })
    #expect(auto.status == .notEnoughSpace)
  }

  // MARK: The user's downloads stay the user's

  @Test func anAutomaticRequestNeverTakesOverAUsersFailedDownload() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset([:])  // the user's download fails
    let (m, files, link) = makeOffline()
    link.link = .wifi
    m.download(episodes: eps, priority: .normal)
    try await waitFor("failed") { isFailed(m.state["e1"]) }
    #expect(await files.pendingDownloads().first?.automatic == false)

    link.link = .offline
    await m.downloadAutomatically(episodes: eps)  // the story is in the plan too
    try await waitFor("queued") { m.state["e1"] == .queued }
    try await waitUntil("recorded") { await files.pendingDownloads().first?.sha256 != nil }
    #expect(await files.pendingDownloads().first?.automatic == false)
    #expect(m.automaticBytesRemaining == 0)

    await m.reconcileAutomatic(keeping: [], stopRunning: true)  // switched off, low power...
    #expect(m.state["e1"] == .queued)
    #expect(await pendingIds(files) == ["e1"])

    DownloadStub.reset(bodies)
    await m.resumePending(index: makeIndex(eps))
    link.link = .wifi
    m.networkChanged()
    try await waitFor("done") { m.state["e1"] == .done }
  }

  @Test func theRecordOfAUserStaysTheirsWhateverAnAutomaticRequestSays() async throws {
    let (eps, _) = stories(1)
    let (_, files, _) = makeOffline()
    let d = DownloadDescriptor(eps[0])
    await files.markPending([d])
    await files.markPending([d], automatic: true)
    #expect(await files.pendingDownloads().first?.automatic == false)
    await files.clearPending(["e1"])
    await files.markPending([d], automatic: true)
    await files.markPending([d])  // the user asks later: it is theirs
    #expect(await files.pendingDownloads().first?.automatic == false)
  }

  @Test func takingBackAnAutomaticStoryDoesNotDiscardARequestWaitingForItsTurn() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies)
    let (m, files, link) = makeOffline()
    await m.downloadAutomatically(episodes: eps)
    try await waitFor("queued") { m.state["e1"] == .queued }
    let gate = WriteGate()
    m.afterLocalLookup = { _ in await gate.wait() }
    m.download(episodes: eps, priority: .normal)  // asked for; waits at its file lookup
    try await Task.sleep(for: .milliseconds(100))

    await m.reconcileAutomatic(keeping: [], stopRunning: true)  // takes the automatic one back
    #expect(m.state["e1"] == nil)
    gate.open()
    try await waitFor("asked again") { m.state["e1"] == .queued }
    try await waitUntil("recorded") { await files.pendingDownloads().first?.automatic == false }

    link.link = .wifi
    m.networkChanged()
    try await waitFor("done") { m.state["e1"] == .done }
  }

  @Test func aPromotionWhoseWriteHasNotLandedIsNotTakenBackByItsOldRecord() async throws {
    let (eps, bodies) = stories(1)
    DownloadStub.reset(bodies)
    let (m, files, link) = makeOffline()
    m.download(episodes: eps, priority: .normal)
    try await waitFor("queued") { m.state["e1"] == .queued }
    try await waitUntil("recorded") { await files.pendingDownloads().count == 1 }
    // The record on disk still says "automatic": the write that made it the user's is not there.
    await files.clearPending(["e1"])
    await files.markPending([DownloadDescriptor(eps[0])], automatic: true)

    await m.reconcileAutomatic(keeping: [], stopRunning: true)
    #expect(m.state["e1"] == .queued)
    #expect(await pendingIds(files) == ["e1"])

    link.link = .wifi
    m.networkChanged()
    try await waitFor("done") { m.state["e1"] == .done }
  }

  // MARK: Low Data Mode

  @Test func automaticDownloadsWaitOnAConstrainedConnectionAndTheUsersGoAhead() async throws {
    let (eps, bodies) = stories(3)
    DownloadStub.reset(bodies)
    let (m, _, link) = makeOffline()
    link.link = .wifi
    var constrained = true
    m.isConstrained = { constrained }
    await m.downloadAutomatically(episodes: [eps[0], eps[1]])
    m.download(episodes: [eps[2]], priority: .normal)
    try await waitFor("the user's story") { m.state["e3"] == .done }
    #expect(m.state["e1"] == .queued)  // not holding a slot at 0%
    #expect(m.state["e2"] == .queued)
    #expect(DownloadStub.snapshot().hits["/audio/e1.m4a"] == nil)

    constrained = false
    m.networkChanged()
    try await waitFor("the rest") { eps.allSatisfy { m.state[$0.id] == .done } }
  }

  // MARK: An adopted task stopped for the cellular switch is fetched again at once

  @Test func aStoppedAdoptedTaskIsQueuedAgainWithoutWaitingForTheNextForeground() async throws {
    let data = body("adopted")
    let e = episode("e1", order: 1, body: data)
    DownloadStub.reset(["/audio/e1.m4a": [data]], delay: 0.4)
    let (m, files, _) = make()
    await files.markPending([DownloadDescriptor(e)])
    var request = URLRequest(url: URL(string: "https://cdn.example.com/audio/e1.m4a")!)
    request.allowsCellularAccess = false
    request.allowsExpensiveNetworkAccess = false
    let task = m.session.downloadTask(with: request)
    task.taskDescription = DownloadDescriptor(e).json
    task.resume()
    await m.adoptExistingTasks()
    await m.resumePending(index: makeIndex([e]))  // the launch's resume: the task is running
    try await Task.sleep(for: .milliseconds(100))  // its request has been looked at and skipped

    m.allowCellular = true
    try await waitFor("done") { m.state["e1"] == .done }
    #expect(DownloadStub.access(of: "/audio/e1.m4a")?.cellular == true)
  }
}
