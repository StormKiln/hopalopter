import CoreGraphics
import Foundation

/// Where a touch on the volume popup's window goes. The window sits above the app and takes a
/// touch only on the popup (`popupFrame`); a touch anywhere else goes through to the app, and
/// the first hit test of it asks to dismiss the popup (UIKit hit-tests one touch more than once,
/// so a touch is told apart by its event timestamp).
public struct PopupTouchRouter: Sendable {
  public enum Route: Equatable, Sendable {
    /// On the popup: the window takes it.
    case popup
    /// Not ours: through to the app.
    case passThrough
    /// Through to the app, and the popup should go (the first sight of this touch).
    case dismiss
  }

  /// Where the popup is in the window; empty while it isn't showing.
  public var popupFrame: CGRect = .zero
  private var lastDismissed: TimeInterval?

  public init() {}

  /// `timestamp` is the touch event's, nil for anything that isn't a touch (pointer hover, ...).
  public mutating func route(at point: CGPoint, timestamp: TimeInterval?) -> Route {
    guard !popupFrame.isEmpty else { return .passThrough }
    if popupFrame.contains(point) { return .popup }
    guard let timestamp, timestamp != lastDismissed else { return .passThrough }
    lastDismissed = timestamp
    return .dismiss
  }
}
