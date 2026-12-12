import Foundation
import MWPCore

/// What "Start kid mode" on Family does with the listeners there are. Only kids are offered
/// (anyone who is not a grown-up, `ListenerKind.isGrownUp`): none explains why kid mode cannot start, exactly one starts at once (the
/// grown-up check on Family has already been passed), and several are chosen from.
public enum KidModeStart: Equatable, Sendable {
  /// No kid among the listeners: the row is disabled and says `noKidsMessage`.
  case noKids
  /// Exactly one kid: kid mode starts for them with no chooser.
  case one(Profile)
  /// Two or more kids, in display order: a chooser lists them.
  case choose([Profile])

  /// What the disabled row says.
  public static let noKidsMessage = "Mark a listener as a kid to use kid mode"

  /// `profiles` in display order; deleted ones and grown-ups are left out.
  public init(profiles: [Profile]) {
    let kids = profiles.filter { !$0.deleted && !$0.kind.isGrownUp }
    switch kids.count {
    case 0: self = .noKids
    case 1: self = .one(kids[0])
    default: self = .choose(kids)
    }
  }

  /// Whether the row can be tapped.
  public var canStart: Bool { self != .noKids }

  /// The kid to start for without asking, when there is exactly one.
  public var profileToStartNow: String? {
    if case .one(let kid) = self { kid.id } else { nil }
  }
}
