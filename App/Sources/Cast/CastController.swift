import Foundation
import GoogleCast
import MWPKit

/// Google Cast setup and session events: sets up `GCKCastContext` once at launch, then turns
/// `GCKSessionManagerListener` callbacks into `CastSessionModel` events and points the bridge at
/// the current session's media client. Thin by design: the decisions are in `CastSessionModel`.
@MainActor final class CastController: NSObject {
  private let model: CastSessionModel
  private let bridge: GoogleCastBridge

  /// Once, from `application(_:didFinishLaunchingWithOptions:)`: the Default Media Receiver,
  /// none of the SDK's own media UI (the app has its own Now Playing), SDK logging off (it can
  /// print media URLs, which carry the audio key).
  static func setUpContext() {
    guard !GCKCastContext.isSharedInstanceInitialized() else { return }
    // Logging off before the context exists, so setup logs nothing either.
    GCKLogger.sharedInstance().loggingEnabled = false
    GCKLogger.sharedInstance().consoleLoggingEnabled = false
    let criteria = GCKDiscoveryCriteria(applicationID: kGCKDefaultMediaReceiverApplicationID)
    let options = GCKCastOptions(discoveryCriteria: criteria)
    // Keep the session while the app is in the background (the speaker keeps playing). Any
    // suspension leaves playback alone; only the SDK's final end brings the story back here.
    options.suspendSessionsWhenBackgrounded = false
    GCKCastContext.setSharedInstanceWith(options)
    GCKCastContext.sharedInstance().useDefaultExpandedMediaControls = false
  }

  /// Nil when the Cast context wasn't set up (it must be, at launch).
  init?(model: CastSessionModel, bridge: GoogleCastBridge) {
    guard GCKCastContext.isSharedInstanceInitialized() else { return nil }
    self.model = model
    self.bridge = bridge
    super.init()
    let context = GCKCastContext.sharedInstance()
    let sessions = context.sessionManager
    bridge.onUnclaimedMedia = { [weak model] media in _ = model?.send(.receiverReported(media)) }
    sessions.add(self)
    // A session the SDK already holds at launch (resumed after a relaunch).
    if let session = sessions.currentCastSession, sessions.hasConnectedCastSession() {
      started(session.remoteMediaClient, deviceName: session.device.friendlyName, resumed: true)
    }
  }

  /// Ends the current Cast session (after a failed handover). Keeps the receiver app running.
  func endSession() {
    GCKCastContext.sharedInstance().sessionManager.endSession()
  }

  /// Started or resumed: the bridge follows the client, and the model learns what the receiver
  /// has loaded (to adopt it after a suspension).
  private func started(
    _ client: GCKRemoteMediaClient?, deviceName: String?, resumed: Bool
  ) {
    bridge.attach(client, resumed: resumed)
    // Only a resumed session can have a story of ours on the speaker; its status may still be
    // on the way.
    if resumed { bridge.expectReceiverMedia() }
    model.send(
      .started(
        deviceName: Self.displayName(deviceName), receiver: bridge.receiverMedia(),
        resumed: resumed))
  }

  private func ended() {
    model.send(.ended)
    bridge.attach(nil)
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
    MainActor.assumeIsolated { _ = model.send(.starting) }
  }

  @objc(sessionManager:didStartCastSession:)
  nonisolated func sessionManager(_ manager: GCKSessionManager, didStart session: GCKCastSession) {
    nonisolated(unsafe) let client = session.remoteMediaClient
    let name = session.device.friendlyName
    MainActor.assumeIsolated { started(client, deviceName: name, resumed: false) }
  }

  @objc(sessionManager:didFailToStartCastSession:withError:)
  nonisolated func sessionManager(
    _ manager: GCKSessionManager, didFailToStart session: GCKCastSession, withError error: Error
  ) {
    MainActor.assumeIsolated { _ = model.send(.startFailed) }
  }

  @objc(sessionManager:willResumeCastSession:)
  nonisolated func sessionManager(
    _ manager: GCKSessionManager, willResumeCastSession session: GCKCastSession
  ) {
    MainActor.assumeIsolated { _ = model.send(.starting) }
  }

  @objc(sessionManager:didResumeCastSession:)
  nonisolated func sessionManager(
    _ manager: GCKSessionManager, didResumeCastSession session: GCKCastSession
  ) {
    nonisolated(unsafe) let client = session.remoteMediaClient
    let name = session.device.friendlyName
    MainActor.assumeIsolated { started(client, deviceName: name, resumed: true) }
  }

  @objc(sessionManager:willEndCastSession:)
  nonisolated func sessionManager(_ manager: GCKSessionManager, willEnd session: GCKCastSession) {
    MainActor.assumeIsolated { _ = model.send(.ending) }
  }

  @objc(sessionManager:didEndCastSession:withError:)
  nonisolated func sessionManager(
    _ manager: GCKSessionManager, didEnd session: GCKCastSession, withError error: Error?
  ) {
    MainActor.assumeIsolated { ended() }
  }

  @objc(sessionManager:didSuspendCastSession:withReason:)
  nonisolated func sessionManager(
    _ manager: GCKSessionManager, didSuspend session: GCKCastSession,
    with reason: GCKConnectionSuspendReason
  ) {
    // Whatever the reason, nothing moves until the SDK resumes or ends the session.
    MainActor.assumeIsolated { _ = model.send(.suspended) }
  }
}
