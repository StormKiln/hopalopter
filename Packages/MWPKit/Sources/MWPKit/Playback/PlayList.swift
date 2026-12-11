import Foundation
import MWPCore

/// The stories to play and the order to play them in: what "Play favourites" hands the engine.
/// Already in play order (shuffled once, when made), so Previous retraces the run and a Cast
/// queue built from it agrees with the phone. It holds ids only; the catalog decides which of
/// them still exist when the list is walked (a story that has left the catalog is skipped).
///
/// See `PlaybackEngine` ("Queue model") for how a list differs from library order.
public struct PlayList: Sendable, Equatable {
  /// In play order, each id once.
  public let ids: [String]
  /// Whether the order was shuffled (informational: the order itself is already fixed).
  public let isShuffled: Bool

  /// Plays `ids` as given (repeats after the first are dropped).
  public init(ids: [String]) {
    self.ids = Self.unique(ids)
    isShuffled = false
  }

  /// Plays `ids` in an order shuffled once, now, with `generator` (so a test can seed it).
  public init(ids: [String], shuffledUsing generator: inout some RandomNumberGenerator) {
    self.ids = Self.unique(ids).shuffled(using: &generator)
    isShuffled = true
  }

  public func contains(_ id: String) -> Bool { ids.contains(id) }

  /// The catalog's stories after `id`, in list order. Empty when `id` isn't in the list.
  public func following(_ id: String, index: CatalogIndex) -> [Episode] {
    guard let at = ids.firstIndex(of: id) else { return [] }
    return ids[(at + 1)...].compactMap(index.episode)
  }

  /// The catalog's stories before `id`, nearest first. Empty when `id` isn't in the list.
  public func preceding(_ id: String, index: CatalogIndex) -> [Episode] {
    guard let at = ids.firstIndex(of: id) else { return [] }
    return ids[..<at].reversed().compactMap(index.episode)
  }

  public func next(after id: String, index: CatalogIndex) -> Episode? {
    following(id, index: index).first
  }

  public func previous(before id: String, index: CatalogIndex) -> Episode? {
    preceding(id, index: index).first
  }

  private static func unique(_ ids: [String]) -> [String] {
    var seen = Set<String>()
    return ids.filter { seen.insert($0).inserted }
  }
}

/// Lets the engine keep an injected `any RandomNumberGenerator` and hand it to `PlayList`.
struct BoxedRandomNumberGenerator: RandomNumberGenerator {
  var base: any RandomNumberGenerator
  mutating func next() -> UInt64 { base.next() }
}
