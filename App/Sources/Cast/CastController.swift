import Foundation
import GoogleCast
import MWPKit
import UIKit
import os

/// Google Cast setup and session events: sets up `GCKCastContext` once at launch, then turns
/// `GCKSessionManagerListener` callbacks into `CastSessionModel` events and points the bridge at
/// the current session's media client. Thin by design: the decisions are in `CastSessionModel`.
@MainActor final class CastController: NSObject {
  private let model: CastSessionModel
  private let volume: CastVolumeModel
  private let bridge: GoogleCastBridge
  private let sightings = CastSightings()
  private var diagMonitor: CastDiagMonitor?
  /// Domains, codes and reasons only (never URLs or names): to tell on a device which way a
  /// session was lost (#101).
  private let log = Logger(subsystem: "MagicWoods", category: "cast")

  /// The hidden diagnostics switches (#149), read once, at launch: a Settings app toggle or a
  /// launch argument (`CastDiagSwitches`). Both off is the shipped behaviour.
  static let diagSwitches = CastDiagSwitches(defaults: .standard)

  /// Once, from `application(_:didFinishLaunchingWithOptions:)`: the Default Media Receiver,
  /// none of the SDK's own media UI (the app has its own Now Playing), SDK logging off (it can
  /// print media URLs, which carry the audio key) unless the diagnostics switch relays it through the allowlist.
  static func setUpContext() {
    guard !GCKCastContext.isSharedInstanceInitialized() else { return }
    // Logging off before the context exists, so setup logs nothing either. The diagnostics
    // switch instead sends it, through an allowlist, to `MagicWoods` / `gck` (`CastSDKLogRelay`).
    if diagSwitches.sdkLogs {
      CastSDKLogRelay.shared.install()
    } else {
      GCKLogger.sharedInstance().loggingEnabled = false
      GCKLogger.sharedInstance().consoleLoggingEnabled = false
    }
    let criteria = GCKDiscoveryCriteria(applicationID: kGCKDefaultMediaReceiverApplicationID)
    let options = GCKCastOptions(discoveryCriteria: criteria)
    // Keep the session while the app is in the background (the speaker keeps playing). Any
    // suspension leaves playback alone; only the SDK's final end brings the story back here.
    // The hidden diagnostics switch can turn this on for an A/B run (`CastDiagSwitches`).
    options.suspendSessionsWhenBackgrounded = diagSwitches.suspendInBackground
    // The phone's volume buttons change only the phone's volume, as in any other app (the SDK
    // would turn them into steps on the speaker). While casting, the app notices a press as a
    // change of the phone's output volume (`PhoneVolumeObserver`) and shows the speaker's
    // volume popup (`CastVolumeHUD`) beside the system's own volume bar.
    options.physicalVolumeButtonsWillControlDeviceVolume = false
    // Joining a speaker again after the connection broke must find our running receiver
    // application and join it, never relaunch it (that would drop what it plays). This is the
    // SDK's default; stated here because the wake relies on it.
    options.launchOptions = GCKLaunchOptions(relaunchIfRunning: false)
    GCKCastContext.setSharedInstanceWith(options)
    GCKCastContext.sharedInstance().useDefaultExpandedMediaControls = false
  }

