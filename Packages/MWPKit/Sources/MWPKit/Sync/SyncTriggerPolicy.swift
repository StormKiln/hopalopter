import Foundation

/// Turns playback and network changes into sync triggers (plan: "Sync triggers"): pause, stop,
/// a story starting and story changes are save points; every `playingInterval` while playing (online); network
/// regained. The engine coalesces whatever this asks for, so triggers here only need to be the
/// right ones.
public struct SyncTriggerPolicy: Sendable {
  /// While a story plays, how often its place goes to the family. Each sync is a network
  /// request, which keeps the radio awake for seconds after it, so this is kept long (battery,
  /// #116): a family device sees a playing story's place at most this late, and at once when it
  /// is paused, stopped or changes.
  public static let playingInterval: TimeInterval = 300

  public struct Playback: Equatable, Sendable {
    public var storyId: String?
    public var isPlaying: Bool
    public init(storyId: String?, isPlaying: Bool) {
      self.storyId = storyId
      self.isPlaying = isPlaying
    }
  }

  private var last: Playback?
  /// When the playing cadence was last reset (a playing sync, a save point, playback starting, or
  /// the network coming back).
  private var lastPlayingSync: Date?
  private var pathSatisfied: Bool?

  public init() {}

  /// The engine's story or play state changed. The first observation is a baseline (a story
  /// found loaded at launch is not a save point; launch syncs anyway).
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
    // From nothing loaded to a story: the family's other devices learn the new Continue story
    // now, not a whole `playingInterval` later (#116).
    let started = last.storyId == nil && current.storyId != nil
    if paused || stopped || changed || started {
      lastPlayingSync = now
      return .savePoint
    }
    if current.isPlaying && !last.isPlaying { lastPlayingSync = now }
    return nil
  }

  /// When the next `.playing` sync is due (nil before playback was first seen). Call `tick` then.
  public var nextPlayingSync: Date? {
    lastPlayingSync?.addingTimeInterval(Self.playingInterval)
  }

  /// How long a ticker should sleep before calling `tick` again: until `nextPlayingSync`, or a
  /// whole `playingInterval` when that is unknown or already past (offline, the sync is held
  /// back), so it never spins.
  /// Never more than one interval, even when the wall clock went back.
  public func secondsUntilNextTick(now: Date) -> TimeInterval {
    guard let due = nextPlayingSync, due > now else { return Self.playingInterval }
    return min(due.timeIntervalSince(now), Self.playingInterval)
  }

  /// Called when `nextPlayingSync` comes (or more often): `.playing` at most every
  /// `playingInterval` while playing, and never while offline (it could only fail; the network
  /// coming back syncs anyway).
  public mutating func tick(now: Date, isPlaying: Bool) -> SyncReason? {
    guard isPlaying, pathSatisfied != false else { return nil }
    // A clock that went back (negative elapsed) counts as due, so the cadence starts again from
    // the new time instead of waiting for the old one to come round.
    if let lastPlayingSync {
      let elapsed = now.timeIntervalSince(lastPlayingSync)
      if elapsed >= 0, elapsed < Self.playingInterval { return nil }
    }
    if lastPlayingSync == nil {
      lastPlayingSync = now  // playing before we saw it start: begin the cadence now
      return nil
    }
    lastPlayingSync = now
    return .playing
  }

  /// The network path changed. Only an unsatisfied → satisfied change triggers (and restarts
  /// the playing cadence, since it syncs).
  public mutating func pathChanged(satisfied: Bool, now: Date = Date()) -> SyncReason? {
    defer { pathSatisfied = satisfied }
    guard pathSatisfied == false, satisfied else { return nil }
    if lastPlayingSync != nil { lastPlayingSync = now }
    return .networkRegained
  }
}
