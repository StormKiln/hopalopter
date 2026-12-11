import Foundation

/// The grown-up check's rules, with no UI: how long a press must be held, how long the unlock
/// lasts, and whether it is open now. Each guarded thing owns its own gate (Family has one, kid
/// mode and a bedtime control lock get theirs), so unlocking one never unlocks another. The
/// SwiftUI hold gesture drives it. The clock is always passed in and expiry is a monotonic
/// instant, so it is testable and a change of the wall clock can't extend or end an unlock.
public struct GrownUpGate: Equatable, Sendable {
  public typealias Instant = ContinuousClock.Instant

  /// Seconds a press must be held to unlock.
  public let holdDuration: TimeInterval
  /// Seconds an unlock by `unlock(at:)` lasts.
  public let unlockWindow: TimeInterval
  /// How long into a hold before its progress is worth showing: a tap or the start of a scroll
  /// should not flash it.
  public static let progressDelay: TimeInterval = 0.3

  private enum State: Equatable, Sendable {
    case locked
    /// Until the instant, or with no end (nil) until `lock()`.
    case unlocked(until: Instant?)
  }
  private var state = State.locked

  public init(holdDuration: TimeInterval = 2, unlockWindow: TimeInterval = 5 * 60) {
    self.holdDuration = holdDuration
    self.unlockWindow = unlockWindow
  }

  public func isUnlocked(at now: Instant = .now) -> Bool {
    switch state {
    case .locked: false
    case .unlocked(let end): end.map { $0 > now } ?? true
    }
  }

  /// When the unlock ends; nil while locked or when it has no end. Something should lock the gate
  /// at this instant so what it guards changes then (`isUnlocked` is only the backstop).
  public var expiry: Instant? {
    if case .unlocked(let end) = state { return end }
    return nil
  }

  /// True while unlocked with an end to come, so something should be watching the clock.
  public func expires(at now: Instant = .now) -> Bool {
    expiry != nil && isUnlocked(at: now)
  }

  /// How much of the hold is done, 0 to 1.
  public func holdProgress(heldFor held: TimeInterval) -> Double {
    guard holdDuration > 0 else { return 1 }
    return min(max(held / holdDuration, 0), 1)
  }

  /// Whether a hold of `held` seconds has gone on long enough to show its progress.
  public func showsProgress(heldFor held: TimeInterval) -> Bool {
    held >= Self.progressDelay
  }

  /// Unlocks for the window (a completed hold, or the VoiceOver action once confirmed).
  public mutating func unlock(at now: Instant = .now) {
    unlock(until: now.advanced(by: .seconds(unlockWindow)))
  }

  /// Unlocks until `end`; nil keeps it unlocked until `lock()` (a bedtime run, say).
  public mutating func unlock(until end: Instant?) {
    state = .unlocked(until: end)
  }

  /// Locks again at once.
  public mutating func lock() {
    state = .locked
  }

  /// A length of time for the on-screen copy: "2 seconds", "1 minute", "1.5 seconds".
  public static func spoken(_ seconds: TimeInterval) -> String {
    if seconds >= 60, seconds.truncatingRemainder(dividingBy: 60) == 0 {
      let n = Int(seconds / 60)
      return "\(n) minute\(n == 1 ? "" : "s")"
    }
    let tenths = (seconds * 10).rounded() / 10
    let n = tenths.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(tenths))" : "\(tenths)"
    return "\(n) second\(n == "1" ? "" : "s")"
  }
}
