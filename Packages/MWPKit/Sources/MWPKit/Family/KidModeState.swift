import Foundation
import Observation

/// Whether this device is in kid mode: off, or on for one profile. Stored per device in
/// UserDefaults (never synced, no outbox row), and read when it is created so the app can open
/// straight into kid mode after a force-quit. While on, `ListenerSelection` is that profile and
/// cannot be changed. One profile only: no group listening in v1.
///
/// This is the state only. Entering and leaving go through `ListenerSelection`
/// (`enterKidMode(profileId:gate:)`, `exitKidMode(gate:)`), which knows which profiles exist and
/// needs an unlocked grown-up gate for each.
@MainActor @Observable
public final class KidModeState {
  public static let defaultsKey = "mwp.kidMode.profile"
  public static let removedNoticeKey = "mwp.kidMode.removedNotice"
  /// What a grown-up sees when kid mode ended because its listener was deleted.
  public static let removedMessage = "The listener for kid mode was removed"

  public enum Mode: Equatable, Sendable {
    case off
    case on(profileId: String)
  }

  public private(set) var mode: Mode
  /// Kid mode turned itself off because its profile was removed, and no grown-up has seen the
  /// notice yet. Kept across a relaunch until `acknowledgeRemoved()`.
  public private(set) var removedNoticePending: Bool
  @ObservationIgnored private let defaults: UserDefaults

  public init(defaults: UserDefaults) {
    self.defaults = defaults
    if let id = defaults.string(forKey: Self.defaultsKey), !id.isEmpty {
      mode = .on(profileId: id)
    } else {
      mode = .off
    }
    removedNoticePending = defaults.bool(forKey: Self.removedNoticeKey)
  }

  public var isOn: Bool { profileId != nil }

  public var profileId: String? {
    if case .on(let id) = mode { return id }
    return nil
  }

  /// Turns kid mode on for `profileId`. Callers check that the profile exists
  /// (`ListenerSelection.enterKidMode(profileId:gate:)`).
  func enter(profileId: String) {
    mode = .on(profileId: profileId)
    defaults.set(profileId, forKey: Self.defaultsKey)
    setNotice(false)
  }

  /// A grown-up left kid mode.
  func exit() {
    mode = .off
    defaults.removeObject(forKey: Self.defaultsKey)
  }

  /// The kid's profile is gone: off, with a notice for the next grown-up.
  func listenerRemoved() {
    exit()
    setNotice(true)
  }

  /// This device joined another family: nothing of the old one's kid mode is left, and no notice
  /// about a listener that was never in the new one.
  func reset() {
    exit()
    setNotice(false)
  }

  /// A grown-up has seen "The listener for kid mode was removed".
  public func acknowledgeRemoved() { setNotice(false) }

  private func setNotice(_ pending: Bool) {
    removedNoticePending = pending
    if pending {
      defaults.set(true, forKey: Self.removedNoticeKey)
    } else {
      defaults.removeObject(forKey: Self.removedNoticeKey)
    }
  }
}
