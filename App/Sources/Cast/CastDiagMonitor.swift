import AVFoundation
import Foundation
import MWPKit
import UIKit

/// What the Cast diagnostics (`CastDiag`, #149) need from the rest of the app. Plain values only.
struct CastDiagProbes {
  /// Seconds since the resume marker was written; nil when there is none.
  var resumeMarkerAge: @MainActor () -> Double? = { nil }
  /// The playback audio session is active; the quiet volume-watch session is.
  var audio: @MainActor () -> (active: Bool, watchingVolume: Bool) = { (false, false) }
  /// The play button shows Pause (playback is under way, here or on the speaker).
  var showsPause: @MainActor () -> Bool = { false }
}

/// Lifecycle lines of the Cast diagnostics: `launch`, `bg enter` and `fg enter` with a snapshot of
/// what the SDK and the app believe, `bg tick` every 10 s while backgrounded (the last one dates
/// the suspension from inside the app) and `fg snapshot +N s` after coming back. Observes the
/// application's own notifications, so a launch into the background and CarPlay scenes count too.
/// Writes lines only (`CastDiag`): it changes nothing.
@MainActor final class CastDiagMonitor {
  /// The offsets, in seconds after the app came to the front, of the `fg snapshot` lines.
  static let snapshotOffsets: [Int] = [1, 3, 10, 30, 60]
  static let tickInterval: Duration = .seconds(10)

  private let snapshot: @MainActor () -> [(String, String)]
  /// A Cast session exists or the model isn't idle: only then does `bg tick` write.
  private let hasSession: @MainActor () -> Bool
  private let probes: CastDiagProbes
  private var observers: [Task<Void, Never>] = []
  private var tick: Task<Void, Never>?
  private var after: Task<Void, Never>?
  private var backgroundedAt: Date?

  /// `snapshot` is the SDK and model side of a line (it knows the controller and the bridge).
  init(
    probes: CastDiagProbes, hasSession: @escaping @MainActor () -> Bool,
    snapshot: @escaping @MainActor () -> [(String, String)]
  ) {
    self.probes = probes
    self.hasSession = hasSession
    self.snapshot = snapshot
  }

  func start(switches: CastDiagSwitches, sdkHoldsSession: Bool) {
    let state = UIApplication.shared.applicationState
    let age = probes.resumeMarkerAge()
    // `marker=yes`: a session was live when the app last went to the background, so the SDK may
    // resume it at this launch; `no`: there is nothing to resume.
    var fields: [(String, String)] = [
      ("marker", CastDiag.flag(age != nil)),
      ("app", Self.name(of: state)),
      ("sdkSession", CastDiag.flag(sdkHoldsSession)),
      ("markerAge", CastDiag.seconds(age)),
    ]
    fields += switches.fields
    CastDiag.note("launch", fields)
    if state == .background { enteredBackground() }

    observers = [
      observe(UIApplication.didEnterBackgroundNotification) { $0.enteredBackground() },
      observe(UIApplication.willEnterForegroundNotification) { $0.enteredForeground() },
    ]
  }

  private func observe(
    _ name: Notification.Name, _ action: @escaping @MainActor (CastDiagMonitor) -> Void
  ) -> Task<Void, Never> {
    Task { @MainActor [weak self] in
      for await _ in NotificationCenter.default.notifications(named: name).map({ _ in () }) {
        guard let self else { return }
        action(self)
      }
    }
  }

  private func enteredBackground() {
    backgroundedAt = Date()
    after?.cancel()
    var fields = snapshot() + audioFields()
    fields.append(
      ("bgRemaining", CastDiag.seconds(UIApplication.shared.backgroundTimeRemaining)))
    CastDiag.note("bg enter", fields)
    tick?.cancel()
    tick = Task { @MainActor [weak self] in
      var n = 0
      while !Task.isCancelled {
        try? await Task.sleep(for: Self.tickInterval)
        guard !Task.isCancelled, let self else { return }
        guard self.hasSession() else { continue }  // nothing cast, nothing to date
        n += 1
        CastDiag.note(
          "bg tick",
          [
            ("n", String(n)),
            ("bgRemaining", CastDiag.seconds(UIApplication.shared.backgroundTimeRemaining)),
          ])
      }
    }
  }

  private func enteredForeground() {
    tick?.cancel()
    tick = nil
    let away = CastDiag.seconds(since: backgroundedAt, now: Date())
    backgroundedAt = nil
    CastDiag.note("fg enter", snapshot() + audioFields() + [("away", away)])
    after?.cancel()
    after = Task { @MainActor [weak self] in
      var elapsed = 0
      for offset in Self.snapshotOffsets {
        try? await Task.sleep(for: .seconds(offset - elapsed))
        elapsed = offset
        guard !Task.isCancelled, let self else { return }
        CastDiag.note(
          "fg snapshot +\(offset)s",
          self.snapshot() + self.audioFields()
            + [("shows", self.probes.showsPause() ? "pause" : "play")])
      }
    }
  }

  private func audioFields() -> [(String, String)] {
    let audio = probes.audio()
    let category = AVAudioSession.sharedInstance().category.rawValue
      .replacingOccurrences(of: "AVAudioSessionCategory", with: "")
    return [
      ("audioActive", CastDiag.flag(audio.active)),
      ("volumeWatch", CastDiag.flag(audio.watchingVolume)),
      ("audioCategory", category.lowercased()),
    ]
  }

  static func name(of state: UIApplication.State) -> String {
    switch state {
    case .active: "active"
    case .inactive: "inactive"
    case .background: "background"
    @unknown default: "unknown"
    }
  }
}
