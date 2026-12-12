import AVFoundation
import Foundation

/// `AudioPlayer` over a single `AVPlayer`. The engine drives sequencing, so no queue is kept:
/// each `load` replaces the item.
///
/// `startAt` is applied once the item reports `.readyToPlay` (seeking an item that isn't ready
/// is unreliable). Until then `currentTime` reports `startAt` and `play()` is deferred.
/// Failures are reported as `"<domain> <code>"` only: AV error descriptions can contain the
/// audio URL (with its key), so they never leave this type.
@MainActor public final class AVQueueAudioPlayer: AudioPlayer {
  private let player = AVPlayer()
  private var sink: AudioEventSink?
  private var timeObserver: Any?
  private var itemObservers: [any NSObjectProtocol] = []
  private var statusObservation: NSKeyValueObservation?
  /// Identifies the current item, so a late callback for an old item is ignored.
  private var itemToken = 0
  /// Start position waiting for the item to become ready.
  private var pendingStart: Double?
  /// Start position being sought to.
  private var seekingTo: Double?
  private var wantsPlay = false

  public var rate: Float = 1 {
    didSet {
      player.defaultRate = rate
      if player.timeControlStatus != .paused { player.rate = rate }
    }
  }

  public var volume: Float {
    get { player.volume }
    set { player.volume = min(1, max(0, newValue)) }
  }

  public var currentTime: Double {
    if let start = pendingStart ?? seekingTo { return start }
    let t = player.currentTime().seconds
    return t.isFinite ? t : 0
  }

  /// Seconds between the periodic time observer's reports; changing it re-registers the observer.
  public var tickInterval: Double = PlaybackEngine.liveTickInterval {
    didSet {
      guard tickInterval != oldValue, tickInterval > 0 else { return }
      observeTime()
    }
  }

  public init() {
    player.defaultRate = rate
    observeTime()
  }

  private func observeTime() {
    if let timeObserver { player.removeTimeObserver(timeObserver) }
    timeObserver = player.addPeriodicTimeObserver(
      forInterval: CMTime(seconds: tickInterval, preferredTimescale: 600), queue: .main
    ) { [weak self] time in
      MainActor.assumeIsolated { self?.periodicTick(time.seconds) }
    }
  }

  isolated deinit {
    if let timeObserver { player.removeTimeObserver(timeObserver) }
    detachItem()
  }

  public func load(
    _ url: URL, startAt: Double, metadata: AudioItemMetadata?, onEvent: @escaping AudioEventSink
  ) async throws {
    detachItem()
    itemToken += 1
    let token = itemToken
    sink = onEvent
    pendingStart = startAt > 0 ? startAt : nil
    seekingTo = nil
    wantsPlay = false

    // Observers capture this item's sink, never `self`'s current one, so a late callback can
    // only reach the item it came from (the engine drops it as stale).
    let item = AVPlayerItem(url: url)
    let center = NotificationCenter.default
    itemObservers = [
      center.addObserver(
        forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
      ) { _ in
        MainActor.assumeIsolated { _ = onEvent(.ended) }
      },
      center.addObserver(
        forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main
      ) { note in
        let event = Self.event(
          forFailure: note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError)
        MainActor.assumeIsolated { _ = onEvent(event) }
      },
      center.addObserver(
        forName: AVPlayerItem.playbackStalledNotification, object: item, queue: .main
      ) { _ in
        MainActor.assumeIsolated { _ = onEvent(.stalled) }
      },
    ]
    statusObservation = item.observe(\.status, options: [.initial, .new]) {
      [weak self] item, _ in
      let status = item.status
      let failure = Self.event(forFailure: item.error as NSError?)
      Task { @MainActor in
        switch status {
        case .failed: _ = onEvent(failure)
        case .readyToPlay: await self?.itemBecameReady(token)
        default: break
        }
      }
    }
    player.replaceCurrentItem(with: item)
  }

  public func play() {
    if pendingStart != nil || seekingTo != nil {
      wantsPlay = true
    } else {
      player.play()
    }
  }

  public func pause() {
    wantsPlay = false
    player.pause()
  }

  public func seek(to seconds: Double) async {
    let target = max(0, seconds)
    if pendingStart != nil {
      pendingStart = target
      return
    }
    await player.seek(
      to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero,
      toleranceAfter: .zero)
  }

  private func itemBecameReady(_ token: Int) async {
    guard token == itemToken, let start = pendingStart else { return }
    pendingStart = nil
    seekingTo = start
    await player.seek(
      to: CMTime(seconds: start, preferredTimescale: 600), toleranceBefore: .zero,
      toleranceAfter: .zero)
    guard token == itemToken else { return }
    seekingTo = nil
    if wantsPlay {
      wantsPlay = false
      player.play()
    }
  }

  private func periodicTick(_ seconds: Double) {
    guard pendingStart == nil, seekingTo == nil else { return }
    _ = sink?(.time(seconds))
  }

  /// `AVErrorMediaServicesWereReset`: the system's media services restarted under the item.
  nonisolated static let mediaServicesWereResetCode = -11819

  /// A failure as the engine should see it: a media services reset is `.mediaServicesLost`
  /// (the story isn't over), anything else `.failed` with the domain and code only.
  nonisolated static func event(forFailure error: NSError?) -> AudioPlayerEvent {
    if let error, error.domain == AVFoundationErrorDomain,
      error.code == mediaServicesWereResetCode
    {
      return .mediaServicesLost
    }
    return .failed(describe(error))
  }

  private nonisolated static func describe(_ error: NSError?) -> String {
    guard let error else { return "unknown" }
    return "\(error.domain) \(error.code)"
  }

  /// Stops reporting for the current item.
  private func detachItem() {
    for observer in itemObservers { NotificationCenter.default.removeObserver(observer) }
    itemObservers = []
    statusObservation?.invalidate()
    statusObservation = nil
    sink = nil
  }
}
