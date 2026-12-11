import Intents
import MWPKit
import SwiftUI
import UIKit

@main
struct MagicWoodsPlayerApp: App {
  @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate

  var body: some Scene {
    WindowGroup {
      Group {
        if let container = delegate.host.container {
          // Pairing links go to the container whichever window gets them (a second window that
          // is closing included), and the existing window takes them.
          SingleWindow { RootView().environment(container) }
            .onOpenURL { container.openPairingURL($0) }
            .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        } else {
          StoreErrorView { delegate.host.open() }
        }
      }
      .providesPalette()
    }
  }
}

/// Owns the one `AppHost` and so the one `AppContainer` (so it exists even when iOS relaunches
/// the app in the background only to deliver download events) and forwards those events to it.
final class AppDelegate: NSObject, UIApplicationDelegate {
  @MainActor lazy var host = AppHost()
  /// The running delegate, for scenes UIKit creates on its own (CarPlay). With
  /// `@UIApplicationDelegateAdaptor`, `UIApplication.shared.delegate` is SwiftUI's, not this.
  @MainActor private(set) static weak var shared: AppDelegate?

  func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
  ) -> Bool {
    MainActor.assumeIsolated {
      Self.shared = self
      CastController.setUpContext()
    }
    return true
  }

  /// Siri's media requests are handled here, in the app (no Intents extension). UIKit asks for
  /// the handler only in apps that support multiple scenes (Info.plist), which is why
  /// `UIApplicationSupportsMultipleScenes` is on (and `SingleWindow` keeps it to one window).
  func application(_ application: UIApplication, handlerFor intent: INIntent) -> Any? {
    guard intent is INPlayMediaIntent else { return nil }
    return MainActor.assumeIsolated { SiriPlayMediaHandler(host: host) }
  }

  func application(
    _ application: UIApplication,
    handleEventsForBackgroundURLSession identifier: String,
    completionHandler: @escaping () -> Void
  ) {
    MainActor.assumeIsolated {
      // Without a container (store failed to open) the events stay with the system until a
      // session with this identifier is created again.
      guard let container = host.container else {
        completionHandler()
        return
      }
      container.downloads.handleEventsForBackgroundURLSession(
        identifier, completion: completionHandler)
    }
  }
}
