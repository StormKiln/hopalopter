import Foundation

/// Source of wall-clock time. Named `WallClock` to avoid shadowing Swift's `Clock`.
public protocol WallClock: Sendable { func now() -> Date }

public struct SystemClock: WallClock {
  public init() {}
  public func now() -> Date { Date() }
}

/// Durable queue of local writes awaiting sync.
public protocol Outbox: Sendable { func append(_ op: SyncOp) async throws }

public enum RecorderError: Error, Equatable { case noListeners }

/// Records progress, listens and last-episode state for every profile listening to one
/// episode play-through. Each store write is mirrored as one `SyncOp` in the outbox.
///
/// The store and outbox are not transactional: a failure between the two leaves the store
/// written without its op. Listen events keep stable ids so a retry re-sends the same event.
/// Write timestamps are strictly increasing per recorder, so last-writer-wins never ties.
///
/// One recorder per play-through; `finished()` is terminal: afterwards `tick` and `flush` are
/// no-ops. `finished()` stays retryable if it threw. Non-finite positions are ignored; finite
/// ones are clamped to `0...durationSec` (or `>= 0` when the duration is unknown).
///
/// `alreadyCredited` carries listeners over from an earlier recorder of the same play-through
/// (e.g. the listener set changed past the listen threshold): they get no second listen.
public actor PlaybackRecorder {
  private let episode: Episode
  private let listeners: [String]
  private let deviceId: String
  private let store: any FamilyStore
  private let outbox: any Outbox
  private let clock: any WallClock
  private let saveInterval: TimeInterval
  private let listenThreshold: Double

  private var lastSaveClockMs: Int64?
  private var lastStampMs: Int64 = .min
  private var listenIDs: [String: UUID] = [:]
  private var listenCompletedAt: Date?
  private var listenDone: Set<String> = []
  private var listenTask: Task<Void, any Error>?
  private var isFinished = false
  private var zeroSaved = false

  public init(
    episode: Episode, listeners: [String], deviceId: String, store: any FamilyStore,
    outbox: any Outbox, clock: any WallClock, saveInterval: TimeInterval = 5,
    listenThreshold: Double = 0.9, alreadyCredited: Set<String> = []
  ) async throws {
    var seen = Set<String>()
    let unique = listeners.filter { seen.insert($0).inserted }
    guard !unique.isEmpty else { throw RecorderError.noListeners }
    self.episode = episode
    self.listeners = unique
    self.deviceId = deviceId
    self.store = store
    self.outbox = outbox
    self.clock = clock
    self.saveInterval = saveInterval
    self.listenThreshold = listenThreshold
    self.listenDone = alreadyCredited.intersection(unique)

    let now = stamp()
    for id in unique {
      let state = ProfileState(
        profileId: id, lastEpisodeId: episode.id, updatedAt: now, deviceId: deviceId)
      try await store.upsert(state)
      try await outbox.append(.state(state))
    }
  }

  /// Listeners credited with a listen for this play-through, including `alreadyCredited`.
  public var creditedListeners: Set<String> { listenDone }

  /// This recorder crossed the listen threshold (or finished) and started crediting listens.
  public var hasCreditedListen: Bool { listenCompletedAt != nil }

  /// Called by the player about once a second and on seek.
  public func tick(position rawPosition: Double) async throws {
    guard !isFinished, let position = sanitized(rawPosition) else { return }
    let due =
      lastSaveClockMs.map {
        let elapsed = epochMillis(clock.now()) - $0
        return elapsed < 0 || Double(elapsed) >= saveInterval * 1000
      } ?? true
    if due { try await save(position: position) }
    try await recordListenIfNeeded(position: position)
  }

  /// Pause, interruption, background, route change, CarPlay/Cast end: always saves.
  public func flush(position rawPosition: Double) async throws {
    guard !isFinished, let position = sanitized(rawPosition) else { return }
    try await save(position: position)
    try await recordListenIfNeeded(position: position)
  }

  /// The item played to its end.
  public func finished() async throws {
    isFinished = true
    if episode.durationSec > 0 { try await recordListen() }
    if !zeroSaved {
      try await save(position: 0)
      zeroSaved = true
    }
  }

  /// `nil` for non-finite input; otherwise clamped into the playable range.
  private func sanitized(_ position: Double) -> Double? {
    guard position.isFinite else { return nil }
    let floored = max(0, position)
    return episode.durationSec > 0 ? min(floored, episode.durationSec) : floored
  }

  private func recordListenIfNeeded(position: Double) async throws {
    guard episode.durationSec > 0, position >= listenThreshold * episode.durationSec else {
      return
    }
    try await recordListen()
  }

  /// Strictly increasing, assigned synchronously (before any await).
  private func stamp() -> Date {
    let ms = max(epochMillis(clock.now()), lastStampMs &+ 1)
    lastStampMs = ms
    return Date(timeIntervalSince1970: Double(ms) / 1000)
  }

  private func recordListen() async throws {
    while listenDone.count < listeners.count {
      if let task = listenTask {
        try await task.value
        continue
      }
      if listenCompletedAt == nil {
        listenCompletedAt = stamp()
        for id in listeners { listenIDs[id] = UUID() }
      }
      let task = Task { try await self.writePendingListens() }
      listenTask = task
      do { try await task.value } catch {
        listenTask = nil
        throw error
      }
      listenTask = nil
    }
  }

  private func writePendingListens() async throws {
    guard let completedAt = listenCompletedAt else { return }
    for id in listeners where !listenDone.contains(id) {
      guard let uuid = listenIDs[id] else { continue }
      let event = ListenEvent(
        id: uuid, profileId: id, episodeId: episode.id, completedAt: completedAt,
        deviceId: deviceId)
      try await store.insert(event)
      try await outbox.append(.listen(event))
      listenDone.insert(id)
    }
  }

  private func save(position: Double) async throws {
    let now = stamp()
    lastSaveClockMs = epochMillis(clock.now())
    for id in listeners {
      let progress = EpisodeProgress(
        profileId: id, episodeId: episode.id, positionSec: position, updatedAt: now,
        deviceId: deviceId)
      try await store.upsert(progress)
      try await outbox.append(.progress(progress))
    }
  }
}