  /// Nil when the Cast context wasn't set up (it must be, at launch).
  init?(
    model: CastSessionModel, volume: CastVolumeModel, bridge: GoogleCastBridge,
    probes: CastDiagProbes = CastDiagProbes()
  ) {
    guard GCKCastContext.isSharedInstanceInitialized() else { return nil }
    self.model = model
    self.volume = volume
    self.bridge = bridge
    super.init()
    let context = GCKCastContext.sharedInstance()
    let sessions = context.sessionManager
    volume.hooks.setVolume = { [weak sessions] level in
      _ = sessions?.currentCastSession?.setDeviceVolume(level)
    }
    volume.hooks.setMuted = { [weak sessions] muted in
      _ = sessions?.currentCastSession?.setDeviceMuted(muted)
    }
    bridge.onNoStatus = { [weak model] in model?.send(.receiverHadNoStatus) }
    bridge.onUnclaimedMedia = { [weak model] media in _ = model?.send(.receiverReported(media)) }
    // What our own application shows on the speaker (its status text) while our session is
    // connected: a lost speaker is joined again on its own only when it shows the same.
    sightings.connectedDeviceID = { [weak sessions] in
      guard let sessions, sessions.hasConnectedCastSession() else { return nil }
      return sessions.currentCastSession?.device.uniqueID
    }
    sightings.onConnectedStatusText = { [weak model] text in model?.recordSpeakerStatusText(text) }
    sightings.start()  // listens only: discovery starts once a session exists or existed
    sessions.add(self)
    let monitor = CastDiagMonitor(
      probes: probes,
      hasSession: { [weak self] in
        guard let self else { return false }
        return sessions.hasConnectedCastSession() || self.model.state != .idle
      },
      snapshot: { [weak self] in self?.diagSnapshot() ?? [] })
    diagMonitor = monitor
    monitor.start(switches: Self.diagSwitches, sdkHoldsSession: sessions.hasConnectedCastSession())
    // A session the SDK already holds at launch (resumed after a relaunch).
    if let session = sessions.currentCastSession, sessions.hasConnectedCastSession() {
      started(
        session.remoteMediaClient, deviceName: session.device.friendlyName,
        deviceID: session.device.uniqueID, deviceStatusText: session.device.statusText,
        resumed: true)
      volumeStarted(session)
    }
  }

  /// Ends the current Cast session (after a failed handover, or when nothing plays on the
  /// receiver). This is `endSessionAndStopCasting:NO`: the receiver stops anyway when this phone
  /// is its only sender (the SDK: "If only one sender device is connected, the receiver app stops
  /// casting the media and ignores the stopCasting value"); with other senders connected it keeps
  /// playing for them. The model therefore never calls it while something plays there that
  /// isn't ours.
  func endSession() {
    GCKCastContext.sharedInstance().sessionManager.endSession()
  }

  /// Started or resumed: the bridge follows the client, and the model learns what the receiver
  /// has loaded (to adopt it after a suspension).
  private func started(
    _ client: GCKRemoteMediaClient?, deviceName: String?, deviceID: String?,
    deviceStatusText: String?, resumed: Bool
  ) {
    // A speaker joined again after the session was lost is taken over like a resumed one: the
    // queue we loaded is still on it.
    let resumed = resumed || model.isRejoining
    sightings.ensureDiscovery()  // a session now exists: its speaker may have to be found again
    bridge.attach(client, resumed: resumed)
    // Only a resumed session can have a story of ours on the speaker; its status may still be
    // on the way.
    if resumed {
      bridge.expectReceiverMedia()
      // A new client holds no status yet; the receiver's answer is the first the app hears.
      bridge.requestStatus()
    }
    // What our application shows on this speaker, if it says: recorded again when it changes.
    let trimmed = deviceStatusText?.trimmingCharacters(in: .whitespacesAndNewlines)
    let shown = trimmed.flatMap { $0.isEmpty ? nil : $0 }
    model.recordSpeakerStatusText(shown)
    log.info(
      "session started or resumed: status text known \(shown != nil, privacy: .public), resumed \(resumed, privacy: .public), receiver status known \(self.bridge.receiverMedia()?.status != nil, privacy: .public)"
    )
    model.send(
      .started(
        deviceName: Self.displayName(deviceName), receiver: bridge.receiverMedia(),
        resumed: resumed, deviceID: deviceID))
  }

  /// What the SDK, the bridge and the model hold right now, as `cast-diag` fields (#149): the
  /// state of the connection, the receiver's last status and how old it is, discovery.
  private func diagSnapshot() -> [(String, String)] {
    let context = GCKCastContext.sharedInstance()
    let sessions = context.sessionManager
    let discovery = context.discoveryManager
    let deviceID = sessions.currentCastSession?.device.uniqueID
    var fields: [(String, String)] = [
      ("casting", CastDiag.flag(model.statusLine != nil)),
      ("model", model.state.diagName),
      ("detached", CastDiag.flag(model.isDetached)),
      ("rejoining", CastDiag.flag(model.isRejoining)),
      ("connectionState", String(sessions.connectionState.rawValue)),
      ("sessionConnected", CastDiag.flag(sessions.hasConnectedCastSession())),
    ]
    fields += bridge.diagFields(now: Date())
    fields += [
      ("discovery", CastDiag.flag(discovery.discoveryActive)),
      ("devices", String(discovery.deviceCount)),
      ("speaker", CastDiag.speakerHash(deviceID)),
      (
        "speakerListed",
        deviceID.map { CastDiag.flag(discovery.device(withUniqueID: $0) != nil) } ?? "none"
      ),
    ]
    return fields
  }

