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
  /// This view's window scene, once it is in one.
  @State private var scene: UIWindowScene?

  private static var log: Logger { Logger(subsystem: "MagicWoods", category: "app") }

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
      guard let gone = $0.object as? UIScene else { return }
      WindowRegistry.claims.release(gone.session.persistentIdentifier)
      // The window this one was refused for has closed (or its close was slow): ask again.
      if phase == .duplicate, let scene, gone !== scene { decide(scene) }
    }
  }

  private static func windowScenes() -> [UIWindowScene] {
    UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
      .filter { $0.session.role == .windowApplication }
  }

  /// Takes the app's window if this scene is the first to ask (or the only window), else asks to
  /// be closed. Asked again when another window closes, while this one is a duplicate.
  private func decide(_ found: UIWindowScene?) {
    guard let found, found.session.role == .windowApplication else { return }
    scene = found
    guard phase != .primary else { return }
    let windows = Self.windowScenes()
    let id = found.session.persistentIdentifier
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
    // Bring the real window forward (Stage Manager), then ask this one to close.
    if let holder = claims.primary,
      let primary = windows.first(where: { $0.session.persistentIdentifier == holder })
    {
      UIApplication.shared.requestSceneSessionActivation(
        primary.session, userActivity: nil, options: nil
      ) { error in Self.log.error("bringing the first window forward failed: \(error)") }
    }
    UIApplication.shared.requestSceneSessionDestruction(found.session, options: nil) { error in
      Self.log.error("closing the second window failed: \(error)")
      // Not closed: if nothing else is open it is the only window, so it is the app.
      Task { @MainActor in
        WindowRegistry.claims.release(id)
        guard Self.windowScenes().filter({ $0.session.persistentIdentifier != id }).isEmpty
        else { return }
        var claims = WindowRegistry.claims
        _ = claims.claim(id)
        WindowRegistry.claims = claims
        phase = .primary
      }
    }
  }
}

/// Which window scene holds the app (also read by the volume popup, to show up in that one).
@MainActor enum WindowRegistry {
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
