import GoogleCast

/// Opens the Cast SDK's device chooser from a button of our own (the Now Playing tile).
///
/// The tile used to lay an invisible `GCKUICastButton` over itself and rely on a tap reaching it.
/// A real button that calls this is a plain SwiftUI tap target that cannot be missed, and it also
/// works when the SDK hides its own button (no Wi-Fi) or has no devices yet: the dialog then says
/// so itself ("no devices found"), instead of nothing happening.
@MainActor enum CastChooser {
  /// Shows the chooser. False when the Cast context was never set up (it must be, at launch).
  static func present() -> Bool {
    guard GCKCastContext.isSharedInstanceInitialized() else { return false }
    let context = GCKCastContext.sharedInstance()
    // `startDiscoveryAfterFirstTapOnCastButton` (the SDK's default) keeps discovery off until
    // the SDK's own button is tapped for the first time; with no such tap the chooser would
    // search nothing. Start it here (the system asks for local network access, whose reason
    // is in Info.plist) before the dialog lists what it finds.
    if !context.discoveryManager.discoveryActive { context.discoveryManager.startDiscovery() }
    context.presentCastDialog()
    return true
  }
}
