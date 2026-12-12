import Foundation
import SwiftData

/// Counts the saves of one `ModelContext` (its `didSave` notifications) while it lives. Tests
/// use it to pin how many transactions a write makes.
final class SaveCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var saves = 0
  private var observer: (any NSObjectProtocol)?

  init(context: ModelContext) {
    observer = NotificationCenter.default.addObserver(
      forName: ModelContext.didSave, object: context, queue: nil
    ) { [weak self] _ in
      guard let self else { return }
      self.lock.withLock { self.saves += 1 }
    }
  }

  deinit {
    if let observer { NotificationCenter.default.removeObserver(observer) }
  }

  var count: Int { lock.withLock { saves } }
}
