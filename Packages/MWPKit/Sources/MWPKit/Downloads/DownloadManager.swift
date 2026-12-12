import Foundation
import MWPCore
import Observation
import os

public enum DownloadState: Sendable, Equatable {
  case queued
  case downloading(Double)
  case done
  case failed(String)
}

/// How urgently `DownloadManager.download(episodes:priority:)` fetches its stories.
public enum DownloadPriority: Sendable {
  /// Ahead of everything waiting (a story about to be heard).
  case high
  /// Behind everything waiting.
  case normal
}

/// What `DownloadManager.remove(episodeId:)` did.
public enum RemoveOutcome: Sendable, Equatable {
  case removed
  /// The story is playing from its file, so nothing was touched.
  case inUse
}

/// The connection downloads would use right now.
public enum DownloadLink: Sendable, Equatable {
  case offline
  case wifi
  case cellular
}

/// Events forwarded from the URLSession delegate (any thread) to the manager (main actor).
/// Each carries the task's self-describing descriptor, so no in-memory state is needed to act.
enum DownloadEvent: Sendable {
  case progress(DownloadDescriptor, task: Int, percent: Int)
  case finished(DownloadDescriptor, task: Int, staged: URL)
  case failed(DownloadDescriptor, task: Int, message: String)
  case backgroundEventsDone
}

/// Never log URLs with their query: it carries the shared audio key.
public enum DownloadLog {
  private static let logger = Logger(
    subsystem: "com.stormkiln.magicwoodsplayer", category: "downloads")

  @Sendable public static func system(_ message: String) {
    logger.info("\(message, privacy: .public)")
  }

  public static func redacted(_ url: URL?) -> String {
    guard let url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      return "<url>"
    }
    parts.query = nil
    parts.fragment = nil
    return parts.string ?? "<url>"
  }
}

/// Owns the URLSession delegate callbacks. Background sessions need a delegate (no completion
/// handlers), so this lives apart from the main-actor manager and only forwards events, in order,
/// through a serial stream.
final class DownloadSessionDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
  let events: AsyncStream<DownloadEvent>
  private let continuation: AsyncStream<DownloadEvent>.Continuation
  private let lock = NSLock()
  private var lastPercent: [String: Int] = [:]
  private let stagingURL: @Sendable (String) -> URL

  init(stagingURL: @escaping @Sendable (String) -> URL) {
    self.stagingURL = stagingURL
    (events, continuation) = AsyncStream.makeStream(of: DownloadEvent.self)
  }

  deinit { continuation.finish() }

  private func descriptor(_ task: URLSessionTask) -> DownloadDescriptor? {
    DownloadDescriptor.decode(task.taskDescription)
  }

  func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask,
    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
  ) {
    guard let d = descriptor(downloadTask), totalBytesExpectedToWrite > 0 else { return }
    let percent = Int(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite) * 100)
    let changed = lock.withLock { () -> Bool in
      if lastPercent[d.episodeId] == percent { return false }
      lastPercent[d.episodeId] = percent
      return true
    }
    if changed {
      continuation.yield(.progress(d, task: downloadTask.taskIdentifier, percent: percent))
    }
  }

  func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask,
    didFinishDownloadingTo location: URL
  ) {
    guard let d = descriptor(downloadTask) else { return }
    lock.withLock { lastPercent[d.episodeId] = nil }
    if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode)
    {
      continuation.yield(
        .failed(d, task: downloadTask.taskIdentifier, message: "HTTP \(http.statusCode)"))
      return
    }
    // The temp file disappears when this returns: move it now.
    let staged = stagingURL(d.episodeId)
    do {
      try FileManager.default.moveItem(at: location, to: staged)
      continuation.yield(.finished(d, task: downloadTask.taskIdentifier, staged: staged))
    } catch {
      continuation.yield(.failed(d, task: downloadTask.taskIdentifier, message: "storage"))
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    guard let error, let d = descriptor(task) else { return }
    lock.withLock { lastPercent[d.episodeId] = nil }
    if (error as? URLError)?.code == .cancelled { return }
    let message = (error as? URLError).map { "network (\($0.code.rawValue))" } ?? "network"
    continuation.yield(.failed(d, task: task.taskIdentifier, message: message))
  }

  func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
    continuation.yield(.backgroundEventsDone)
  }
}

