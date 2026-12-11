import AVFoundation
import Foundation

/// Tells when the phone's own volume changes (a press of its volume buttons), by watching
/// `AVAudioSession.outputVolume`. The system only reports it to an app whose audio session is
/// active (`AudioSessionController.setVolumeWatch` keeps one while casting). Start it once that
/// session is active: the volume it starts at is the one later changes are compared with, so
/// activating the session is not taken for a press.
///
/// At the phone's maximum or minimum volume a press changes nothing, so it isn't reported
/// either (the system gives no way around that that doesn't also change the volume).
@MainActor final class PhoneVolumeObserver {
  private let onChange: @MainActor () -> Void
  private var observation: NSKeyValueObservation?
  private var last: Float = 0

  init(onChange: @escaping @MainActor () -> Void) {
    self.onChange = onChange
  }

  func start() {
    guard observation == nil else { return }
    let session = AVAudioSession.sharedInstance()
    last = session.outputVolume
    observation = session.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
      guard let volume = change.newValue else { return }
      Task { @MainActor in self?.volumeChanged(to: volume) }
    }
  }

  func stop() {
    observation?.invalidate()
    observation = nil
  }

  private func volumeChanged(to volume: Float) {
    guard observation != nil, volume != last else { return }
    last = volume
    onChange()
  }
}
