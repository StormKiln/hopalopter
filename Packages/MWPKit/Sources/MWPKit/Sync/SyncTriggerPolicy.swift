import Foundation

/// Turns playback and network changes into sync triggers (plan: "Sync triggers"): pause, stop
/// and story changes are save points; every 30 s while playing; network regained. The engine
/// coalesces whatever this asks for, so triggers here only need to be the right ones.
public struct SyncTriggerPolicy: Sendable {
  public static let playingInterval: TimeInterval = 30

  public struct Playback: Equatable, Sendable {
    public var storyId: String?
    public var isPlaying: Bool
    public init(storyId: String?, isPlaying: Bool) {
      self.storyId = storyId
      self.isPlaying = isPlaying
    }
  }

  private var last: Playback?
  /// When the 30 s cadence was last reset (a playing sync, a save point, or playback starting).
  private var lastPlayingSync: Date?
  private var pathSatisfied: Bool?

  public init() {}

  /// The engine's story or play state changed. The first observation is a baseline.
  public mutating func playbackChanged(_ current: Playback, now: Date) -> SyncReason? {
    defer { last = current }
    guard let last, last != current else {
      if last == nil, current.isPlaying { lastPlayingSync = now }
      return nil
    }
    let paused = last.isPlaying && !current.isPlaying
    let stopped = last.storyId != nil && current.storyId == nil
    let changed =
      last.storyId != nil && current.storyId != nil && last.storyId != current.storyId
    if paused || stopped || changed {
      lastPlayingSync = now
      return .savePoint
    }
    if current.isPlaying && !last.isPlaying { lastPlayingSync = now }
    return nil
  }

  /// Called periodically: `.playing` at most every `playingInterval` while playing.
  public mutating func tick(now: Date, isPlaying: Bool) -> SyncReason? {
    guard isPlaying else { return nil }
    if let lastPlayingSync, now.timeIntervalSince(lastPlayingSync) < Self.playingInterval {
      return nil
    }
    if lastPlayingSync == nil {
      lastPlayingSync = now  // playing before we saw it start: begin the cadence now
      return nil
    }
    lastPlayingSync = now
    return .playing
  }

  /// The network path changed. Only an unsatisfied → satisfied change triggers.
  public mutating func pathChanged(satisfied: Bool) -> SyncReason? {
    defer { pathSatisfied = satisfied }
    return pathSatisfied == false && satisfied ? .networkRegained : nil
  }
}
