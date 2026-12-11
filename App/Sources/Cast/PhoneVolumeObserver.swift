import AVFoundation
import Foundation
import MWPKit

/// Tells when the phone's own volume changes by a press of its volume buttons, by watching
/// `AVAudioSession.outputVolume`. The system only reports it to an app whose audio session is
/// active (`AudioSessionController.setVolumeWatch` keeps one while casting).
///
/// Other things change that volume too: activating the session, and a route change (AirPods, a
/// car's Bluetooth or wired headphones each have a volume of their own). Those start the
/// detector over (`rebaseline`: on a route change here, on activation from the app, which calls
/// it when the audio session controller reports the watch active), and changes just after are
/// not presses (`PhoneVolumeButtonDetector`).
///
/// At the phone's maximum or minimum volume a press changes nothing, so it isn't reported
/// either (the system gives no way around that that doesn't also change the volume).
@MainActor final class PhoneVolumeObserver {
  private let onPress: @MainActor () -> Void
  private var detector = PhoneVolumeButtonDetector()
  private var observation: NSKeyValueObservation?
  private var routeObserver: (any NSObjectProtocol)?

  init(onPress: @escaping @MainActor () -> Void) {
    self.onPress = onPress
  }

  var isObserving: Bool { observation != nil }

  func start() {
    guard !isObserving else { return }
    baseline()
    let session = AVAudioSession.sharedInstance()
    observation = session.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
      guard let volume = change.newValue else { return }
      Task { @MainActor in self?.volumeChanged(to: volume) }
    }
    routeObserver = NotificationCenter.default.addObserver(
      forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
    ) { [weak self] _ in
      Task { @MainActor in self?.rebaseline() }
    }
  }

  func stop() {
    observation?.invalidate()
    observation = nil
    if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
    routeObserver = nil
  }

  /// The volume is about to settle at something new (the session became active, the route
  /// changed): what changes next is not a press. Does nothing while not observing.
  func rebaseline() {
    guard isObserving else { return }
    baseline()
  }

  private func baseline() {
    detector.rebaseline(volume: AVAudioSession.sharedInstance().outputVolume, now: Date())
  }

  private func volumeChanged(to volume: Float) {
    guard isObserving, detector.changed(to: volume, now: Date()) else { return }
    onPress()
  }
}