  /// What a lock-screen or CarPlay command's line adds (#149): the app's state, the SDK's
  /// connection state and whether the remote media client is connected.
  func diagCommandFields() -> [(String, String)] {
    let sessions = GCKCastContext.sharedInstance().sessionManager
    let client = sessions.currentCastSession?.remoteMediaClient
    return [
      ("app", CastDiagMonitor.name(of: UIApplication.shared.applicationState)),
      ("connectionState", String(sessions.connectionState.rawValue)),
      ("remoteClient", client.map { CastDiag.flag($0.connected) } ?? "none"),
    ]
  }

  /// One line for a session manager callback: which one, the speaker as a short hash, and the
  /// reason or the error's domain and code.
  private func diag(_ callback: String, speaker id: String?, _ extra: [(String, String)] = []) {
    CastDiag.note("sdk \(callback)", [("speaker", CastDiag.speakerHash(id))] + extra)
  }

  private func ended(error: Error?) {
    if let error {
      let nsError = error as NSError
      let isCastError = nsError.domain == kGCKErrorDomain
      log.error(
        "session ended with an error: domain \(nsError.domain, privacy: .public) code \(nsError.code, privacy: .public)"
      )
      model.send(.endReported(CastSessionEndError(code: nsError.code, isCastError: isCastError)))
    } else {
      log.error("session ended without an error")
    }
    model.send(.ended)
    bridge.attach(nil)
    volume.sessionEnded()
  }

  /// The speaker's volume and what its volume control can do, as the session reports them.
  private func volumeStarted(_ session: GCKCastSession) {
    let traits = session.traits.map {
      CastVolumeTraits(
        minimum: $0.minimumVolume, maximum: $0.maximumVolume, increment: $0.volumeIncrement,
        supportsMuting: $0.supportsMuting)
    }
    volume.sessionStarted(
      volume: session.currentDeviceVolume, muted: session.currentDeviceMuted,
      traits: traits ?? CastVolumeTraits())
  }

  private nonisolated static func suspendReason(_ reason: GCKConnectionSuspendReason)
    -> CastSuspendReason
  {
    switch reason {
    case .appBackgrounded: .appBackgrounded
    case .networkError: .networkError
    case .networkNotReachable: .networkNotReachable
    case .appTerminated: .appTerminated
    default: .other
    }
  }

  /// The suspend reason as a word (the SDK's raw values are not self-explanatory in a log).
  private nonisolated static func diagReasonName(_ reason: GCKConnectionSuspendReason) -> String {
    switch reason {
    case .appBackgrounded: "appBackgrounded"
    case .networkError: "networkError"
    case .networkNotReachable: "networkNotReachable"
    case .appTerminated: "appTerminated"
    default: "other\(reason.rawValue)"
    }
  }

  private static func displayName(_ friendlyName: String?) -> String {
    let name = friendlyName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return name.isEmpty ? "a speaker" : name
  }
}

// The SDK calls its listeners on the main thread (all framework callbacks are delivered on
// main), so `MainActor.assumeIsolated` holds; SDK objects stay outside, plain values go in.
extension CastController: GCKSessionManagerListener {
  @objc(sessionManager:willStartCastSession:)
  nonisolated func sessionManager(_ manager: GCKSessionManager, willStart session: GCKCastSession) {
    let deviceID = session.device.uniqueID
    MainActor.assumeIsolated {
      diag("willStart", speaker: deviceID)
      _ = model.send(.starting)
    }
  }

  @objc(sessionManager:didStartCastSession:)
  nonisolated func sessionManager(_ manager: GCKSessionManager, didStart session: GCKCastSession) {
    nonisolated(unsafe) let client = session.remoteMediaClient
    let name = session.device.friendlyName
    let deviceID = session.device.uniqueID
    let statusText = session.device.statusText
    nonisolated(unsafe) let session = session
    MainActor.assumeIsolated {
      diag("didStart", speaker: deviceID)
      started(
        client, deviceName: name, deviceID: deviceID, deviceStatusText: statusText, resumed: false)
      volumeStarted(session)
    }
  }

