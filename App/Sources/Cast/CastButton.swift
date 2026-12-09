import GoogleCast
import SwiftUI
import UIKit

/// The Cast SDK's button (it opens the device chooser and shows the connection state),
/// tinted with the palette's ink.
struct CastButton: UIViewRepresentable {
  static let accessibilityLabel = "Play on a speaker or TV"
  var tint: Color

  func makeUIView(context: Context) -> GCKUICastButton {
    let button = GCKUICastButton(frame: CGRect(x: 0, y: 0, width: 24, height: 24))
    for state in [GCKCastState.noDevicesAvailable, .notConnected, .connecting, .connected] {
      button.setAccessibilityLabel(Self.accessibilityLabel, for: state)
    }
    button.tintColor = UIColor(tint)
    return button
  }

  func updateUIView(_ button: GCKUICastButton, context: Context) {
    button.tintColor = UIColor(tint)
  }
}
