import Foundation

/// Raw notification names and keys the controllers listen for. Spelled as strings so the code
/// compiles and is testable on macOS, where AVAudioSession and UIApplication don't exist. The
/// values equal the iOS constants (`AVAudioSession.interruptionNotification` etc.).
enum SystemNotifications {
  static let interruption = Notification.Name("AVAudioSessionInterruptionNotification")
  static let routeChange = Notification.Name("AVAudioSessionRouteChangeNotification")
  static let didEnterBackground = Notification.Name("UIApplicationDidEnterBackgroundNotification")
  static let mediaServicesReset = Notification.Name(
    "AVAudioSessionMediaServicesWereResetNotification")

  static let interruptionTypeKey = "AVAudioSessionInterruptionTypeKey"
  static let interruptionOptionKey = "AVAudioSessionInterruptionOptionKey"
  static let routeChangeReasonKey = "AVAudioSessionRouteChangeReasonKey"

  /// `AVAudioSession.InterruptionType`.
  static let interruptionBegan: UInt = 1
  /// `AVAudioSession.InterruptionOptions.shouldResume`.
  static let shouldResume: UInt = 1
  /// `AVAudioSession.RouteChangeReason.oldDeviceUnavailable`.
  static let oldDeviceUnavailable: UInt = 2
}

/// Cancels one `NotificationSource.observe` registration.
@MainActor public final class NotificationSubscription {
  private var onCancel: (@MainActor () -> Void)?
  public init(onCancel: @escaping @MainActor () -> Void) { self.onCancel = onCancel }
  public func cancel() {
    onCancel?()
    onCancel = nil
  }
}

/// The integer entries of a notification's `userInfo` (the only ones the controllers read);
/// `Notification` itself isn't `Sendable`.
public typealias NotificationInts = [String: UInt]

/// Seam over `NotificationCenter` so tests can post fake system notifications.
@MainActor public protocol NotificationSource {
  func observe(
    _ name: Notification.Name, handler: @escaping @MainActor @Sendable (NotificationInts) -> Void
  ) -> NotificationSubscription
}

/// The real thing: delivers on the main queue.
@MainActor public final class NotificationCenterSource: NotificationSource {
  private let center: NotificationCenter

  public init(center: NotificationCenter = .default) { self.center = center }

  public func observe(
    _ name: Notification.Name, handler: @escaping @MainActor @Sendable (NotificationInts) -> Void
  ) -> NotificationSubscription {
    nonisolated(unsafe) let token = center.addObserver(
      forName: name, object: nil, queue: .main
    ) { note in
      var ints: NotificationInts = [:]
      for (key, value) in note.userInfo ?? [:] {
        if let key = key as? String, let n = value as? NSNumber { ints[key] = n.uintValue }
      }
      MainActor.assumeIsolated { handler(ints) }
    }
    let center = center
    return NotificationSubscription { center.removeObserver(token) }
  }
}