  @objc(sessionManager:didFailToStartCastSession:withError:)
  nonisolated func sessionManager(
    _ manager: GCKSessionManager, didFailToStart session: GCKCastSession, withError error: Error
  ) {
    // The error was dropped before #149's diagnostics: only its domain and code are kept.
    let deviceID = session.device.uniqueID
    let error = error as NSError
    MainActor.assumeIsolated {
      diag("didFailToStart", speaker: deviceID, error.castDiagFields)
      _ = model.send(.startFailed)
    }
  }

  @objc(sessionManager:willResumeCastSession:)
  nonisolated func sessionManager(
    _ manager: GCKSessionManager, willResumeCastSession session: GCKCastSession
  ) {
    let deviceID = session.device.uniqueID
    let name = session.device.friendlyName
    MainActor.assumeIsolated {
      diag("willResume", speaker: deviceID)
      _ = model.send(.resuming(deviceName: Self.displayName(name), deviceID: deviceID))
    }
  }

  @objc(sessionManager:didResumeCastSession:)
  nonisolated func sessionManager(
    _ manager: GCKSessionManager, didResumeCastSession session: GCKCastSession
  ) {
    nonisolated(unsafe) let client = session.remoteMediaClient
    let name = session.device.friendlyName
    let deviceID = session.device.uniqueID
    let statusText = session.device.statusText
    nonisolated(unsafe) let session = session
    MainActor.assumeIsolated {
      diag("didResume", speaker: deviceID)
      started(
        client, deviceName: name, deviceID: deviceID, deviceStatusText: statusText, resumed: true)
      volumeStarted(session)
    }
  }

  @objc(sessionManager:willEndCastSession:)
  nonisolated func sessionManager(_ manager: GCKSessionManager, willEnd session: GCKCastSession) {
    let deviceID = session.device.uniqueID
    MainActor.assumeIsolated {
      diag("willEnd", speaker: deviceID)
      bridge.sessionWasInterrupted()
      _ = model.send(.ending)
    }
  }

  @objc(sessionManager:didEndCastSession:withError:)
  nonisolated func sessionManager(
    _ manager: GCKSessionManager, didEnd session: GCKCastSession, withError error: Error?
  ) {
    let error = error as NSError?
    let deviceID = session.device.uniqueID
    MainActor.assumeIsolated {
      diag("didEnd", speaker: deviceID, error?.castDiagFields ?? [("error", "none")])
      ended(error: error)
    }
  }

  @objc(sessionManager:didSuspendCastSession:withReason:)
  nonisolated func sessionManager(
    _ manager: GCKSessionManager, didSuspend session: GCKCastSession,
    with reason: GCKConnectionSuspendReason
  ) {
    // Whatever the reason, nothing moves until the SDK resumes or ends the session.
    let mapped = Self.suspendReason(reason)
    let deviceID = session.device.uniqueID
    MainActor.assumeIsolated {
      diag("didSuspend", speaker: deviceID, [("reason", Self.diagReasonName(reason))])
      log.error("session suspended, reason \(reason.rawValue, privacy: .public)")
      bridge.sessionWasInterrupted()
      _ = model.send(.suspendReported(mapped))
      _ = model.send(.suspended)
      volume.sessionEnded()  // the speaker can't be reached: no slider, buttons back to the phone
    }
  }

  /// Any change of the speaker's volume or mute: from the buttons (the SDK sends the step and the
  /// receiver reports the new volume), the slider, another phone or the speaker itself.
  @objc(sessionManager:castSession:didReceiveDeviceVolume:muted:)
  nonisolated func sessionManager(
    _ manager: GCKSessionManager, castSession session: GCKCastSession,
    didReceiveDeviceVolume volume: Float, muted: Bool
  ) {
    MainActor.assumeIsolated {
      CastDiag.note("sdk didReceiveDeviceVolume", [("muted", CastDiag.flag(muted))])
      self.volume.received(volume: volume, muted: muted)
    }
  }

  // Observed only (#149): nothing in the app reacts to these.
  @objc(sessionManager:castSession:didReceiveDeviceStatus:)
  nonisolated func sessionManager(
    _ manager: GCKSessionManager, castSession session: GCKCastSession,
    didReceiveDeviceStatus statusText: String?
  ) {
    let deviceID = session.device.uniqueID
    let known = statusText?.isEmpty == false
    MainActor.assumeIsolated {
      diag("didReceiveDeviceStatus", speaker: deviceID, [("textKnown", CastDiag.flag(known))])
    }
  }

