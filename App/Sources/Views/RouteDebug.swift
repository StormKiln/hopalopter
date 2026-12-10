import Observation
import SwiftUI

#if DEBUG
  /// What the Now Playing Cast and AirPlay tiles did, for UI tests: the simulator has no Cast
  /// devices and shows no route picker a test can see, so the tests check the tap reached the
  /// tile's action. Compiled out of Release (`make app-build-release` checks the binary).
  @MainActor @Observable final class RouteDebugLog {
    static let shared = RouteDebugLog()
    private(set) var actions: [String] = []
    func record(_ action: String) { actions.append(action) }
  }

  /// An invisible element whose label lists the recorded actions, comma separated.
  struct RouteDebugProbe: View {
    var body: some View {
      Color.clear
        .frame(width: 1, height: 1)
        .accessibilityElement()
        .accessibilityLabel(RouteDebugLog.shared.actions.joined(separator: ","))
        .accessibilityIdentifier("nowplaying.routes.invoked")
    }
  }
#endif

@MainActor enum RouteDebug {
  /// Notes that a tile's action ran (DEBUG builds only).
  static func record(_ action: String) {
    #if DEBUG
      RouteDebugLog.shared.record(action)
    #endif
  }
}
