import Foundation
import GoogleCast
import Observation

/// A speaker or TV the Cast SDK has discovered. `id` is the SDK's `GCKDevice.uniqueID`.
struct CastSpeaker: Identifiable, Equatable {
  let id: String
  let name: String
}

/// The discovered speakers other than the one the current session is on, kept up to date while
/// observed (`start`/`stop`). Feeds "Move to another speaker" (`CastSpeakersSheet`).
///
/// The SDK delivers discovery callbacks on the main thread ("all methods and callbacks of the
/// framework must be invoked/are invoked on the main thread"), so `assumeIsolated` holds.
@MainActor @Observable final class CastSpeakerList: NSObject {
  private(set) var speakers: [CastSpeaker] = []
  @ObservationIgnored private var observing = false

  /// Starts discovery if it isn't running (the SDK keeps it off until its own button is used,
  /// and after a relaunch) and follows the list.
  func start() {
    guard !observing, GCKCastContext.isSharedInstanceInitialized() else { return }
    observing = true
    let discovery = GCKCastContext.sharedInstance().discoveryManager
    discovery.add(self)
    if !discovery.discoveryActive { discovery.startDiscovery() }
    refresh()
  }

  /// Stops following the list. Discovery stays on, even when `start` turned it on:
  /// - the move asked for in the sheet looks its speaker up by id
  ///   (`CastController.startSession(deviceID:)`) only after the old session has ended, by which
  ///   time the sheet is gone;
  /// - the SDK runs discovery itself whenever the app is in the foreground once it has been
  ///   started, and pauses it in the background ("It is generally not necessary for the
  ///   application to call GCKDiscoveryManager::startDiscovery and
  ///   GCKDiscoveryManager::stopDiscovery, except as an optimization measure"), as after
  ///   `CastChooser`.
  func stop() {
    guard observing else { return }
    observing = false
    GCKCastContext.sharedInstance().discoveryManager.remove(self)
  }

  private func refresh() {
    let context = GCKCastContext.sharedInstance()
    let discovery = context.discoveryManager
    let current = context.sessionManager.currentCastSession?.device.uniqueID
    speakers = (0..<discovery.deviceCount)
      .map { discovery.device(at: $0) }
      .filter { $0.uniqueID != current }
      .map { device in
        let name = device.friendlyName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return CastSpeaker(id: device.uniqueID, name: name.isEmpty ? "A speaker" : name)
      }
  }
}

extension CastSpeakerList: GCKDiscoveryManagerListener {
  nonisolated func didUpdateDeviceList() {
    MainActor.assumeIsolated { refresh() }
  }
}
