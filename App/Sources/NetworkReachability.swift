import Foundation
import MWPKit
import Network

/// The device's network path right now: for the player (an undownloaded story can't be played
/// without a path) and for downloads (which wait for Wi-Fi unless cellular is allowed).
/// `isOnline` assumes online until the first path update, which arrives within moments of
/// `init`, so a slow start never blocks streaming; `link` assumes offline until then, so a
/// Wi-Fi-only download never starts over a connection that turns out to be cellular.
final class NetworkReachability: @unchecked Sendable {
  private let monitor = NWPathMonitor()
  private let lock = NSLock()
  private var online = true
  private var currentLink = DownloadLink.offline
  private var constrained = false
  private var changed: (@Sendable () -> Void)?

  init() {
    monitor.pathUpdateHandler = { [weak self] path in
      guard let self else { return }
      let link: DownloadLink =
        path.status != .satisfied ? .offline
        // Cellular, or a Personal Hotspot: either way, someone's data plan.
        : path.isExpensive ? .cellular : .wifi
      let notify = self.lock.withLock { () -> (@Sendable () -> Void)? in
        self.online = path.status == .satisfied
        let moved = self.currentLink != link || self.constrained != path.isConstrained
        self.currentLink = link
        self.constrained = path.isConstrained
        return moved ? self.changed : nil
      }
      notify?()
    }
    monitor.start(queue: DispatchQueue(label: "mwp.player.path"))
  }

  deinit { monitor.cancel() }

  var isOnline: Bool { lock.withLock { online } }

  /// The connection downloads would use.
  var link: DownloadLink { lock.withLock { currentLink } }

  /// Low Data Mode is on for the path (Wi-Fi or cellular): automatic downloads wait.
  var isConstrained: Bool { lock.withLock { constrained } }

  /// Called (on a background queue) when `link` or `isConstrained` changes.
  func onLinkChange(_ handler: @escaping @Sendable () -> Void) {
    lock.withLock { changed = handler }
  }
}
