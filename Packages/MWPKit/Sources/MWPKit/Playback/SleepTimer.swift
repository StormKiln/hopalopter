import Foundation
import Observation

public enum SleepTimerMode: Sendable, Hashable {
  case off
  case endOfStory
  case minutes(Int)
  /// Stop when the Nth story of this run reaches its natural end. The story playing when the
  /// timer is set is story 1; see `SleepTimer.storiesStarted` for how the run is counted.
  case stories(Int)

  /// The minute values the timer offers.
  public static let minuteOptions = [15, 30, 45]
  /// The story counts `.stories(n)` accepts; anything else is rejected by `SleepTimer.set`.
  public static let storyRange = 1...9
  /// The story counts the UI offers (1 is "End of story").
  public static let storyChoices = Array(2...9)
}

/// Cancels one scheduled sleep-timer firing.
public struct SleepTimerCancellation {
  private let action: @MainActor () -> Void
  public init(_ action: @escaping @MainActor () -> Void) { self.action = action }
  @MainActor public func cancel() { action() }
}

/// Runs the timer's action later. Injected so tests don't sleep.
@MainActor public protocol SleepScheduling {
  func schedule(
    after seconds: TimeInterval, _ fire: @escaping @MainActor @Sendable () async -> Void
  )
    -> SleepTimerCancellation
}

/// Real scheduler backed by `Task.sleep`.
public struct TaskSleepScheduler: SleepScheduling {
  public init() {}

  public func schedule(
    after seconds: TimeInterval, _ fire: @escaping @MainActor @Sendable () async -> Void
  ) -> SleepTimerCancellation {
    let task = Task { @MainActor in
      try? await Task.sleep(for: .seconds(seconds))
      guard !Task.isCancelled else { return }
      await fire()
    }
    return SleepTimerCancellation { task.cancel() }
  }
}

/// What is kept across an app relaunch about the queue a speaker was given (the app can be
/// killed while a bedtime or a play list plays on a speaker): the queue's tag and the list it
/// was built from, and, if a `.stories(n)` run is on, that run's count. `stories` is nil for a
/// list cast with no such timer: the record then holds the queue and its list only. One record,
/// one lifetime and one pending/grace rule serve both. Contains no story titles or listener
/// names.
public struct SavedBedtimeRun: Codable, Equatable, Sendable {
  /// n of the `.stories(n)` run; nil: no run, only the speaker's list queue is kept.
  public var stories: Int?
  /// 0 without a run.
  public var storiesStarted: Int
  /// The story `storiesStarted` counts; nil without a run.
  public var storyId: String?
  /// The tag of the queue last sent to a speaker (`RemoteQueueAttaching.queueNonce`): a resumed
  /// session whose item carries it still has our queue, flags and all.
  public var queueNonce: String?
  /// The story ids of the play list that queue was built from, in play order (the shuffled order
  /// if shuffled); nil for a queue in library order. A run saved before lists existed has no
  /// such key and decodes as nil. Ids only: no titles.
  public var listIds: [String]?
  /// The end-of-story timer was on for this queue (its stop is on the item after `storyId`);
  /// nil otherwise, and in anything saved before. Only kept with a list.
  public var endOfStory: Bool?
  public var savedAt: Date

  public init(
    stories: Int?, storiesStarted: Int, storyId: String?, queueNonce: String?,
    listIds: [String]? = nil, endOfStory: Bool = false, savedAt: Date
  ) {
    self.stories = stories
    self.storiesStarted = storiesStarted
    self.storyId = storyId
    self.queueNonce = queueNonce
    self.listIds = listIds
    self.endOfStory = endOfStory ? true : nil
    self.savedAt = savedAt
  }
}

/// Where the run is kept between launches.
@MainActor public protocol BedtimeRunStoring {
  func load() -> SavedBedtimeRun?
  /// nil forgets the run.
  func save(_ run: SavedBedtimeRun?)
}

/// `BedtimeRunStoring` in UserDefaults (device-local: never synced).
@MainActor public struct UserDefaultsBedtimeRunStore: BedtimeRunStoring {
  public static let defaultsKey = "mwp.bedtimeRun"
  private let defaults: UserDefaults

  public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

  public func load() -> SavedBedtimeRun? {
    defaults.data(forKey: Self.defaultsKey).flatMap {
      try? JSONDecoder().decode(SavedBedtimeRun.self, from: $0)
    }
  }

  public func save(_ run: SavedBedtimeRun?) {
    if let run, let data = try? JSONEncoder().encode(run) {
      defaults.set(data, forKey: Self.defaultsKey)
    } else {
      defaults.removeObject(forKey: Self.defaultsKey)
    }
  }
}

