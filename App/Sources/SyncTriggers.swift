import Foundation
import MWPKit
import Network
import Observation

/// Feeds the sync engine its background triggers (plan "Sync triggers"): network regained,
/// playback save points (pause, stop, story change) and every 30 s while playing. Launch,
/// foreground, profile edits and "Sync now" are requested by `AppContainer` directly. The
/// engine coalesces everything into at most one run plus one follow-up.
@MainActor final class SyncTriggers {
  private let engine: PlaybackEngine
  private let request: @MainActor (SyncReason) -> Void
  private var policy = SyncTriggerPolicy()
  private var monitor: NWPathMonitor?
  private var ticker: Task<Void, Never>?
  private var pathTask: Task<Void, Never>?
  private var started = false
  /// How often the playing cadence is checked; the policy decides when 30 s have passed.
  static let tickInterval: Duration = .seconds(5)

  init(engine: PlaybackEngine, request: @escaping @MainActor (SyncReason) -> Void) {
    self.engine = engine
    self.request = request
  }

  func start() {
    guard !started else { return }
    started = true
    observePlayback()
    // Updates go through one stream, consumed in order on the main actor (separate Tasks per
    // update could run out of order and miss an offline → online change).
    let (paths, continuation) = AsyncStream.makeStream(of: Bool.self)
    let monitor = NWPathMonitor()
    monitor.pathUpdateHandler = { path in continuation.yield(path.status == .satisfied) }
    monitor.start(queue: DispatchQueue(label: "mwp.sync.path"))
    self.monitor = monitor
    pathTask = Task { [weak self] in
      for await satisfied in paths {
        self?.pathChanged(satisfied: satisfied)
      }
    }
  }

  private func pathChanged(satisfied: Bool) {
    if let reason = policy.pathChanged(satisfied: satisfied) { request(reason) }
  }

  // MARK: Playback

  private func observePlayback() {
    playbackChanged()
    withObservationTracking {
      _ = engine.isPlaying
      _ = engine.current?.id
    } onChange: { [weak self] in
      Task { @MainActor in self?.observePlayback() }
    }
  }

  private func playbackChanged() {
    let snapshot = SyncTriggerPolicy.Playback(
      storyId: engine.current?.id, isPlaying: engine.isPlaying)
    if let reason = policy.playbackChanged(snapshot, now: Date()) { request(reason) }
    if snapshot.isPlaying {
      guard ticker == nil else { return }
      ticker = Task { [weak self] in
        while !Task.isCancelled {
          try? await Task.sleep(for: Self.tickInterval)
          guard let self, !Task.isCancelled else { return }
          self.tick()
        }
      }
    } else {
      ticker?.cancel()
      ticker = nil
    }
  }

  private func tick() {
    if let reason = policy.tick(now: Date(), isPlaying: engine.isPlaying) { request(reason) }
  }
}
