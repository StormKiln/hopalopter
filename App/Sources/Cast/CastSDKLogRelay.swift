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
/// learned from discovery sit behind a lock. Messages before `arm()` wait for those names.
final class CastSDKLogRelay: NSObject, GCKLoggerDelegate, Sendable {
  static let shared = CastSDKLogRelay()

  private struct State {
    var installed = false
    /// Armed once the speakers the SDK already knows at launch have been learned; until then
    /// messages wait (raw, in memory only) so they are redacted with those names.
    var armed = false
    var names = Set<String>()
    var pending: [String] = []
  }
  private let state = OSAllocatedUnfairLock(initialState: State())
  /// Messages held before `arm()`; the setup of the SDK is chatty, so only the first ones.
  private static let maxPending = 200

  /// Remembers a speaker's name so it is replaced wherever the SDK prints it. Never logged.
  /// Does nothing while the relay is off (no name is kept in memory for nothing).
  func learn(_ name: String?) {
    guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), name.count >= 2
    else { return }
    state.withLock { if $0.installed { $0.names.insert(name) } }
  }

  /// The speakers the SDK knew at launch (the resumed session's, the discovered ones) are
  /// learned: the messages held since the SDK's setup are relayed now, redacted with them.
  func arm() {
    let (held, names) = state.withLock { state -> ([String], [String]) in
      guard state.installed, !state.armed else { return ([], []) }
      state.armed = true
      defer { state.pending = [] }
      return (state.pending, Array(state.names))
    }
    for message in held { CastDiag.noteSDK(CastDiag.redact(message, knownNames: names)) }
  }

  /// Starts the relay. Called before the Cast context exists, so its own setup is captured.
  @MainActor func install() {
    state.withLock { $0.installed = true }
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
    let known = state.withLock { state -> [String]? in
      guard state.armed else {
        if state.pending.count < Self.maxPending { state.pending.append(message) }
        return nil
      }
      return Array(state.names)
    }
    guard let known else { return }
    CastDiag.noteSDK(CastDiag.redact(message, knownNames: known))
  }
}