/// Bedtime timer: `.minutes` fires through the scheduler; `.endOfStory` and `.stories` are read
/// by the engine when a story ends. Either way the timer turns itself off once it has acted.
///
/// `.stories(n)` counts the stories its run has started. The story playing when the timer is set
/// is number 1, whether it is paused or half way (resuming or choosing it again adds nothing).
/// Every later story that starts adds one: Next, the auto-advance, a story the listener picks.
/// Previous, to the same story or an earlier one, adds nothing, so going back never lengthens
/// the run. The engine stops the run when the story whose number has reached n plays to its
/// natural end.
///
/// Choosing the same `.stories(n)` again changes nothing. Changing n during a run keeps the
/// count (2 to 3 during story 2 reads "Story 2 of 3"); if the new n is at or below the count,
/// the story playing is the last one.
///
/// A run on a speaker is kept across relaunches, but only as a *pending* run: the timer stays
/// off after launch, and the engine takes the run up (`applyPendingRun`) only if the Cast
/// session resumes onto the run's own queue. Any local story, any timer choice, or
/// `pendingRunGrace` without a resumed session forgets it, so an hour-old bedtime never stops
/// an unrelated listen. A run that was only on the phone isn't kept: its audio died with the
/// app.
///
/// A play list on a speaker is kept the same way, with or without a timer (with none, the record
/// has no run in it and taking it up changes no timer). End of story is kept with the list too:
/// the record names the story the stop follows, and a session resumed onto that queue gets the
/// timer back only while the speaker is still on that story (else the stop already happened).
/// `.minutes` is kept as its list only: its queue is the one story, and the timer itself is not
/// restored, so after a relaunch the list plays on past where the minutes would have stopped it.
@MainActor @Observable public final class SleepTimer {
  public private(set) var mode: SleepTimerMode = .off
  /// The number of the story a `.stories(n)` run is on: 0 until one has started, then 1 and up
  /// (it can pass n when Next is used in the last story). Always 0 in any other mode.
  public private(set) var storiesStarted = 0
  /// The story `storiesStarted` counts: starting it again adds nothing.
  @ObservationIgnored private(set) var runStoryId: String?
  /// The tag of the queue last sent to a speaker for this run (see `SavedBedtimeRun`).
  @ObservationIgnored private(set) var queueNonce: String?
  /// The play list (ids, in order) that queue was built from; nil: library order.
  @ObservationIgnored private(set) var queueListIds: [String]?
  /// A saved run older than this isn't kept (a parent opening the app the next morning must not
  /// find last night's count waiting).
  public static let savedRunLifetime: TimeInterval = 6 * 3600
  /// How long after launch a pending run waits for the Cast session to resume onto its queue.
  public static let pendingRunGrace: TimeInterval = 120
  /// The run saved by the previous launch, waiting for a resumed Cast session (see above).
  @ObservationIgnored private(set) var pendingRun: SavedBedtimeRun?
  @ObservationIgnored private var pendingGrace: SleepTimerCancellation?
  @ObservationIgnored private let store: (any BedtimeRunStoring)?
  @ObservationIgnored private let now: @MainActor () -> Date

  @ObservationIgnored private let scheduler: any SleepScheduling
  @ObservationIgnored private var pending: SleepTimerCancellation?
  /// Set by the engine: pause and flush.
  @ObservationIgnored var onFire: (@MainActor @Sendable () async -> Void)?
  /// Set by the engine: the mode changed (set, cleared or fired), for what a remote receiver
  /// was told to play after the current story.
  @ObservationIgnored var onChange: (@MainActor () -> Void)?

  /// With a `store`, a saved speaker run younger than `savedRunLifetime` becomes the pending
  /// run (the app was relaunched mid-run); anything else saved is forgotten.
  public init(
    scheduler: any SleepScheduling = TaskSleepScheduler(), store: (any BedtimeRunStoring)? = nil,
    now: @escaping @MainActor () -> Date = { Date() }
  ) {
    self.scheduler = scheduler
    self.store = store
    self.now = now
    guard let store, let run = store.load() else { return }
    if now().timeIntervalSince(run.savedAt) < Self.savedRunLifetime, run.storiesStarted >= 0,
      run.stories.map({ SleepTimerMode.storyRange.contains($0) }) ?? true,
      run.queueNonce != nil, run.stories != nil || run.listIds?.isEmpty == false
    {
      pendingRun = run
      pendingGrace = scheduler.schedule(after: Self.pendingRunGrace) { [weak self] in
        self?.discardPendingRun()
      }
    } else {
      store.save(nil)
    }
  }

  /// The resumed Cast session is on the pending run's queue: the run is on again, as it was.
  func applyPendingRun() {
    guard let run = pendingRun else { return }
    forgetPending()
    queueNonce = run.queueNonce
    queueListIds = run.listIds
    if let n = run.stories {
      mode = .stories(n)
      storiesStarted = run.storiesStarted
      runStoryId = run.storyId
    } else if run.endOfStory == true {
      mode = .endOfStory
      runStoryId = run.storyId
    }
    persist()
    if mode != .off { onChange?() }  // no timer taken up: nothing for the queue to follow
  }

