import Foundation

/// The decisions of a multi-finger grown-up hold, with no UIKit: feed it what the fingers do and
/// it says where the hold is. The UIKit recognizer is a thin adapter over it (touches in, phase
/// out), so the rules are unit tested here with fingers landing at any moment.
///
/// - Fewer fingers down than `fingers`: `.waiting`. One finger never starts anything.
/// - The moment the last of them lands: `.pressing(since:)`; the hold is then `minimumDuration`
///   long from that landing, however far apart in time the fingers came.
/// - A finger beyond the count, any finger lifting, any finger drifting more than
///   `allowableMovement` from where it landed, or a system cancel: `.failed`.
/// - `tick` once the duration has gone by with the fingers still there: `.completed`.
/// `.failed` and `.completed` are final: nothing after them changes the phase, so a clock that
/// fires late cannot complete a hold that already failed.
public struct GrownUpHoldTracker: Equatable, Sendable {
  public enum Phase: Equatable, Sendable {
    case waiting
    /// All the fingers are down, since this time (seconds, on the caller's clock).
    case pressing(since: TimeInterval)
    case failed
    case completed
  }

  public let gesture: GrownUpHoldGesture
  public private(set) var phase = Phase.waiting
  private var landed: [Int: CGPoint] = [:]

  public init(gesture: GrownUpHoldGesture) {
    self.gesture = gesture
  }

  private var isFinal: Bool { phase == .failed || phase == .completed }

  /// A finger landed. `id` names the finger until it lifts.
  @discardableResult
  public mutating func touchDown(id: Int, at point: CGPoint, time: TimeInterval) -> Phase {
    guard !isFinal else { return phase }
    landed[id] = point
    if landed.count > gesture.fingers {
      phase = .failed
    } else if landed.count == gesture.fingers, phase == .waiting {
      phase = .pressing(since: time)
    }
    return phase
  }

  /// A finger moved. One past `allowableMovement` from where it landed ends the hold.
  @discardableResult
  public mutating func touchMoved(id: Int, to point: CGPoint, time: TimeInterval) -> Phase {
    guard !isFinal, let start = landed[id] else { return phase }
    if hypot(point.x - start.x, point.y - start.y) > gesture.allowableMovement { phase = .failed }
    return phase
  }

  /// A finger lifted: the hold is over, whether or not it had started.
  @discardableResult
  public mutating func touchUp(id: Int, time: TimeInterval) -> Phase {
    guard !isFinal else { return phase }
    landed[id] = nil
    phase = .failed
    return phase
  }

  /// The system took the touches (a call, a gesture elsewhere).
  @discardableResult
  public mutating func cancelled() -> Phase {
    guard !isFinal else { return phase }
    phase = .failed
    return phase
  }

  /// The clock: completes the hold once `minimumDuration` has passed since all the fingers landed.
  @discardableResult
  public mutating func tick(time: TimeInterval) -> Phase {
    if case .pressing(let since) = phase, time - since >= gesture.minimumDuration {
      phase = .completed
    }
    return phase
  }
}