/// Downloads audio in the order it was asked for, two at a time, and verifies every file before it
/// is playable.
///
/// Use exactly one instance per process: the background session identifier is process-wide, and
/// two managers would fight over the same tasks.
///
/// Downloads are self-describing (see `DownloadDescriptor`): a finish/fail event is handled from
/// the task alone, so downloads that completed while the app was not running are installed after
/// relaunch, and surviving tasks are re-adopted into the in-flight set.
@MainActor @Observable
public final class DownloadManager: CollectionPrefetcher, DownloadResuming,
  AutoDownloadQueue
{
  public private(set) var state: [String: DownloadState] = [:]
  /// Whether downloads may start over cellular. Turning it on starts what was waiting for Wi-Fi.
  /// Either way, a running download made under the other setting is stopped and queued again, so
  /// the request it runs under matches the switch (a Wi-Fi-only task would otherwise wait for
  /// Wi-Fi for ever, and a cellular one would go on spending mobile data).
  public var allowCellular = false {
    didSet {
      guard allowCellular != oldValue else { return }
      let stale = requeueMismatchedTasks()
      pump()
      Task {
        await cancelTasks(withIdentifiers: stale)
        await stopMismatchedAdoptedTasks()
      }
    }
  }
  /// The connection right now. With `allowCellular` off, nothing starts unless this is `.wifi`;
  /// stories wait in the queue (`.queued`) until `networkChanged()`. The app supplies the real
  /// path; without one, downloads are assumed to be on Wi-Fi.
  @ObservationIgnored public var link: @MainActor () -> DownloadLink = { .wifi }
  /// Whether the connection is constrained (Low Data Mode, on Wi-Fi or cellular). The automatic
  /// downloads wait for it to end, like cellular data; the user's go through.
  @ObservationIgnored public var isConstrained: @MainActor () -> Bool = { false }
  /// Whether the story is playing from its file (the playback engine answers). Such a story is
  /// not removed.
  @ObservationIgnored public var isInUse: @MainActor (String) -> Bool = { _ in false }
  /// Free bytes on the volume the audio is stored on, nil when unknown. A story that failed to
  /// install for lack of room is tried again once this has grown (see `shouldRetry`).
  @ObservationIgnored public var freeSpace: @MainActor () -> Int64? = { nil }

  public static let maxConcurrent = 2
  public static let backgroundIdentifier = "mwp.downloads"

  struct Item {
    var descriptor: DownloadDescriptor
    /// nil for adopted tasks (their URL is unknown), which therefore can't be retried.
    var audioPath: String?
    /// The URLSession task that owns this slot; nil until started. Events from any other task
    /// for the same episode are stale.
    var taskId: Int?
    /// Whether its request was allowed to use cellular data; nil until the request is made.
    var cellular: Bool?
    /// Queued by the automatic downloader (`downloadAutomatically`), not asked for by the user.
    /// Only these are ever taken back (`reconcileAutomatic`); a user's request for the story
    /// makes it the user's.
    var automatic = false
  }

  @ObservationIgnored private let files: FileStore
  @ObservationIgnored private let endpoint: any ContentEndpointProvider
  @ObservationIgnored private let configuration: URLSessionConfiguration
  @ObservationIgnored private let log: @Sendable (String) -> Void
  @ObservationIgnored private let removedCollections: RemovedCollections
  /// Stories the user removed one by one. They stay removed until the user downloads them again
  /// (`download(episodes:)`, "Download everything"): resuming, prefetching and playback leave
  /// them alone, and they still stream.
  @ObservationIgnored private let removedStories: RemovedCollections
  @ObservationIgnored private var _session: URLSession?
  @ObservationIgnored private var delegate: DownloadSessionDelegate?
  @ObservationIgnored private var consumer: Task<Void, Never>?
  @ObservationIgnored private var queue: [Item] = []
  @ObservationIgnored private var inFlight: [String: Item] = [:]
  @ObservationIgnored private var retried: Set<String> = []
  /// The free space (`freeSpace`) when a story last failed to install, so a retry waits for room.
  @ObservationIgnored private var freeAtStorageFailure: [String: Int64] = [:]
  @ObservationIgnored private var adoption: Task<Void, Never>?
  /// The catalog `resumePending` last saw, to fetch again what an adopted task's stop left
  /// behind (`stopMismatchedAdoptedTasks`): adopted tasks have no URL of their own.
  @ObservationIgnored private var lastIndex: CatalogIndex?
  @ObservationIgnored private var chain: Task<Void, Never>?
  /// Writes of `FileStore`'s pending list, in order (see `persist`).
  @ObservationIgnored private var persisting: Task<Void, Never>?
  @ObservationIgnored private var backgroundCompletion: (() -> Void)?
  /// Verify/install work started from finished downloads, keyed by a running counter. The
  /// background completion handler waits for all of it (the app may be suspended right after).
  @ObservationIgnored private var verifies: [Int: Task<Void, Never>] = [:]
  @ObservationIgnored private var nextVerifyKey = 0
  /// Episodes removed by the user and not requested since. Recorded synchronously when removal
  /// starts, so a completion that is already queued behind it can't bring the episode back.
  @ObservationIgnored var removedIds: Set<String> = []
  /// Every request to queue stories takes the next number when it is made, and a removal notes
  /// the next number for each story it removes: a request still waiting its turn on `chain`
  /// that was made before the removal (a lower number) must not bring the story back.
  @ObservationIgnored private var requestCount = 0
  @ObservationIgnored private var removedAt: [String: Int] = [:]
  /// Test seam: runs after an install finishes, before the manager acts on the result.
  @ObservationIgnored var afterInstall: (() async -> Void)?
  /// Test seam: runs, with the story's id, right after the lookup of its file while requests are
  /// processed (the lookup's answer is then already stale if the story is removed here).
  @ObservationIgnored var afterLocalLookup: (@Sendable (String) async -> Void)?
  /// Test seam: runs in `resumePending` after the pending list was read.
  @ObservationIgnored var afterPendingRead: (@Sendable () async -> Void)?
  /// Test seam: runs before each write of the pending list, so a test can hold the writes back.
  @ObservationIgnored var beforePendingWrite: (@Sendable () async -> Void)?

  public init(
    files: FileStore, endpoint: any ContentEndpointProvider,
    configuration: URLSessionConfiguration = .background(
      withIdentifier: DownloadManager.backgroundIdentifier),
    removedCollections: RemovedCollections = RemovedCollections(),
    removedStories: RemovedCollections = RemovedCollections(key: RemovedCollections.storiesKey),
    log: @escaping @Sendable (String) -> Void = DownloadLog.system
  ) {
    self.removedCollections = removedCollections
    self.removedStories = removedStories
    self.files = files
    self.endpoint = endpoint
    self.configuration = configuration
    self.log = log
    if configuration.identifier != nil {
      configuration.sessionSendsLaunchEvents = true
      configuration.isDiscretionary = false
    }
  }

  var session: URLSession {
    if let _session { return _session }
    let delegate = DownloadSessionDelegate(stagingURL: { [files] in files.stagingURL(for: $0) })
    self.delegate = delegate
    let s = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    _session = s
    consumer = Task { [weak self] in
      for await event in delegate.events {
        guard let self else { return }
        self.handle(event)
      }
    }
    adoption = Task { await self.adoptExistingTasks() }
    return s
  }

  var sessionDelegate: URLSessionDownloadDelegate? {
    _ = session
    return delegate
  }

  // MARK: Public API

  /// Queues the collection's missing episodes in story order, ahead of anything already queued
  /// (the collection being played matters most). The user asked for it (a story in it plays),
  /// so it is no longer "removed".
  public func ensureCollection(_ collectionId: String, index: CatalogIndex) {
    removedCollections.remove(collectionId)
    enqueue(withoutRemovedStories(Self.storyOrder(collectionId, index)), prioritize: true)
  }

  /// Like `ensureCollection`, for playback that ran on into the collection by itself: a
  /// collection the user removed is left alone, and stays removed.
  public func prefetchUnlessRemoved(_ collectionId: String, index: CatalogIndex) {
    guard !removedCollections.contains(collectionId) else { return }
    enqueue(withoutRemovedStories(Self.storyOrder(collectionId, index)), prioritize: true)
  }

  /// The user asked for everything: nothing counts as removed any more.
  public func downloadEverything(index: CatalogIndex) {
    removedCollections.removeAll()
    removedStories.removeAll()
    enqueue(index.collections.flatMap { Self.storyOrder($0.id, index) }, prioritize: false)
  }

  /// Whether the user removed this story on purpose and has not asked for it since.
  public func isRemovedByUser(_ id: String) -> Bool { removedStories.contains(id) }

  /// Playback (and the resumer) fetches a collection for the stories nobody removed.
  private func withoutRemovedStories(_ episodes: [Episode]) -> [Episode] {
    episodes.filter { !removedStories.contains($0.id) }
  }

  /// Queues the stories, in the order given, behind (`.normal`) or ahead of (`.high`) everything
  /// waiting. Stories already on the device or already queued or running are not fetched again;
  /// failed ones are tried again. Downloads run two at a time, each verified by sha256, and
  /// start only when the connection allows it (`link`, `allowCellular`). Until the story
  /// installs, it is remembered (`FileStore.pendingDownloads`), so a relaunch queues it again.
  /// Asking for a story is the one thing that brings back a story the user removed: this clears
  /// the user's removal marks for these stories. The automatic downloader must therefore not
  /// call it (see `downloadAutomatically`).
  public func download(episodes: [Episode], priority: DownloadPriority) {
    for episode in episodes { removedStories.remove(episode.id) }
    enqueue(episodes, prioritize: priority == .high)
  }

  /// The automatic downloader's request (#73): the next stories of each listener, in the order
  /// given, ahead of everything waiting. Unlike `download(episodes:)` it is not the user asking, so
  /// it never brings back a story the user removed (the mark stays), and it leaves a failure
  /// that trying again can't fix alone (`shouldRetry`). A removed collection stays removed too:
  /// only the stories named here are fetched, not the rest of it.
  public func downloadAutomatically(episodes: [Episode]) async {
    _ = session
    let request = nextRequest()  // a removal while this runs wins
    await drainPersistence()
    let records = Dictionary(
      await files.pendingDownloads().map { ($0.episodeId, $0) }, uniquingKeysWith: { $1 })
    let wanted = episodes.filter { episode in
      if removedStories.contains(episode.id) { return false }
      return records[episode.id].map { shouldRetry($0, episode) } ?? true
    }
    guard !wanted.isEmpty else { return }
    enqueue(wanted, prioritize: true, request: request, automatic: true)
  }

  /// Takes back what the automatic downloader queued and no longer wants. Only automatic
  /// downloads are touched; the user's never are, and a story the user has asked for since is
  /// theirs. Call it on every automatic run, before `downloadAutomatically`.
  /// - Parameters:
  ///   - keep: the stories still wanted. Automatic ones queued, or remembered after a failure or a
  ///     relaunch, that are not in it are dropped (not marked removed: they can be asked for again).
  ///   - stopRunning: automatic downloads are not allowed now (switched off, Low Power Mode, no
  ///     room): every automatic download goes, running ones cancelled, whatever `keep` says.
  ///     Otherwise a running one that left `keep` is left to finish.
  public func reconcileAutomatic(keeping keep: Set<String>, stopRunning: Bool) async {
    _ = session
    await drainPersistence()  // a promotion's write must be on disk before the records are read
    let records = await files.pendingDownloads()  // read first: everything below is synchronous
    func unwanted(_ id: String) -> Bool { stopRunning || !keep.contains(id) }
    // The records can be stale (a promotion whose write is still on its way): what the queue and
    // the running set say is the user's wins.
    func userHas(_ id: String) -> Bool {
      inFlight[id].map { !$0.automatic }
        ?? queue.contains {
          $0.descriptor.episodeId == id && !$0.automatic
        }
    }
    var drop = Set<String>()
    for item in queue where item.automatic && unwanted(item.descriptor.episodeId) {
      drop.insert(item.descriptor.episodeId)
    }
    for (id, item) in inFlight where item.automatic && stopRunning { drop.insert(id) }
    for record in records
    where record.automatic && unwanted(record.episodeId) && inFlight[record.episodeId] == nil
      && !userHas(record.episodeId)
    {
      drop.insert(record.episodeId)
    }
    guard !drop.isEmpty else { return }
    // Not `cancel`: that is the user's removal, which also discards a request of theirs that is
    // still waiting its turn (`removedAt`). These can be asked for again.
    queue.removeAll { $0.automatic && drop.contains($0.descriptor.episodeId) }
    var tasks = Set<Int>()
    for id in drop {
      if let item = inFlight[id], item.automatic {
        if let task = item.taskId { tasks.insert(task) }
        inFlight[id] = nil
      }
      state[id] = nil
    }
    persist { [drop] in await $0.clearPending(drop) }  // before a later request writes its own
    if !tasks.isEmpty { await cancelTasks(withIdentifiers: tasks) }
    await drainPersistence()
    pump()
  }

  /// The bytes the automatic downloads still have to fetch: everything queued, and what is left
  /// of what is running. What is on its way is not yet out of the disk's free space.
  public var automaticBytesRemaining: Int64 {
    var total = queue.filter(\.automatic).reduce(0) { $0 + $1.descriptor.size }
    for (id, item) in inFlight where item.automatic {
      var done = 0.0
      if case .downloading(let progress)? = state[id] { done = progress }
      total += Int64(Double(item.descriptor.size) * (1 - done))
    }
    return total
  }

  /// Queues the stories that were asked for and never installed: interrupted by a quit, or
  /// failed (network, a rejected audio key, a bad checksum). Run it at launch and whenever the
  /// audio key is refreshed. Stories that left the catalog, or that the user removed, are
  /// forgotten rather than fetched. A failure that trying again can't fix is not retried on
  /// every call (see `shouldRetry`); network and HTTP failures, such as a 403 from a rotated
  /// audio key, always are.
  public func resumePending(index: CatalogIndex) async {
    _ = session
    // An empty catalog (a failed or partial load) says nothing about what left it: pruning the
    // pending list and the removal marks against it would wipe them all.
    guard !index.hasNoEpisodes else { return }
    lastIndex = index
    let stamp = nextRequest()  // a removal while this runs wins
    await drainPersistence()
    var episodes: [Episode] = []
    var gone: [String] = []
    for record in await files.pendingDownloads() {
      // Left the catalog, or removed by the user (a record should not outlive the removal).
      guard let episode = index.episode(record.episodeId),
        !removedStories.contains(record.episodeId)
      else {
        gone.append(record.episodeId)
        continue
      }
      // The automatic downloader's: it asks again if the story is still wanted.
      if record.automatic { continue }
      if shouldRetry(record, episode) { episodes.append(episode) }
    }
    // A removal mark for a story that left the catalog has nothing left to guard.
    for id in removedStories.ids where index.episode(id) == nil { removedStories.remove(id) }
    await afterPendingRead?()
    if !gone.isEmpty { persist { [gone] in await $0.clearPending(gone) } }
    guard !episodes.isEmpty else { return }
    enqueue(episodes, prioritize: false, request: stamp)
  }

  /// A bad checksum is the same file again until the catalog's sha changes. A storage failure
  /// (no room, no folder) is left until the next launch (the state is only in memory, so a
  /// failure from this session is still there), or until free space has grown by the story's size
  /// since it failed.
  private func shouldRetry(_ record: PendingDownload, _ episode: Episode) -> Bool {
    switch record.failure {
    case "checksum": return record.sha256 != episode.sha256.lowercased()
    case "storage":
      guard state[record.episodeId] == .failed("storage") else { return true }
      guard let before = freeAtStorageFailure[record.episodeId], let now = freeSpace() else {
        return false
      }
      return now - before >= episode.sizeBytes
    default: return true
    }
  }

  /// The connection changed (Wi-Fi arrived or went): start what is waiting if it may start now.
  public func networkChanged() { pump() }

  /// Takes back the running downloads whose request was made under the other cellular setting,
  /// and queues them again at the front, in story order. Synchronous, so events still on their way
  /// from the old tasks find the slot gone. Returns the old tasks, for `cancelTasks`. Adopted
  /// tasks (no known URL) can't be made again and are left alone.
  private func requeueMismatchedTasks() -> Set<Int> {
    let stale = inFlight.values.filter {
      $0.audioPath != nil && $0.taskId != nil && $0.cellular.map { $0 != allowCellular } ?? false
    }.sorted { $0.descriptor.episodeId < $1.descriptor.episodeId }
    for item in stale { inFlight[item.descriptor.episodeId] = nil }
    for item in stale { state[item.descriptor.episodeId] = .queued }
    queue.insert(
      contentsOf: stale.map { item -> Item in
        var again = item
        again.taskId = nil
        again.cellular = nil
        return again
      }, at: 0)
    return Set(stale.compactMap(\.taskId))
  }

  /// Tasks from an earlier launch (their URL is unknown, so they can't be made again here) whose
  /// request was made under the other cellular setting: stopped, and queued again from the
  /// catalog `resumePending` last saw (the story is still remembered in `pending.json` too, for
  /// the next launch if there was none yet).
  private func stopMismatchedAdoptedTasks() async {
    guard let s = _session else { return }
    var stopped: [Item] = []
    for task in await s.allTasks {
      guard task.state == .running || task.state == .suspended,
        let d = DownloadDescriptor.decode(task.taskDescription),
        let item = inFlight[d.episodeId], item.audioPath == nil, item.taskId == task.taskIdentifier,
        let request = task.originalRequest,
        request.allowsCellularAccess != allowCellular
          || request.allowsExpensiveNetworkAccess != allowCellular
      else { continue }
      inFlight[d.episodeId] = nil
      state[d.episodeId] = nil
      task.cancel()
      stopped.append(item)
    }
    guard !stopped.isEmpty else { return }
    pump()
    // Fetch them again now, under the new setting, rather than at the next foreground. The
    // automatic ones too: the automatic downloader's run may have come before the slot was free.
    guard let index = lastIndex else { return }
    for automatic in [false, true] {
      let again = stopped.filter { $0.automatic == automatic }.compactMap {
        index.episode($0.descriptor.episodeId)
      }.filter { !removedStories.contains($0.id) }
      if !again.isEmpty { enqueue(again, prioritize: false, automatic: automatic) }
    }
  }

  private func cancelTasks(withIdentifiers ids: Set<Int>) async {
    for task in await session.allTasks where ids.contains(task.taskIdentifier) { task.cancel() }
  }

  /// Finishes a collection that has failed or partly-downloaded stories, unless the user
  /// removed it. Never-downloaded and complete collections are left alone. Always opens the
  /// session, which re-attaches background downloads that ran while the app was closed.
  @discardableResult
  public func resumeIfIncomplete(_ collectionId: String, index: CatalogIndex) async -> Bool {
    _ = session
    guard !removedCollections.contains(collectionId) else { return false }
    let request = nextRequest()  // a removal while this runs wins
    let records = Dictionary(
      await files.pendingDownloads().map { ($0.episodeId, $0) }, uniquingKeysWith: { $1 })
    var wanted: [Episode] = []
    var failed = false
    var local = 0
    var missing = 0
    for episode in Self.storyOrder(collectionId, index) {
      // Removed stories are neither on the device nor missing; ones that can't be fixed by
      // trying again (`shouldRetry`) are not counted as failed or missing either.
      if removedStories.contains(episode.id) { continue }
      if let record = records[episode.id], !shouldRetry(record, episode) { continue }
      wanted.append(episode)
      if case .failed = state[episode.id] { failed = true }
      if await files.localURL(for: episode) != nil { local += 1 } else { missing += 1 }
    }
    guard missing > 0, failed || local > 0 else { return false }
    // Re-checked after the awaits: the user may have removed it meanwhile.
    guard !removedCollections.contains(collectionId) else { return false }
    enqueue(wanted.filter { !removedStories.contains($0.id) }, prioritize: false, request: request)
    return true
  }

  private static func storyOrder(_ collectionId: String, _ index: CatalogIndex) -> [Episode] {
    index.seasons(inCollection: collectionId).flatMap { index.episodes(inSeason: $0.id) }
  }

  /// Deletes a collection's downloads and forgets their state.
  public func remove(collectionId: String, index: CatalogIndex) async {
    let ids = Set(Self.storyOrder(collectionId, index).map(\.id))
    removedCollections.insert(collectionId)
    await cancel(ids)
    await files.remove(collectionId: collectionId, index: index)
    pump()
  }

  /// Deletes one story's file and forgets its state, cancelling its download first if it is
  /// running or queued. Refused while the story is playing from its file (`isInUse`).
  @discardableResult
  public func remove(episodeId: String) async -> RemoveOutcome {
    guard !isInUse(episodeId) else { return .inUse }
    let before = state[episodeId]
    let wasMarked = removedStories.contains(episodeId)
    removedStories.insert(episodeId)
    await cancel([episodeId])
    // A downloaded story may have started playing while the cancel waited: keep it, as if never
    // asked. (One that was still downloading has no file to keep.)
    if before == .done, isInUse(episodeId) {
      if !wasMarked { removedStories.remove(episodeId) }
      state[episodeId] = .done
      return .inUse
    }
    await files.remove(episodeId: episodeId)
    pump()
    return .removed
  }

  /// Stops and forgets the stories' downloads. Synchronous up to the first await, so a
  /// completion already queued behind it can't bring them back (`removedIds`), and ordered
  /// after earlier pending-list writes, so those can't bring them back either.
  private func cancel(_ ids: Set<String>) async {
    removedIds.formUnion(ids)
    for id in ids { removedAt[id] = requestCount }
    queue.removeAll { ids.contains($0.descriptor.episodeId) }
    for id in ids {
      inFlight[id] = nil
      state[id] = nil
    }
    for task in await session.allTasks {
      if let d = DownloadDescriptor.decode(task.taskDescription), ids.contains(d.episodeId) {
        task.cancel()
      }
    }
    await drainPersistence()
  }

  public func handleEventsForBackgroundURLSession(_ id: String, completion: @escaping () -> Void) {
    guard id == (configuration.identifier ?? Self.backgroundIdentifier) else {
      completion()
      return
    }
    backgroundCompletion = completion
    _ = session
  }

  // MARK: Adoption

  /// Re-attaches to tasks that kept running while the app was gone, so they count against the
  /// concurrency cap and aren't duplicated. Finished or cancelled tasks are ignored.
  func adoptExistingTasks() async {
    guard let s = _session else { return }
    let automatic = Set(await files.pendingDownloads().filter(\.automatic).map(\.episodeId))
    for task in await s.allTasks {
      guard task.state == .running || task.state == .suspended,
        let d = DownloadDescriptor.decode(task.taskDescription),
        inFlight[d.episodeId] == nil, state[d.episodeId] != .done
      else { continue }
      if removedStories.contains(d.episodeId) {  // removed by the user: not wanted any more
        task.cancel()
        continue
      }
      if case .failed = state[d.episodeId] { continue }
      inFlight[d.episodeId] = Item(
        descriptor: d, audioPath: nil, taskId: task.taskIdentifier,
        automatic: automatic.contains(d.episodeId))
      state[d.episodeId] = .downloading(0)
      // A task only sits suspended in the instant between creation and resume().
      if task.state == .suspended { task.resume() }
    }
  }

  // MARK: Queueing

  /// Serial: each call runs after the previous one, so ordering across collections is stable.
  private func enqueue(
    _ episodes: [Episode], prioritize: Bool, request: Int? = nil, automatic: Bool = false
  ) {
    _ = session
    let request = request ?? nextRequest()
    let previous = chain
    chain = Task {
      await previous?.value
      await adoption?.value
      await process(episodes, prioritize: prioritize, request: request, automatic: automatic)
    }
  }

  /// Whether the story was removed after the request with this number was made.
  private func removedSince(_ request: Int, _ id: String) -> Bool {
    removedAt[id].map { request < $0 } ?? false
  }

  private func nextRequest() -> Int {
    defer { requestCount += 1 }
    return requestCount
  }

  private func process(
    _ episodes: [Episode], prioritize: Bool, request: Int, automatic: Bool
  ) async {
    var fresh: [Item] = []
    var wanted: [DownloadDescriptor] = []
    var promoted: [DownloadDescriptor] = []
    var installed: [String] = []
    // A story the user asked for and that failed (no item, only its record) stays theirs when
    // the automatic downloader asks for it too: an automatic request never takes one over.
    var theirs = Set<String>()
    if automatic {
      await drainPersistence()
      theirs = Set(await files.pendingDownloads().filter { !$0.automatic }.map(\.episodeId))
    }
    for episode in episodes {
      let d = DownloadDescriptor(episode)
      guard d.isValid else {
        state[episode.id] = .failed("invalid")
        continue
      }
      let onDisk = await files.localURL(for: episode) != nil
      await afterLocalLookup?(d.episodeId)
      // Removed since this request was made (checked after the awaits: it can happen there).
      if removedSince(request, d.episodeId) { continue }
      if onDisk {
        state[d.episodeId] = .done
        installed.append(d.episodeId)
        continue
      }
      if inFlight[d.episodeId]?.automatic == true, !automatic {
        inFlight[d.episodeId]?.automatic = false  // the user asked for it: it is theirs now
        promoted.append(d)
      }
      if inFlight[d.episodeId] != nil { continue }
      if let queued = queue.firstIndex(where: { $0.descriptor.episodeId == d.episodeId }) {
        if queue[queued].automatic, !automatic {
          queue[queued].automatic = false
          promoted.append(d)
        }
        // Already waiting: for the collection being played, move it up with the rest.
        if prioritize { fresh.append(queue.remove(at: queued)) }
        continue
      }
      removedIds.remove(d.episodeId)
      retried.remove(d.episodeId)
      state[d.episodeId] = .queued
      wanted.append(d)
      fresh.append(
        Item(
          descriptor: d, audioPath: episode.audioPath,
          automatic: automatic && !theirs.contains(d.episodeId)))
    }
    // The awaits above may have let a removal in for a story accepted earlier in the loop.
    fresh.removeAll { removedSince(request, $0.descriptor.episodeId) }
    wanted.removeAll { removedSince(request, $0.episodeId) }
    installed.removeAll { removedSince(request, $0) }
    promoted.removeAll { removedSince(request, $0.episodeId) }
    if !promoted.isEmpty { persist { [promoted] in await $0.markPending(promoted) } }
    if !wanted.isEmpty {
      persist { [wanted] in await $0.markPending(wanted, automatic: automatic) }
    }
    if !installed.isEmpty { persist { [installed] in await $0.clearPending(installed) } }
    if prioritize {
      queue.insert(contentsOf: fresh, at: 0)
    } else {
      queue.append(contentsOf: fresh)
    }
    pump()
  }

  /// Whether a download may start on the current connection.
  private var mayStart: Bool {
    switch link() {
    case .offline: false
    case .wifi: true
    case .cellular: allowCellular
    }
  }

  private func pump() {
    guard mayStart else { return }
    // Automatic downloads would only sit at 0% on a constrained path, holding both slots: they
    // wait in the queue, and what the user asked for behind them starts.
    let constrained = isConstrained()
    while inFlight.count < Self.maxConcurrent,
      let next = queue.firstIndex(where: { !($0.automatic && constrained) })
    {
      let item = queue.remove(at: next)
      inFlight[item.descriptor.episodeId] = item
      state[item.descriptor.episodeId] = .downloading(0)
      Task { await start(item) }
    }
  }

  private func start(_ item: Item) async {
    let id = item.descriptor.episodeId
    guard let audioPath = item.audioPath else { return }
    let session = self.session
    guard let ep = await endpoint.current() else {
      finishFailed(id, "no content source")
      return
    }
    guard inFlight[id] != nil else { return }  // removed meanwhile
    var request = URLRequest(url: ep.url(for: audioPath))
    request.allowsCellularAccess = allowCellular
    request.allowsExpensiveNetworkAccess = allowCellular  // a Personal Hotspot is cellular too
    // Nobody is waiting for an automatic download: Low Data Mode (and a constrained Wi-Fi) is
    // respected. A story the user asked for goes through.
    if item.automatic { request.allowsConstrainedNetworkAccess = false }
    let task = session.downloadTask(with: request)
    task.taskDescription = item.descriptor.json
    inFlight[id]?.taskId = task.taskIdentifier
    inFlight[id]?.cellular = allowCellular
    log("download start \(id) \(DownloadLog.redacted(request.url))")
    task.resume()
  }

  // MARK: Events

  private func handle(_ event: DownloadEvent) {
    switch event {
    case .progress(let d, let task, let percent):
      if inFlight[d.episodeId]?.taskId == task {
        state[d.episodeId] = .downloading(Double(percent) / 100)
      }
    case .failed(let d, let task, let message):
      finishFailed(d.episodeId, task: task, message)
    case .finished(let d, let task, let staged):
      let key = nextVerifyKey
      nextVerifyKey += 1
      verifies[key] = Task {
        await verify(d, task: task, staged: staged)
        verifies[key] = nil
      }
    case .backgroundEventsDone:
      let done = backgroundCompletion
      backgroundCompletion = nil
      guard let done else { return }
      Task {
        while let pending = verifies.values.first { await pending.value }
        done()
      }
    }
  }

  /// True when `task` is not the one that owns the episode's in-flight slot (a late event from a
  /// task that was since replaced).
  private func isSuperseded(_ id: String, by task: Int) -> Bool {
    guard let current = inFlight[id] else { return false }
    return current.taskId != task
  }

  /// No slot and the user removed the episode: whatever arrives for it is unwanted. A removal
  /// made in an earlier launch counts too (its mark is saved), so a download that finished while
  /// the app was not running isn't installed after a relaunch.
  private func isRemoved(_ id: String) -> Bool {
    inFlight[id] == nil && (removedIds.contains(id) || removedStories.contains(id))
  }

  private func verify(_ d: DownloadDescriptor, task: Int, staged: URL) async {
    let id = d.episodeId
    if isSuperseded(id, by: task) || isRemoved(id) {
      try? FileManager.default.removeItem(at: staged)
      return
    }
    await drainPersistence()  // an earlier "wanted" write must not land after the install
    let result = await files.install(staged: staged, descriptor: d)
    await afterInstall?()
    if isRemoved(id) {
      if result == .installed { await files.remove(episodeId: id) }
      return
    }
    if isSuperseded(id, by: task) {
      pump()
      return
    }
    let item = inFlight[id]
    inFlight[id] = nil
    switch result {
    case .installed:
      state[id] = .done
      freeAtStorageFailure[id] = nil
      queue.removeAll { $0.descriptor.episodeId == id }  // a restarted copy is not needed now
      log("download done \(id)")
    case .checksumMismatch:
      if let item, item.audioPath != nil, retried.insert(id).inserted {
        log("checksum mismatch \(id), retrying")
        state[id] = .queued
        var again = item
        again.taskId = nil
        queue.insert(again, at: 0)
      } else {
        remember(failure: "checksum", for: id)
        log("download failed \(id): checksum")
      }
    case .ioError(let reason):
      remember(failure: reason == "invalid" ? "invalid" : "storage", for: id)
      log("download failed \(id): \(reason)")
    }
    pump()
  }

  private func finishFailed(_ id: String, task: Int? = nil, _ message: String) {
    if let task, isSuperseded(id, by: task) { return }
    if isRemoved(id) { return }
    inFlight[id] = nil
    remember(failure: message, for: id)
    log("download failed \(id): \(message)")
    pump()
  }

  /// Marks the story failed and saves why, so a relaunch (or the next audio key) retries it.
  private func remember(failure message: String, for id: String) {
    state[id] = .failed(message)
    freeAtStorageFailure[id] = message == "storage" ? freeSpace() : nil
    persist { await $0.recordFailure(episodeId: id, message: message) }
  }

  // MARK: Pending list

  /// Runs a write of `FileStore`'s pending list after the previous one: the writes are
  /// fire-and-forget from synchronous code, and must land in the order they were made.
  private func persist(_ write: @escaping @Sendable (FileStore) async -> Void) {
    let previous = persisting
    let gate = beforePendingWrite
    persisting = Task { [files] in
      await previous?.value
      await gate?()
      await write(files)
    }
  }

  private func drainPersistence() async { await persisting?.value }
}