  /// The End of story timer taken up again (`applyPendingRun`) found its stop already past: it is
  /// off, but unlike `set(.off)` the queue on the speaker stays ours (its tag and list are kept),
  /// so the engine can adopt it as it is.
  func endStopPassed() {
    guard mode == .endOfStory else { return }
    mode = .off
    runStoryId = nil
    persist()
    onChange?()
  }

  /// Nothing resumed onto the pending run's queue (a local story started, a timer was chosen, or
  /// the grace passed): it is forgotten, here and in the store.
  func discardPendingRun() {
    guard pendingRun != nil else { return }
    forgetPending()
    store?.save(nil)
  }

  private func forgetPending() {
    pendingRun = nil
    pendingGrace?.cancel()
    pendingGrace = nil
  }

  /// Returns false (and changes nothing) for a minute value not in `minuteOptions` or a story
  /// count outside `storyRange`. Any accepted change starts a new run (the count goes back to 0),
  /// except choosing the `.stories` mode already set (nothing happens) and changing its n (the
  /// count carries on).
  @discardableResult public func set(_ newMode: SleepTimerMode) -> Bool {
    if case .minutes(let m) = newMode, !SleepTimerMode.minuteOptions.contains(m) { return false }
    if case .stories(let n) = newMode, !SleepTimerMode.storyRange.contains(n) { return false }
    if case .stories = newMode, newMode == mode { return true }
    discardPendingRun()
    pending?.cancel()
    pending = nil
    var carriesOn = false
    if case .stories = newMode, case .stories = mode { carriesOn = true }
    mode = newMode
    if !carriesOn {
      storiesStarted = 0
      runStoryId = nil
      queueNonce = nil
      queueListIds = nil
    }
    persist()
    if case .minutes(let m) = newMode {
      pending = scheduler.schedule(after: TimeInterval(m * 60)) { [weak self] in
        await self?.fire()
      }
    }
    onChange?()
    return true
  }

  /// The number `storiesStarted` would have once `episodeId` starts, `steps` stories on from the
  /// one the run is on: 1 for a story that follows (Next, advance, a pick), 0 for Previous. The
  /// story the run is already on adds nothing, and the first story of a run is always number 1.
  func storyNumber(afterStarting episodeId: String, steps: Int = 1) -> Int {
    guard case .stories = mode else { return 0 }
    if storiesStarted == 0 { return 1 }
    return episodeId == runStoryId ? storiesStarted : storiesStarted + steps
  }

  /// `episodeId` started (or became the one the speaker is on): see `storyNumber`.
  func storyStarted(_ episodeId: String, steps: Int = 1) {
    if mode == .endOfStory {  // only the story its stop follows, for a relaunch
      runStoryId = episodeId
      persist()
      return
    }
    guard case .stories = mode else { return }
    storiesStarted = storyNumber(afterStarting: episodeId, steps: steps)
    runStoryId = episodeId
    persist()
  }

  /// A `.stories` run whose last story the speaker played out and stopped on, found out when the
  /// session came back: the run is over, and unlike `set(.off)` nothing is sent to the speaker.
  func runFinished() {
    guard case .stories = mode else { return }
    mode = .off
    storiesStarted = 0
    runStoryId = nil
    queueNonce = nil
    queueListIds = nil
    persist()
  }

  /// The queue now on the speaker carries `nonce` (nil: none, e.g. playing here) and was built
  /// from the play list `listIds` (nil: library order). Kept for a relaunch if it is a list
  /// queue or a `.stories` run's.
  func queueSent(nonce: String?, listIds: [String]?) {
    guard nonce != queueNonce || listIds != queueListIds else { return }
    discardPendingRun()  // a queue is being sent: whatever was saved is not the speaker's now
    queueNonce = nonce
    queueListIds = listIds
    persist()
  }

  private func persist() {
    guard let store else { return }
    if case .stories(let n) = mode {
      store.save(
        SavedBedtimeRun(
          stories: n, storiesStarted: storiesStarted, storyId: runStoryId,
          queueNonce: queueNonce, listIds: queueListIds, savedAt: now()))
    } else if queueNonce != nil, queueListIds != nil, mode != .endOfStory || runStoryId != nil {
      // `.minutes` is saved as its list only (see the class comment); End of story also names the
      // story its stop follows.
      store.save(
        SavedBedtimeRun(
          stories: nil, storiesStarted: 0, storyId: mode == .endOfStory ? runStoryId : nil,
          queueNonce: queueNonce, listIds: queueListIds, endOfStory: mode == .endOfStory,
          savedAt: now()))
    } else {
      store.save(nil)
    }
  }

  /// The story the run is on has number n or more: it is the last of the run.
  var isOnLastStory: Bool {
    guard case .stories(let n) = mode else { return false }
    return storiesStarted >= n
  }

  private func fire() async {
    pending = nil
    mode = .off
    persist()
    // Pause first: what a receiver is told to play afterwards is then loaded paused.
    await onFire?()
    onChange?()
  }
}
