import Foundation

/// How a grown-up hold is made with the hand, with no UI: how many fingers, for how long, and how
/// far they may drift. The SwiftUI one-finger hold and the UIKit multi-finger recognizer are both
/// built from it, so the numbers live (and are tested) in one place. The gate's rules (the unlock
/// window, expiry) stay in `GrownUpGate`.
public struct GrownUpHoldGesture: Equatable, Sendable {
  /// What leaving kid mode takes: two fingers, so a child gripping the phone, or copying a parent
  /// with one finger, does not leave.
  public static let kidModeExitFingers = 2

  public let fingers: Int
  /// Seconds the fingers must stay down.
  public let minimumDuration: TimeInterval
  /// Points the fingers may drift before the hold is cancelled (a swipe or a scroll starts).
  /// More than for one finger: two fingers wobble more.
  public let allowableMovement: Double

  public init(fingers: Int = 1, duration: TimeInterval) {
    self.fingers = max(1, fingers)
    self.minimumDuration = duration
    self.allowableMovement = self.fingers == 1 ? 10 : 20
  }

  /// "Hold with two fingers for 2 seconds": the hint for a target that takes more than one finger.
  public var spokenHint: String {
    let hold = GrownUpGate.spoken(minimumDuration)
    guard fingers > 1 else { return "Press and hold for \(hold)" }
    return "Hold with \(Self.number(fingers)) fingers for \(hold)"
  }

  private static func number(_ n: Int) -> String {
    let words = ["zero", "one", "two", "three", "four", "five"]
    return n < words.count ? words[n] : "\(n)"
  }
}

extension GrownUpGate {
  /// The hold that unlocks this gate, with `fingers` fingers.
  public func holdGesture(fingers: Int = 1) -> GrownUpHoldGesture {
    GrownUpHoldGesture(fingers: fingers, duration: holdDuration)
  }
}
