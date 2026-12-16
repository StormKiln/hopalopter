import Foundation
import GoogleCast
import MWPKit
import os

/// The Cast SDK's own log, relayed into `MagicWoods` / `gck` with everything identifying removed
/// (`CastDiag.redact`: URLs and query strings, IP addresses, host and speaker names, ids and
/// keys), for the diagnostics build only. Off unless the hidden switch is on
/// (`CastDiagSwitches.sdkLogs`, read once at launch): the SDK's log can carry media URLs, which
/// carry the audio key, so `CastController.setUpContext` keeps it off otherwise.
///
/// Only messages about sessions, sockets, heartbeats, resuming, suspending and devices are kept
/// (`CastDiag.isRelayable`). The SDK may call the delegate from any thread, so the speaker names
/// learned from discovery sit behind a lock.
final class CastSDKLogRelay: NSObject, GCKLoggerDelegate, Sendable {
  static let shared = CastSDKLogRelay()

  private let names = OSAllocatedUnfairLock(initialState: Set<String>())

  /// Remembers a speaker's name so it is replaced wherever the SDK prints it. Never logged.
  func learn(_ name: String?) {
    guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), name.count >= 2
    else { return }
    names.withLock { _ = $0.insert(name) }
  }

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

  @objc(logMessage:atLevel:fromFunction:location:)
  func logMessage(
    _ message: String, at level: GCKLoggerLevel, fromFunction function: String, location: String
  ) {
    guard CastDiag.isRelayable(message) else { return }
    let known = names.withLock { Array($0) }
    CastDiag.noteSDK(CastDiag.redact(message, knownNames: known))
  }
}