  @objc(sessionManager:session:didUpdateDevice:)
  nonisolated func sessionManager(
    _ manager: GCKSessionManager, session: GCKSession, didUpdate device: GCKDevice
  ) {
    let deviceID = device.uniqueID
    MainActor.assumeIsolated { diag("didUpdateDevice", speaker: deviceID) }
  }
}

// MARK: - Stopping, and moving to another speaker

/// What the Cast SDK (4.8.6) does here, which `CastSessionModel` relies on:
/// - `startSessionWithDevice:` "returns NO if there is a session currently established". The
///   SDK's own Cast dialog, when a speaker is picked, only calls `startSessionWithDevice:`
///   (`-[GCKCastUISubcontext didSelectDevice:]`), so picking another speaker in it while casting
///   does nothing: the app offers its own "move to" instead (`CastSpeakersSheet`).
/// - `endSession` is `endSessionAndStopCasting:NO`; `endSessionAndStopCasting:` "Ends the current
///   session and stops casting if one sender device is connected"; with `YES` the receiver stops
///   even when other senders are connected.
/// - The session manager tells listeners `didEndCastSession` before it lets the session go
///   (`notifyDidEndSession:error:` runs before `releaseSession:` in
///   `session:didEndWithError:willTryToResume:`), so a new session can only be started after that
///   callback has returned. The model's `.ended` handling runs on a later main-actor turn.
extension CastController {
  /// Ends the session and stops the speaker (the user asked, or is moving to another speaker).
  /// The SDK's `willEnd`/`didEnd` then bring the story back here, paused.
  func stopCasting() {
    GCKCastContext.sharedInstance().sessionManager.endSessionAndStopCasting(true)
  }

  /// Leaves the session without asking the receiver to stop (`endSessionAndStopCasting:NO`): the
  /// user's Stop casting while the session's media isn't ours. The SDK still stops the receiver
  /// when this phone is its only sender; the app does not call this for anything but the user's
  /// own word.
  func disconnect() {
    GCKCastContext.sharedInstance().sessionManager.endSession()
  }

  /// What discovery saw of the speaker `deviceID` (its `GCKDevice.uniqueID`), as of its last
  /// callback; nil when it hasn't.
  func sighting(deviceID: String) -> SpeakerSighting? { sightings.sighting(deviceID) }

  /// Has discovery look again, so a sighting after this is a fresh one.
  func rescanSpeakers() { sightings.rescan() }

  /// The lost speaker's verdict is settled: the active scan is over.
  func rescanFinished() { sightings.rescanFinished() }

  /// Asks the receiver for its status, and treats the one it reports next as the session's first.
  func refreshReceiver() {
    bridge.expectReceiverMedia()
    bridge.requestStatus()
    // The session is followed again: its speaker's volume is too.
    let sessions = GCKCastContext.sharedInstance().sessionManager
    if let session = sessions.currentCastSession, sessions.hasConnectedCastSession() {
      volumeStarted(session)
    }
  }

  /// The session stays connected but the story is not on this speaker (its media isn't ours):
  /// no volume slider or buttons for it.
  func speakerLeft() { volume.sessionEnded() }

  func receiverMedia() -> ReceiverMedia? { bridge.receiverMedia() }

  /// How long a connected receiver has to answer after a wake.
  private static let answerLimit = Duration.seconds(3)

  func receiverAnswers() async -> Bool {
    await bridge.receiverAnswers(within: Self.answerLimit)
  }

  /// The session's connection is dead though the SDK calls it connected: suspended for a network
  /// error, the SDK reconnects it as it does when it finds that out itself.
  func reconnectSession() -> Bool {
    let started = GCKCastContext.sharedInstance().sessionManager.suspendSession(with: .networkError)
    CastDiag.note("reconnect session", [("started", CastDiag.flag(started))])
    return started
  }

  /// Starts a session with the discovered speaker `deviceID` (its `GCKDevice.uniqueID`). False
  /// when it isn't discovered (any more), or the SDK refused (a session still exists).
  func startSession(deviceID: String) -> Bool {
    let context = GCKCastContext.sharedInstance()
    guard let device = context.discoveryManager.device(withUniqueID: deviceID) else {
      return false
    }
    return context.sessionManager.startSession(with: device)
  }
}
