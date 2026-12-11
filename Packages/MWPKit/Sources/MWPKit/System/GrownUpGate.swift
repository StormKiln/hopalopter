import Foundation

/// The grown-up check's rules, with no UI: how long a press must be held, how long the unlock
/// lasts, and whether it is open now. The app keeps one gate (Family, kid mode and bedtime
/// control locking share it) and the SwiftUI hold gesture drives it. The clock is always passed
/// in, so expiry is testable.
public struct GrownUpGate: Equatable, Sendable {
  /// Seconds a press must be held to unlock.
  public let holdDuration: TimeInterval
  /// Seconds an unlock lasts.
  public let unlockWindow: TimeInterval
  /// When the unlock ends; nil while locked.
  public private(set) var unlockedUntil: Date?

  public init(holdDuration: TimeInterval = 2, unlockWindow: TimeInterval = 5 * 60) {
    self.holdDuration = holdDuration
    self.unlockWindow = unlockWindow
  }

  public func isUnlocked(at now: Date) -> Bool {
    (unlockedUntil ?? .distantPast) > now
  }

  /// How much of the hold is done, 0 to 1.
  public func holdProgress(heldFor held: TimeInterval) -> Double {
    guard holdDuration > 0 else { return 1 }
    return min(max(held / holdDuration, 0), 1)
  }

  /// A press ended after `held` seconds. Unlocks only if it was held the full time; returns
  /// whether it did.
  @discardableResult
  public mutating func release(heldFor held: TimeInterval, at now: Date) -> Bool {
    guard held >= holdDuration else { return false }
    unlock(at: now)
    return true
  }

  /// Unlocks for the window (a held press, or the VoiceOver action once confirmed).
  public mutating func unlock(at now: Date) {
    unlockedUntil = now.addingTimeInterval(unlockWindow)
  }

  /// Locks again at once.
  public mutating func lock() {
    unlockedUntil = nil
  }

  /// A length of time for the on-screen copy: "2 seconds", "1 minute", "90 seconds".
  public static func spoken(_ seconds: TimeInterval) -> String {
    let whole = Int(seconds.rounded())
    let (n, unit) = whole >= 60 && whole % 60 == 0 ? (whole / 60, "minute") : (whole, "second")
    return "\(n) \(unit)\(n == 1 ? "" : "s")"
  }
}
