import Foundation

/// Which window of the app is the one: the first to claim. The app has one `AppContainer` (one
/// listener chooser, one Connect sheet, one voice search), so a second window, which iPad allows
/// once the app supports multiple scenes, is closed and shows a note until it is gone.
public struct WindowClaims: Sendable {
  private var order: [String] = []

  public init() {}

  /// The scene that holds the app's window now, nil with none.
  public var primary: String? { order.first }

  /// Claims the app's window for the scene `id`. True for the first scene to claim and for it
  /// again; false for any later one while the first is still open.
  public mutating func claim(_ id: String) -> Bool {
    if !order.contains(id) { order.append(id) }
    return order.first == id
  }

  /// The scene `id` closed. A later scene can claim the window.
  public mutating func release(_ id: String) {
    order.removeAll { $0 == id }
  }
}
