import Foundation
import GoogleCast
import MWPKit

/// The Cast SDK's own log, relayed into `MagicWoods` / `gck`, for the diagnostics build only.
/// Off unless the hidden switch is on (`CastDiagSwitches.sdkLogs`, read once at launch): the
/// SDK's log can carry media URLs, which carry the audio key, speaker names and story titles,
/// so `CastController.setUpContext` keeps it off otherwise.
///
/// Only messages about sessions, sockets, heartbeats, resuming, suspending and devices are kept
/// (`CastDiag.isRelayable`), and each is reduced to an allowlist (`CastDiag.allowlisted`): the
/// SDK's own vocabulary, small integers and error domains. Everything else shows as `…`, so no
/// name, title, URL, host, address, id or key can reach the log, whatever shape it comes in.
final class CastSDKLogRelay: NSObject, GCKLoggerDelegate, Sendable {
  static let shared = CastSDKLogRelay()

  /// Starts the relay. Called before the Cast context exists, so its own setup is captured.
  @MainActor func install() {
    let logger = GCKLogger.sharedInstance()
    let filter = GCKLoggerFilter()
    filter.minimumLevel = .info
    logger.filter = filter
    logger.delegate = self  // weak in the SDK: `shared` keeps it alive
    logger.consoleLoggingEnabled = false
    logger.fileLoggingEnabled = false  // a file in the cache directory would hold the raw text
    logger.loggingEnabled = true
  }

  /// The SDK may call this from any thread.
  @objc(logMessage:atLevel:fromFunction:location:)
  func logMessage(
    _ message: String, at level: GCKLoggerLevel, fromFunction function: String, location: String
  ) {
    guard CastDiag.isRelayable(message) else { return }
    CastDiag.noteSDK(CastDiag.allowlisted(message))
  }
}
