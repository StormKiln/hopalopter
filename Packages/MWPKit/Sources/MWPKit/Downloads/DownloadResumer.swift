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
/// alone (`DownloadResuming`).
@MainActor public final class DownloadResumer {
  public static let defaultMinInterval: TimeInterval = 5 * 60

  private let downloads: any DownloadResuming
  private let minInterval: TimeInterval
  private let now: @MainActor () -> Date
  private var lastRun: Date?
  private var running = false

  public init(
    downloads: any DownloadResuming,
    minInterval: TimeInterval = DownloadResumer.defaultMinInterval,
    now: @escaping @MainActor () -> Date = { Date() }
  ) {
    self.downloads = downloads
    self.minInterval = minInterval
    self.now = now
  }

  /// Runs now (launch).
  public func resume(index: CatalogIndex) async {
    guard !running else { return }
    running = true
    defer { running = false }
    lastRun = now()
    await downloads.resumePending(index: index)
    for collection in index.collections {
      await downloads.resumeIfIncomplete(collection.id, index: index)
    }
  }

  /// Runs unless the last run was less than `minInterval` ago (app became active).
  public func resumeIfDue(index: CatalogIndex) async {
    if let lastRun, now().timeIntervalSince(lastRun) < minInterval { return }
    await resume(index: index)
  }
}
