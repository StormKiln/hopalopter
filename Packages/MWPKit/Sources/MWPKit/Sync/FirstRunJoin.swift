import Foundation

/// The first-run "Join your family" start: a device that is not paired and has no listeners yet.
/// It can be put aside to look around, and then stays out of the way (never shown again on this
/// device unless the app is reinstalled), so it is offered once, not at every launch.
public enum FirstRunJoin {
  public static let dismissedKey = "mwp.firstRun.joinDismissed"

  /// Shown only while nothing says this device has a family or has been started on its own:
  /// unpaired (and the Keychain readable), nobody added, and not put aside before.
  public static func shouldShow(
    credentials: SyncCredentialsLoad, hasListeners: Bool, dismissed: Bool
  ) -> Bool {
    credentials == .notPaired && !hasListeners && !dismissed
  }

  public static func isDismissed(_ defaults: UserDefaults) -> Bool {
    defaults.bool(forKey: dismissedKey)
  }

  public static func dismiss(_ defaults: UserDefaults) {
    defaults.set(true, forKey: dismissedKey)
  }

  /// What the screen says about the unpaired state: stories need the family's code (the audio
  /// key comes with it), so there is nothing to play until this device has joined.
  public static let title = "Join your family"
  public static let explanation =
    "Magic Woods stories play once this device has joined your family. "
    + "Grown-ups get the code from whoever set up Magic Woods."
  public static let honesty =
    "You can look around first, but stories can't play until this device has joined."
}
