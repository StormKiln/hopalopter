import MWPKit
import SwiftUI
import UIKit
import os

/// Shows `content` in the app's one window. Multiple scenes is on in Info.plist (UIKit asks for
/// an intent handler for Siri only then), so an iPad can open a second window; the app has one
/// `AppContainer` (one listener chooser, one Connect sheet, one voice search) and cannot share it
/// between two. The newer window is asked to close (`requestSceneSessionDestruction`) and shows a
/// note until it does. The CarPlay scene is not a window scene and never comes here.
struct SingleWindow<Content: View>: View {
  @ViewBuilder var content: () -> Content

  private enum Phase { case checking, primary, duplicate }
  @State private var phase = Phase.checking

  var body: some View {
    ZStack {
      switch phase {
      case .checking: Color.clear
      case .primary: content()
      case .duplicate: AlreadyOpenView()
      }
    }
    .background(SceneReader(onScene: decide).accessibilityHidden(true).allowsHitTesting(false))
    .onReceive(NotificationCenter.default.publisher(for: UIScene.didDisconnectNotification)) {
      guard let scene = $0.object as? UIScene else { return }
      WindowRegistry.claims.release(scene.session.persistentIdentifier)
    }
  }

  private func decide(_ scene: UIWindowScene?) {
    guard phase == .checking, let scene, scene.session.role == .windowApplication else { return }
    let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
      .filter { $0.session.role == .windowApplication }
    let id = scene.session.persistentIdentifier
    // Always claim, so the first window keeps the app; a lone window is the app whatever was
    // claimed before (a scene that left without telling).
    var claims = WindowRegistry.claims
    let first = claims.claim(id)
    WindowRegistry.claims = claims
    if first || windows.count <= 1 {
      phase = .primary
      return
    }
    phase = .duplicate
    UIApplication.shared.requestSceneSessionDestruction(scene.session, options: nil) { error in
      Logger(subsystem: "MagicWoods", category: "app")
        .error("closing the second window failed: \(error)")
    }
  }
}

@MainActor private enum WindowRegistry {
  static var claims = WindowClaims()
}

private struct AlreadyOpenView: View {
  @Environment(\.palette) private var palette

  var body: some View {
    ZStack {
      palette.bg.ignoresSafeArea()
      Text("Magic Woods is already open in another window")
        .font(.sans(20, .semibold))
        .foregroundStyle(palette.ink)
        .multilineTextAlignment(.center)
        .padding(32)
    }
  }
}

/// Reports the window scene its view is in, once it is in one.
private struct SceneReader: UIViewRepresentable {
  let onScene: (UIWindowScene?) -> Void

  func makeUIView(context: Context) -> ReaderView {
    let view = ReaderView()
    view.onScene = onScene
    return view
  }

  func updateUIView(_ view: ReaderView, context: Context) { view.onScene = onScene }

  final class ReaderView: UIView {
    var onScene: ((UIWindowScene?) -> Void)?

    override func didMoveToWindow() {
      super.didMoveToWindow()
      onScene?(window?.windowScene)
    }
  }
}
