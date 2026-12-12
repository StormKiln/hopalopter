import Foundation
import MWPCore

/// Something that can finish a collection's downloads without overriding the user's choices.
@MainActor public protocol DownloadResuming: AnyObject {
  /// Queues the stories that were asked for and never installed (interrupted or failed).
  func resumePending(index: CatalogIndex) async

  /// Queues the collection's missing stories when it has failed or partly-downloaded ones and
  /// the user hasn't removed it. Returns whether anything was queued.
  @discardableResult
  func resumeIfIncomplete(_ collectionId: String, index: CatalogIndex) async -> Bool
}

/// Finishes interrupted downloads, stories first and then collections: at launch, and again when
/// the app becomes active (at most every `minInterval`), so downloads that failed are retried
/// without a relaunch. Collections the user removed, never-downloaded and complete ones are left
/// alone (`DownloadResuming`). An app that keeps only each listener's next stories downloaded
/// (`AutoDownloader`) turns the collection pass off: a partly downloaded collection is then the
/// normal state, not an interrupted one.
@MainActor public final class DownloadResumer {
  public static let defaultMinInterval: TimeInterval = 5 * 60

  private let downloads: any DownloadResuming
  private let minInterval: TimeInterval
  private let now: @MainActor () -> Date
  private let resumesCollections: Bool
  private var lastRun: Date?
  private var running = false
  /// The newest catalog of a `resume` that came in while one was running.
  private var followUp: CatalogIndex?

  public init(
    downloads: any DownloadResuming,
    minInterval: TimeInterval = DownloadResumer.defaultMinInterval,
    resumesCollections: Bool = true,
    now: @escaping @MainActor () -> Date = { Date() }
  ) {
    self.downloads = downloads
    self.minInterval = minInterval
    self.resumesCollections = resumesCollections
    self.now = now
  }

  /// Runs now (launch, or the audio key changed). A call while a run is under way is not lost:
  /// one more run follows it (with the newest catalog), because the first may already have read
  /// the old key's failures.
  public func resume(index: CatalogIndex) async {
    guard !running else {
      followUp = index
      return
    }
    running = true
    defer { running = false }
    var next: CatalogIndex? = index
    while let index = next {
      followUp = nil
      lastRun = now()
      await downloads.resumePending(index: index)
      if resumesCollections {
        for collection in index.collections {
          await downloads.resumeIfIncomplete(collection.id, index: index)
        }
      }
      next = followUp
    }
  }

  /// Runs unless the last run was less than `minInterval` ago (app became active).
  public func resumeIfDue(index: CatalogIndex) async {
    if let lastRun, now().timeIntervalSince(lastRun) < minInterval { return }
    await resume(index: index)
  }
}
