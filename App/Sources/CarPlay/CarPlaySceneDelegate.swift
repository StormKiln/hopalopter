import CarPlay
import UIKit

/// The CarPlay scene (Info.plist role `CPTemplateApplicationSceneSessionRoleApplication`).
/// The phone's window scene is SwiftUI's; this one only shows `CarPlayTemplates`.
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
  private var templates: CarPlayTemplates?

  func templateApplicationScene(
    _ scene: CPTemplateApplicationScene, didConnect interfaceController: CPInterfaceController
  ) {
    guard let container = AppDelegate.shared?.host.container else {
      // The family store didn't open: the phone shows the error and Retry.
      CarPlayTemplates.showUnavailable(on: interfaceController)
      return
    }
    let templates = CarPlayTemplates(container: container, interface: interfaceController)
    self.templates = templates
    container.carPlayConnectionChanged(connected: true)
    templates.connect()
  }

  func templateApplicationScene(
    _ scene: CPTemplateApplicationScene,
    didDisconnectInterfaceController interfaceController: CPInterfaceController
  ) {
    templates?.disconnect()
    templates = nil
    guard let container = AppDelegate.shared?.host.container else { return }
    container.carPlayConnectionChanged(connected: false)
    // Pause + place saved + sync, like a pause on the phone. The app may be suspended right
    // after the car goes away, so ask for time to finish.
    let app = UIApplication.shared
    var task = UIBackgroundTaskIdentifier.invalid
    task = app.beginBackgroundTask(withName: "CarPlay disconnect") {
      app.endBackgroundTask(task)
      task = .invalid
    }
    Task {
      await container.carPlayDisconnected()
      guard task != .invalid else { return }
      app.endBackgroundTask(task)
      task = .invalid
    }
  }
}
