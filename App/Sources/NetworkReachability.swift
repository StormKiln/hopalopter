import Foundation
import Network

/// Whether the device has a usable network path right now, for the player (an undownloaded story
/// can't be played without one). Assumes online until the first path update, which arrives within
/// moments of `init`, so a slow start never blocks streaming.
final class NetworkReachability: @unchecked Sendable {
  private let monitor = NWPathMonitor()
  private let lock = NSLock()
  private var online = true

  init() {
    monitor.pathUpdateHandler = { [weak self] path in
      guard let self else { return }
      self.lock.withLock { self.online = path.status == .satisfied }
    }
    monitor.start(queue: DispatchQueue(label: "mwp.player.path"))
  }

  deinit { monitor.cancel() }

  var isOnline: Bool { lock.withLock { online } }
}
