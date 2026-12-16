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
  /// `passiveScan` as it was before `rescan` made it active.
  private var passiveBefore: Bool?
  /// The speaker the connected session is with (the app's id for it), if any.
  var connectedDeviceID: (@MainActor () -> String?)?
  /// The connected speaker's status text changed (or was seen).
  var onConnectedStatusText: (@MainActor (String) -> Void)?

  /// Listens to discovery without starting it: a family that never casts must not be asked for
  /// Local Network access at launch (the SDK keeps discovery off until the Cast button is used).
  func start() {
    guard GCKCastContext.isSharedInstanceInitialized() else { return }
    GCKCastContext.sharedInstance().discoveryManager.add(self)
  }

  /// A Cast session exists or existed (a resumed one, or a lost one): speakers are looked for so
  /// a sighting can say what runs on the one we need.
  func ensureDiscovery() {
    guard GCKCastContext.isSharedInstanceInitialized() else { return }
    let discovery = GCKCastContext.sharedInstance().discoveryManager
    if !discovery.discoveryActive { discovery.startDiscovery() }
  }

  func sighting(_ deviceID: String) -> SpeakerSighting? { latest[deviceID] }

  /// A speaker was lost: discovery runs (started if it wasn't) with an active scan (the SDK's
  /// passive one gives staler results). A running discovery is never stopped and started again:
  /// that would empty the list the speakers sheet shows. The SDK reports devices again as it
  /// scans (it restarts discovery itself when the app comes to the front), and a sighting is
  /// only taken as fresh if it came after the wake.
  func rescan() {
    guard GCKCastContext.isSharedInstanceInitialized() else { return }
    let discovery = GCKCastContext.sharedInstance().discoveryManager
    if passiveBefore == nil { passiveBefore = discovery.passiveScan }
    discovery.passiveScan = false
    ensureDiscovery()
  }

  /// The verdict on the lost speaker is settled: the scan goes back to what it was.
  func rescanFinished() {
    guard let passive = passiveBefore, GCKCastContext.isSharedInstanceInitialized() else { return }
    passiveBefore = nil
    GCKCastContext.sharedInstance().discoveryManager.passiveScan = passive
  }

  private func seen(_ device: GCKDevice, _ callback: String) {
    CastSDKLogRelay.shared.learn(device.friendlyName)
    CastDiag.note(
      "discovery \(callback)",
      [
        ("speaker", CastDiag.speakerHash(device.uniqueID)),
        ("idle", CastDiag.flag(device.status == .idle)),
        ("busy", CastDiag.flag(device.status == .busy)),
        ("textKnown", CastDiag.flag(device.statusText?.isEmpty == false)),
      ])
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
    MainActor.assumeIsolated { seen(device, "didInsert") }
  }

  @objc(didUpdateDevice:atIndex:)
  nonisolated func didUpdate(_ device: GCKDevice, at index: UInt) {
    nonisolated(unsafe) let device = device
    MainActor.assumeIsolated { seen(device, "didUpdate") }
  }

  @objc(didUpdateDevice:atIndex:andMoveToIndex:)
  nonisolated func didUpdate(_ device: GCKDevice, at index: UInt, andMoveTo newIndex: UInt) {
    nonisolated(unsafe) let device = device
    MainActor.assumeIsolated { seen(device, "didUpdateAndMove") }
  }

  // Observed only (#149).
  @objc(didRemoveDevice:atIndex:)
  nonisolated func didRemove(_ device: GCKDevice, at index: UInt) {
    let deviceID = device.uniqueID
    MainActor.assumeIsolated {
      CastDiag.note("discovery didRemove", [("speaker", CastDiag.speakerHash(deviceID))])
    }
  }
}
