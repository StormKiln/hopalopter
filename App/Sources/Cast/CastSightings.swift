import Foundation
import GoogleCast
import MWPKit

/// What discovery sees of the speakers, as plain values (`SpeakerSighting`), for deciding whether
/// a lost speaker is safe to join again on its own (`CastSessionModel`): when discovery last
/// saw it, whether an application runs on it, and what its status text says.
///
/// The status text of the speaker our session is connected to is passed on as it changes
/// (`onConnectedStatusText`): it is what our own application shows there, which is how a later
/// sighting of the same text is known to be ours (a speaker running another application says
/// something else). Names and URLs are never kept.
///
/// The SDK delivers listener callbacks on the main thread, so `assumeIsolated` holds.
@MainActor final class CastSightings: NSObject {
  private var latest: [String: SpeakerSighting] = [:]
  /// The speaker the connected session is with (the app's id for it), if any.
  var connectedDeviceID: (@MainActor () -> String?)?
  /// The connected speaker's status text changed (or was seen).
  var onConnectedStatusText: (@MainActor (String) -> Void)?

  func start() {
    guard GCKCastContext.isSharedInstanceInitialized() else { return }
    let discovery = GCKCastContext.sharedInstance().discoveryManager
    discovery.add(self)
    if !discovery.discoveryActive { discovery.startDiscovery() }
  }

  func sighting(_ deviceID: String) -> SpeakerSighting? { latest[deviceID] }

  /// Has discovery look again: every device the SDK finds is reported as it is now, with the time
  /// it was seen. Our own listener is the only thing that notes a sighting, so one that is
  /// older than the wake is never taken for a rescan.
  func rescan() {
    guard GCKCastContext.isSharedInstanceInitialized() else { return }
    let discovery = GCKCastContext.sharedInstance().discoveryManager
    if discovery.discoveryActive { discovery.stopDiscovery() }
    discovery.startDiscovery()
  }

  private func seen(_ device: GCKDevice) {
    let text = device.statusText?.trimmingCharacters(in: .whitespacesAndNewlines)
    let id = device.uniqueID
    latest[id] = SpeakerSighting(
      at: Date(), isIdle: device.status == .idle, isBusy: device.status == .busy,
      statusText: (text?.isEmpty == false) ? text : nil)
    if let text, !text.isEmpty, connectedDeviceID?() == id { onConnectedStatusText?(text) }
  }
}

extension CastSightings: GCKDiscoveryManagerListener {
  @objc(didInsertDevice:atIndex:)
  nonisolated func didInsert(_ device: GCKDevice, at index: UInt) {
    nonisolated(unsafe) let device = device
    MainActor.assumeIsolated { seen(device) }
  }

  @objc(didUpdateDevice:atIndex:)
  nonisolated func didUpdate(_ device: GCKDevice, at index: UInt) {
    nonisolated(unsafe) let device = device
    MainActor.assumeIsolated { seen(device) }
  }

  @objc(didUpdateDevice:atIndex:andMoveToIndex:)
  nonisolated func didUpdate(_ device: GCKDevice, at index: UInt, andMoveTo newIndex: UInt) {
    nonisolated(unsafe) let device = device
    MainActor.assumeIsolated { seen(device) }
  }
}
